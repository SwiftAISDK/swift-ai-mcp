import CryptoKit
import Foundation
import SwiftAIProvider
import SwiftAIProviderUtilities

/// A registration returned by a browser-backed WebMCP model context.
public struct WebMCPTool: Sendable, Equatable {
    public var name: String
    public var title: String?
    public var description: String
    public var inputSchema: JSONValue?
    public var outputSchema: JSONValue?
    public var origin: String
    /// An opaque owner token. The bridge must assign distinct, stable tokens to
    /// different source frames and use the same token on rediscovery.
    public var source: String?
    /// Owner token from a legacy browser context, used when `source` is absent.
    public var window: String?
    public var annotations: [String: JSONValue]?

    public init(
        name: String,
        title: String? = nil,
        description: String,
        inputSchema: JSONValue? = nil,
        outputSchema: JSONValue? = nil,
        origin: String,
        source: String? = nil,
        window: String? = nil,
        annotations: [String: JSONValue]? = nil
    ) {
        self.name = name
        self.title = title
        self.description = description
        self.inputSchema = inputSchema
        self.outputSchema = outputSchema
        self.origin = origin
        self.source = source
        self.window = window
        self.annotations = annotations
    }
}

/// Application-owned bridge to a browser's WebMCP ModelContext. The browser
/// enforces permission and origin policy for discovery and invocation.
public protocol WebMCPModelContext: Sendable {
    func getTools(fromOrigins: [String]?) async throws -> [WebMCPTool]
    func executeTool(
        _ tool: WebMCPTool,
        input: [String: JSONValue],
        abortSignal: AIAbortSignal
    ) async throws -> String
}

/// A browser or bridge error with its platform error name. `OperationError`
/// denotes a failed callback or unserializable tool result.
public struct WebMCPModelContextError: Error, Sendable {
    public let name: String
    public let message: String

    public init(name: String, message: String = "") {
        self.name = name
        self.message = message
    }

    fileprivate var displayMessage: String {
        message.isEmpty ? name : message
    }
}

/// Presents tools from an injected browser bridge to a native MCP client.
/// Call `MCPClient.listTools()` again after the bridge observes a tool change.
public actor WebMCPTransport: MCPTransport {
    private static let maxRegistrationsPerOrigin = 1_024
    private static let maxToolNameLength = 64

    private struct Registration: Hashable {
        let origin: String
        let name: Data
        let owner: Data?
    }

    private let modelContext: any WebMCPModelContext
    private let fromOrigins: [String]?
    private var lifecycle: AIAbortController?
    private var tools: [String: WebMCPTool] = [:]
    // Reserve aliases without retaining removed descriptors or reassigning a
    // model-visible name that may have an approval or pending call.
    private var aliases: [Registration: String] = [:]
    private var reservedNames: Set<String> = []
    private var registrationCounts: [String: Int] = [:]
    private var hasListedTools = false

    /// A nonempty `fromOrigins` requests additional origins through the bridge
    /// and enables an origin namespace for every model-visible name.
    public init(modelContext: any WebMCPModelContext, fromOrigins: [String]? = nil) {
        self.modelContext = modelContext
        self.fromOrigins = fromOrigins
    }

    public func start() async throws {
        guard lifecycle == nil else {
            throw MCPClientError(message: "WebMCP transport already started")
        }
        lifecycle = AIAbortController()
    }

    public func close() async throws {
        guard let lifecycle else { return }
        lifecycle.abort(reason: "WebMCP transport closed")
        self.lifecycle = nil
        tools.removeAll()
        aliases.removeAll()
        reservedNames.removeAll()
        registrationCounts.removeAll()
        hasListedTools = false
    }

    public func notify(_ message: JSONValue) async throws {
        guard lifecycle != nil else {
            throw MCPClientError(message: "WebMCP transport is not started")
        }
        // The browser context has no initialization notification.
    }

    public func request(_ message: JSONValue) async throws -> JSONValue {
        try await request(message, options: nil)
    }

    public func request(_ message: JSONValue, options: MCPRequestOptions?) async throws -> JSONValue {
        guard let lifecycle else {
            throw MCPClientError(message: "WebMCP transport is not started")
        }
        guard let id = message["id"], let method = message["method"]?.stringValue else {
            throw MCPClientError(message: "Invalid WebMCP JSON-RPC request")
        }
        let invocation = AIAbortController()
        let lifetimeRegistration = lifecycle.signal.addAbortHandler { reason in
            invocation.abort(reason: reason)
        }
        let callerSignal = options?.abortSignal
        let callerRegistration = callerSignal?.addAbortHandler { reason in
            invocation.abort(reason: reason, reasonName: callerSignal?.reasonName)
        }
        defer {
            lifetimeRegistration.cancel()
            callerRegistration?.cancel()
        }
        return try await withTaskCancellationHandler {
            try invocation.signal.throwIfAborted()
            do {
                let result = try await handleRequest(method: method, params: message["params"], signal: invocation.signal)
                try invocation.signal.throwIfAborted()
                return ["jsonrpc": "2.0", "id": id, "result": result]
            } catch {
                try invocation.signal.throwIfAborted()
                if let error = error as? MCPClientError {
                    return mcpJSONRPCErrorResponse(id: id, code: error.code ?? -32603, message: error.message, data: error.data)
                }
                if let error = error as? WebMCPModelContextError {
                    return mcpJSONRPCErrorResponse(
                        id: id, code: -32603, message: error.displayMessage, data: ["name": .string(error.name)]
                    )
                }
                return mcpJSONRPCErrorResponse(id: id, code: -32603, message: (error as NSError).localizedDescription)
            }
        } onCancel: {
            invocation.abort(reason: "WebMCP request cancelled")
        }
    }

    private func handleRequest(method: String, params: JSONValue?, signal: AIAbortSignal) async throws -> JSONValue {
        switch method {
        case "initialize":
            return [
                "protocolVersion": .string(MCPClient.latestLegacyProtocolVersion),
                "capabilities": ["tools": [:]],
                "serverInfo": ["name": "webmcp", "version": .string(mcpPackageVersion)]
            ]
        case "ping":
            return [:]
        case "tools/list":
            return try await listTools(signal: signal)
        case "tools/call":
            return try await callTool(params: params, signal: signal)
        default:
            throw MCPClientError(message: "Unsupported WebMCP method: \(method)", code: -32601)
        }
    }

    private func callTool(params: JSONValue?, signal: AIAbortSignal) async throws -> JSONValue {
        guard let name = params?["name"]?.stringValue,
              let input = (params?["arguments"] ?? [:]).objectValue else {
            throw MCPClientError(message: "Invalid WebMCP tool call", code: -32602)
        }
        if !hasListedTools {
            _ = try await listTools(signal: signal)
        }
        guard let tool = tools[name] else {
            throw MCPClientError(message: "Unknown WebMCP tool: \(name)", code: -32602)
        }

        let text: String
        do {
            text = try await modelContext.executeTool(tool, input: input, abortSignal: signal)
        } catch let error as WebMCPModelContextError where error.name == "OperationError" {
            return [
                "content": [["type": "text", "text": .string(error.displayMessage)]],
                "isError": true
            ]
        }
        try signal.throwIfAborted()
        guard let value = safeParseJSON(text).value else {
            // Parser diagnostics can include private fields in the raw result.
            throw MCPClientError(message: "Invalid JSON returned by WebMCP tool", code: -32603)
        }
        return [
            "content": [["type": "text", "text": .string(value.stringValue ?? text)]],
            "structuredContent": value
        ]
    }

    private func listTools(signal: AIAbortSignal) async throws -> JSONValue {
        let registrations = try await modelContext.getTools(fromOrigins: fromOrigins)
        try signal.throwIfAborted()
        var prefixes: [String: String] = [:]
        if fromOrigins?.isEmpty == false {
            for origin in Set(registrations.map(\.origin)) {
                let digest = Data(SHA256.hash(data: Data(origin.utf8))).base64EncodedString()
                let hash = digest.replacingOccurrences(of: "+", with: "-")
                    .replacingOccurrences(of: "/", with: "_")
                    .replacingOccurrences(of: "=", with: "")
                prefixes[origin] = "webmcp_\(hash)_"
            }
        }
        try signal.throwIfAborted()

        var available: [String: WebMCPTool] = [:]
        let definitions = registrations.compactMap { tool -> JSONValue? in
            guard let name = alias(for: tool, prefix: prefixes[tool.origin] ?? "") else { return nil }
            available[name] = tool
            return MCPToolDefinition(
                name: name,
                title: tool.title,
                description: tool.description,
                inputSchema: tool.inputSchema ?? ["type": "object", "properties": [:]],
                outputSchema: tool.outputSchema,
                annotations: tool.annotations.map { .object(["readOnlyHint": $0["readOnlyHint"]]) },
                metadata: [
                    "ai-sdk.dev/webmcp": [
                        "name": .string(tool.name),
                        "origin": .string(tool.origin),
                        "annotations": .object(tool.annotations ?? [:])
                    ]
                ]
            ).jsonValue
        }
        tools = available
        hasListedTools = true
        return ["tools": .array(definitions)]
    }

    private func alias(for tool: WebMCPTool, prefix: String) -> String? {
        // The originating browser distinguishes different UTF-8 spellings.
        // Keep that identity even when Swift strings compare canonically equal.
        let registration = Registration(
            origin: tool.origin,
            name: Data(tool.name.utf8),
            owner: (tool.source ?? tool.window).map { Data($0.utf8) }
        )
        if let name = aliases[registration] { return name }
        let count = registrationCounts[tool.origin, default: 0]
        guard count < Self.maxRegistrationsPerOrigin else { return nil }

        let baseName = prefix + tool.name
        var name = Self.truncate(baseName, to: Self.maxToolNameLength)
        var suffix = 2
        while reservedNames.contains(name) {
            let ending = "_\(suffix)"
            name = Self.truncate(baseName, to: Self.maxToolNameLength - ending.count) + ending
            suffix += 1
        }
        aliases[registration] = name
        reservedNames.insert(name)
        registrationCounts[tool.origin] = count + 1
        return name
    }

    private static func truncate(_ name: String, to length: Int) -> String {
        String(decoding: name.utf16.prefix(length), as: UTF16.self)
    }
}
