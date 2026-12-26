import Foundation
import SwiftAIProvider
import SwiftAITransport
import SwiftAIProviderUtilities
import SwiftAI


private enum MCPProtocolEra: Sendable {
    case legacy
    case modern
}

public actor MCPClient {
    public static let latestProtocolVersion = "2026-07-28"
    public static let latestLegacyProtocolVersion = "2025-11-25"
    public static let supportedProtocolVersions: Set<String> = [
        "2026-07-28",
        "2025-11-25",
        "2025-06-18",
        "2025-03-26",
        "2024-11-05"
    ]

    public private(set) var serverInfo = MCPImplementation(name: "", version: "")
    public private(set) var instructions: String?
    public private(set) var serverCapabilities: JSONValue = .object([:])
    public private(set) var initializeResult: JSONValue = .object([
        "protocolVersion": .string(MCPClient.latestLegacyProtocolVersion),
        "capabilities": .object([:]),
        "serverInfo": .object([
            "name": .string(""),
            "version": .string("")
        ])
    ])

    private let transport: any MCPTransport
    private let clientInfo: MCPImplementation
    private let clientCapabilities: JSONValue
    private let initialInitializeResult: JSONValue?
    private let initializationOptions: MCPRequestOptions?
    private let maxRetries: Int
    private let protocolVersionDiscovery: Bool
    private let onUncaughtError: (@Sendable (any Error) -> Void)?
    private let eventsConfiguration: MCPEventsConfiguration
    private let eventOperations: (any MCPEventOperations)?
    private var requestID = 0
    private var isClosed = true
    private let closeController = AIAbortController()
    private var elicitationRequestHandler: MCPElicitationHandler?
    private var protocolEra: MCPProtocolEra = .legacy
    private var protocolVersion = MCPClient.latestLegacyProtocolVersion
    private var toolHeaderBindings: [String: [MCPToolHeaderBinding]] = [:]
    private var toolCallRetryInitialDelayMilliseconds = 2_000

    // Serialize each observer independently. In particular a handler may
    // await another RPC on the very same stdio or SSE connection.
    private final class Observer<Event: Sendable> {
        private var tail: Task<Void, Never>?
        private let callback: @Sendable (Event) async throws -> Void
        private let report: (@Sendable (any Error) -> Void)?

        init(_ callback: @escaping @Sendable (Event) async throws -> Void, report: (@Sendable (any Error) -> Void)?) {
            self.callback = callback
            self.report = report
        }

        func deliver(_ event: Event) {
            tail = Task { [previous = tail, callback, report] in
                await previous?.value
                do { try await callback(event) } catch { report?(error) }
            }
        }
    }

    private struct Subscription {
        let controller = AIAbortController()
        let completion = MCPSubscriptionCompletion()
        let handler: Observer<MCPSubscriptionNotification>
        var waiting: CheckedContinuation<MCPSubscription, Error>?
        var timer: Task<Void, Never>?
        var registration: AIAbortHandlerRegistration?
    }

    private var subscriptions: [Int: Subscription] = [:]
    private var notifications: [(id: UUID, handler: Observer<JSONValue>)] = []
    private var progress: [Int: (callback: Observer<MCPProgressNotificationParams>, clock: MCPProgressClock?, signal: AIAbortSignal?)] = [:]
    private let cancelled = MCPCancelledRequests()

    /// Receives all notifications, including progress, acknowledgments and
    /// unknown extension methods. Calling the returned closure unregisters it.
    @discardableResult
    public func onNotification(_ handler: @escaping MCPNotificationHandler) -> @Sendable () async -> Void {
        let id = UUID()
        notifications.append((id, Observer(handler, report: onUncaughtError)))
        return { [weak self] in await self?.removeObserver(id) }
    }

    private func removeObserver(_ id: UUID) {
        notifications.removeAll { $0.id == id }
    }

    private func receive(_ message: JSONValue) async {
        guard !isClosed else { return }
        guard let method = message["method"]?.stringValue else {
            if let id = mcpNotificationID(message["id"]), cancelled.consume(id) { return }
            onUncaughtError?(MCPClientError(message: "Protocol error: Received a response for an unknown message ID"))
            return
        }
        let params = message["params"] ?? .object([:])
        switch method {
        case "notifications/progress":
            if let event = try? MCPProgressNotificationParams(json: params),
               let id = event.progressToken.doubleValue.flatMap(Int.init(exactly:)),
               let entry = progress[id], entry.signal?.isAborted != true {
                entry.clock?.reset()
                entry.callback.deliver(event)
            }
        case "notifications/cancelled":
            if let event = try? MCPCancelledNotificationParams(json: params),
               let id = mcpNotificationID(event.requestID), subscriptions[id] != nil {
                let message = "Subscription was cancelled by server" + (event.reason.map { ": \($0)" } ?? "")
                await endSubscription(id, reason: event.reason, rejection: MCPClientError(message: message), cancelledByPeer: true)
            }
        case "notifications/subscriptions/acknowledged":
            if let event = try? MCPSubscriptionsAcknowledgedNotificationParams(json: params),
               let id = mcpNotificationID(event.subscriptionID), let entry = subscriptions[id] {
                if let waiting = entry.waiting {
                    entry.timer?.cancel()
                    subscriptions[id]?.timer = nil
                    subscriptions[id]?.waiting = nil
                    waiting.resume(returning: MCPSubscription(
                        id: id, notifications: event.notifications, completion: entry.completion,
                        cancel: { await self.cancelSubscription(id, reason: nil) }
                    ))
                } else {
                    onUncaughtError?(MCPClientError(message: "Received duplicate acknowledgment for subscription \(id)"))
                }
            }
        default:
            if let event = try? MCPSubscriptionNotification(json: message),
               let id = mcpNotificationID(event.subscriptionID), let entry = subscriptions[id] {
                if entry.waiting != nil {
                    onUncaughtError?(MCPClientError(message: "Received \(method) before acknowledgment for subscription \(id)"))
                } else {
                    entry.handler.deliver(event)
                }
            }
        }
        for observer in notifications {
            observer.handler.deliver(message)
        }
    }

    /// Returns after acknowledgment. Only that handshake uses the request
    /// deadline. The transport request stays open until a terminal response.
    public func subscribe(
        notifications: MCPSubscriptionFilter,
        options: MCPRequestOptions? = nil,
        onNotification: @escaping @Sendable (MCPSubscriptionNotification) async throws -> Void
    ) async throws -> MCPSubscription {
        guard !isClosed else { throw MCPClientError(message: "Attempted to send a request from a closed client") }
        guard protocolEra == .modern else {
            throw MCPClientError(message: "subscriptions/listen requires MCP protocol version 2026-07-28")
        }
        guard options?.abortSignal?.isAborted != true else { throw MCPClientError(message: "Request was aborted") }
        let timeout = options?.effectiveTimeoutMilliseconds
        if let timeout, timeout <= 0 { throw MCPClientError(message: "Request timed out after \(timeout)ms") }
        let id = requestID
        requestID += 1
        let request = JSONValue.object([
            "jsonrpc": "2.0", "id": .number(Double(id)), "method": "subscriptions/listen",
            "params": modernRequestParams(from: ["notifications": notifications.rawValue])
        ])
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                var entry = Subscription(handler: Observer(onNotification, report: onUncaughtError), waiting: continuation)
                let signal = entry.controller.signal
                entry.registration = options?.abortSignal?.addAbortHandler { [weak self] reason in
                    Task { await self?.cancelSubscription(id, reason: reason) }
                }
                if let timeout {
                    entry.timer = Task { [weak self] in
                        do {
                            try await Task.sleep(nanoseconds: mcpNanoseconds(timeout))
                            await self?.expireSubscription(id, timeout: timeout)
                        } catch {}
                    }
                }
                subscriptions[id] = entry
                Task { [transport] in
                    do {
                        try signal.throwIfAborted()
                        let reply = try await transport.request(request, options: .init(abortSignal: signal))
                        guard let entry = subscriptions[id] else { return }
                        if let error = reply["error"] {
                            throw MCPClientError(message: error["message"]?.stringValue ?? "Unknown MCP error.",
                                                 code: error["code"]?.intValue, data: error["data"])
                        }
                        guard entry.waiting == nil else {
                            throw MCPClientError(message: "Server closed subscription before sending acknowledgment")
                        }
                        guard mcpNotificationID(reply["id"]) == id else {
                            throw MCPClientError(message: "Unexpected subscription response id")
                        }
                        _ = try MCPSubscriptionsListenResult(json: reply["result"] ?? .null)
                        await endSubscription(id, graceful: true)
                    } catch {
                        await endSubscription(id, error: error)
                    }
                }
            }
        } onCancel: {
            Task { await self.cancelSubscription(id, reason: nil) }
        }
    }

    private func expireSubscription(_ id: Int, timeout: Int) async {
        guard subscriptions[id]?.waiting != nil else { return }
        let error = MCPClientError(message: "Request timed out after \(timeout)ms")
        await endSubscription(id, reason: error.message, error: error, sendCancellation: true)
    }

    private func cancelSubscription(_ id: Int, reason: String?) async {
        let message = subscriptions[id]?.waiting == nil ? reason ?? "Subscription closed by client" : reason
        await endSubscription(id, reason: message, rejection: MCPClientError(message: "Request was aborted"), sendCancellation: true)
    }

    private func endSubscription(
        _ id: Int, graceful: Bool = false, reason: String? = nil, error: (any Error)? = nil,
        rejection: MCPClientError? = nil, sendCancellation: Bool = false, cancelledByPeer: Bool = false
    ) async {
        guard let entry = subscriptions.removeValue(forKey: id) else { return }
        entry.timer?.cancel()
        entry.registration?.cancel()
        if (sendCancellation || cancelledByPeer) && !transport.dropsAbortedResponses { cancelled.record(id) }
        entry.controller.abort(reason: reason)
        entry.waiting?.resume(throwing: error ?? rejection ?? MCPClientError(message: "Connection closed"))
        await entry.completion.resolve(.init(graceful: graceful, reason: reason, error: error))
        if sendCancellation { await sendCancellationNotification(id, reason: reason) }
    }

    private func sendCancellationNotification(_ id: Int, reason: String?) async {
        guard !isClosed, transport.sendsCancellationNotification else { return }
        try? await transport.notify([
            "jsonrpc": "2.0", "method": "notifications/cancelled",
            "params": .object(["requestId": .number(Double(id)), "reason": reason.map(JSONValue.string)])
        ])
    }

    private init(
        transport: any MCPTransport,
        clientName: String,
        clientVersion: String,
        clientCapabilities: JSONValue,
        initialInitializeResult: JSONValue?,
        initializationOptions: MCPRequestOptions?,
        maxRetries: Int,
        protocolVersionDiscovery: Bool,
        onUncaughtError: (@Sendable (any Error) -> Void)?,
        events: MCPEventsConfiguration = .direct()
    ) throws {
        self.eventsConfiguration = events
        if case let .managed(adapter) = events {
            let metadata: MCPEventTransportMetadata = (transport as? MCPHTTPTransport).map { .http(url: $0.eventEndpoint) } ?? .custom
            self.eventOperations = try adapter.createAdapter(transport: metadata)
        } else {
            self.eventOperations = nil
        }
        self.transport = transport
        self.clientInfo = MCPImplementation(name: clientName, version: clientVersion)
        self.clientCapabilities = clientCapabilities
        self.initialInitializeResult = initialInitializeResult
        self.initializationOptions = initializationOptions
        self.maxRetries = maxRetries
        self.protocolVersionDiscovery = protocolVersionDiscovery
        self.onUncaughtError = onUncaughtError
    }

    public static func connect(
        transport: any MCPTransport,
        clientName: String = "swift-ai-sdk-mcp-client",
        clientVersion: String = "1.0.0",
        clientCapabilities: JSONValue = .object([:]),
        initialInitializeResult: JSONValue? = nil,
        initializationOptions: MCPRequestOptions? = nil,
        maxRetries: Int = 0,
        protocolVersionDiscovery: Bool = true,
        onUncaughtError: (@Sendable (any Error) -> Void)? = nil
    ) async throws -> MCPClient {
        guard maxRetries >= 0 else {
            throw MCPClientError(message: "maxRetries must be >= 0")
        }
        let client = try MCPClient(
            transport: transport,
            clientName: clientName,
            clientVersion: clientVersion,
            clientCapabilities: clientCapabilities,
            initialInitializeResult: initialInitializeResult,
            initializationOptions: initializationOptions,
            maxRetries: maxRetries,
            protocolVersionDiscovery: protocolVersionDiscovery,
            onUncaughtError: onUncaughtError
        )
        try await client.initialize()
        return client
    }

    public static func connect(
        transport: any MCPTransport,
        events: MCPEventsConfiguration,
        clientName: String = "swift-ai-sdk-mcp-client",
        clientVersion: String = "1.0.0",
        clientCapabilities: JSONValue = .object([:]),
        initialInitializeResult: JSONValue? = nil,
        initializationOptions: MCPRequestOptions? = nil,
        maxRetries: Int = 0,
        protocolVersionDiscovery: Bool = true,
        onUncaughtError: (@Sendable (any Error) -> Void)? = nil
    ) async throws -> MCPClient {
        guard maxRetries >= 0 else { throw MCPClientError(message: "maxRetries must be >= 0") }
        let client = try MCPClient(transport: transport, clientName: clientName, clientVersion: clientVersion, clientCapabilities: clientCapabilities, initialInitializeResult: initialInitializeResult, initializationOptions: initializationOptions, maxRetries: maxRetries, protocolVersionDiscovery: protocolVersionDiscovery, onUncaughtError: onUncaughtError, events: events)
        try await client.initialize()
        return client
    }

    public var experimentalEvents: MCPEvents {
        MCPEvents(client: self, configuration: eventsConfiguration, managedOperations: eventOperations)
    }

    func eventRequest(method: String, params: JSONValue?, options: MCPRequestOptions?) async throws -> JSONValue {
        try await request(method: method, params: params, options: options)
    }

    public func close() async throws {
        guard !isClosed else { return }
        isClosed = true
        closeController.abort(reason: "Connection closed")
        await transport.setRequestHandler(nil)
        await transport.setInboundHandler(nil)
        notifications.removeAll()
        progress.removeAll()
        for id in Array(subscriptions.keys) {
            await endSubscription(id, error: MCPClientError(message: "Connection closed"))
        }
        try await transport.close()
    }

    public func listTools(cursor: String? = nil) async throws -> MCPListToolsResult {
        try assertCapability("tools", method: "tools/list")
        let result = try await request(
            method: "tools/list",
            params: cursor.map { .object(["cursor": .string($0)]) }
        )
        return prepareToolDefinitions(
            try MCPListToolsResult(json: result),
            resetHeaderBindings: cursor == nil
        )
    }

    public func callTool(name: String, arguments: JSONValue = .object([:]), options: MCPRequestOptions? = nil) async throws -> MCPCallToolResult {
        try await callTool(name: name, arguments: arguments, options: options, repeatable: false)
    }

    private func callTool(name: String, arguments: JSONValue, options: MCPRequestOptions?, repeatable: Bool) async throws -> MCPCallToolResult {
        try assertCapability("tools", method: "tools/call")
        let result = try await callToolWithRetry(options: options, repeatable: repeatable) {
            try await self.request(
                method: "tools/call",
                params: .object([
                    "name": .string(name),
                    "arguments": arguments
                ]),
                options: options
            )
        }
        return try MCPCallToolResult(json: result)
    }

    public func tools() async throws -> [String: AITool] {
        toolsFromDefinitions(try await allToolDefinitions())
    }

    private func allToolDefinitions() async throws -> MCPListToolsResult {
        var definitions = try await listTools()
        var allTools = definitions.tools
        var cursors = Set<String>()
        while let cursor = definitions.nextCursor {
            guard cursors.insert(cursor).inserted else {
                throw MCPClientError(message: "Repeated MCP tools pagination cursor")
            }
            guard cursors.count < 100 else {
                throw MCPClientError(message: "MCP tools pagination exceeded 100 pages. Paginate manually with listTools(cursor:) and toolsFromDefinitions(_:).")
            }
            definitions = try await listTools(cursor: cursor)
            allTools.append(contentsOf: definitions.tools)
        }
        return MCPListToolsResult(tools: allTools)
    }

    public func toolsFromDefinitions(_ definitions: MCPListToolsResult) -> [String: AITool] {
        prepareToolDefinitions(definitions).tools.reduce(into: [String: AITool]()) { output, definition in
            output[definition.name] = tool(from: definition)
        }
    }

    /// Upstream `tools({ schemas })`: returns only the named server tools as
    /// typed (non-dynamic) tools using the caller's input schema. When an
    /// output schema is supplied, successful results are replaced by their
    /// validated `structuredContent` (or parsed first text content).
    public func tools(schemas: [String: MCPToolSchema]) async throws -> [String: AITool] {
        toolsFromDefinitions(try await allToolDefinitions(), schemas: schemas)
    }

    public func toolsFromDefinitions(_ definitions: MCPListToolsResult, schemas: [String: MCPToolSchema]) -> [String: AITool] {
        prepareToolDefinitions(definitions).tools.reduce(into: [String: AITool]()) { output, definition in
            guard let schema = schemas[definition.name] else { return }
            output[definition.name] = tool(from: definition, schema: schema)
        }
    }

    public func listResources(cursor: String? = nil, options: MCPRequestOptions? = nil) async throws -> MCPListResourcesResult {
        let result = try await request(
            method: "resources/list",
            params: cursor.map { .object(["cursor": .string($0)]) },
            options: options
        )
        return try MCPListResourcesResult(json: result)
    }

    public func readResource(uri: String, options: MCPRequestOptions? = nil) async throws -> MCPReadResourceResult {
        let result = try await request(
            method: "resources/read",
            params: .object(["uri": .string(uri)]),
            options: options
        )
        return try MCPReadResourceResult(json: result)
    }

    public func listResourceTemplates(options: MCPRequestOptions? = nil) async throws -> MCPListResourceTemplatesResult {
        try await listResourceTemplates(cursor: nil, options: options)
    }

    public func listResourceTemplates(cursor: String?, options: MCPRequestOptions? = nil) async throws -> MCPListResourceTemplatesResult {
        let result = try await request(
            method: "resources/templates/list",
            params: cursor.map { .object(["cursor": .string($0)]) },
            options: options
        )
        return try MCPListResourceTemplatesResult(json: result)
    }

    public func listPrompts(cursor: String? = nil, options: MCPRequestOptions? = nil) async throws -> MCPListPromptsResult {
        let result = try await request(
            method: "prompts/list",
            params: cursor.map { .object(["cursor": .string($0)]) },
            options: options
        )
        return try MCPListPromptsResult(json: result)
    }

    /// Omitting `arguments` omits the field from the `prompts/get` request,
    /// matching upstream `getPrompt({ name })`.
    public func getPrompt(name: String, arguments: JSONValue? = nil, options: MCPRequestOptions? = nil) async throws -> MCPGetPromptResult {
        let result = try await request(
            method: "prompts/get",
            params: .object([
                "name": .string(name),
                "arguments": arguments
            ]),
            options: options
        )
        return try MCPGetPromptResult(json: result)
    }

    @available(*, deprecated, renamed: "listPrompts(cursor:options:)")
    public func experimentalListPrompts(cursor: String? = nil, options: MCPRequestOptions? = nil) async throws -> MCPListPromptsResult {
        try await listPrompts(cursor: cursor, options: options)
    }

    @available(*, deprecated, renamed: "getPrompt(name:arguments:options:)")
    public func experimentalGetPrompt(name: String, arguments: JSONValue? = nil, options: MCPRequestOptions? = nil) async throws -> MCPGetPromptResult {
        try await getPrompt(name: name, arguments: arguments, options: options)
    }

    public func complete(
        ref: JSONValue,
        argument: MCPCompleteArgument,
        contextArguments: [String: String]? = nil,
        metadata: JSONValue? = nil,
        options: MCPRequestOptions? = nil
    ) async throws -> MCPCompleteResult {
        var params: [String: JSONValue] = [
            "ref": ref,
            "argument": argument.rawValue
        ]
        if let contextArguments {
            params["context"] = .object([
                "arguments": .object(contextArguments.mapValues(JSONValue.string))
            ])
        }
        if let metadata {
            params["_meta"] = metadata
        }
        let result = try await request(
            method: "completion/complete",
            params: .object(params),
            options: options
        )
        return try MCPCompleteResult(json: result)
    }

    public func onElicitationRequest(_ handler: MCPElicitationHandler?) {
        elicitationRequestHandler = handler
    }

    private func initialize() async throws {
        let externalSignal = initializationOptions?.abortSignal
        let timeout = initializationOptions?.effectiveTimeoutMilliseconds
        let timeoutController = timeout.map { _ in AIAbortController() }
        let timeoutTask: Task<Void, Never>? = if let timeout, let timeoutController {
            Task {
                let milliseconds = UInt64(max(0, timeout))
                let (nanoseconds, overflow) = milliseconds.multipliedReportingOverflow(by: 1_000_000)
                do {
                    try await Task.sleep(nanoseconds: overflow ? UInt64.max : nanoseconds)
                    timeoutController.abort(reason: "MCP client initialization timed out after \(timeout)ms", reasonName: "TimeoutError")
                } catch {}
            }
        } else {
            nil
        }
        defer { timeoutTask?.cancel() }
        let effectiveOptions = MCPRequestOptions(abortSignal: mergeAbortSignals(externalSignal, timeoutController?.signal))

        do {
            if externalSignal?.isAborted == true {
                throw MCPClientError(message: "MCP client initialization was aborted")
            }
            await transport.setInboundHandler { [weak self] message in
                await self?.receive(message)
            }
            await transport.setRequestHandler { [weak self] request in
                guard let self else {
                    return mcpJSONRPCErrorResponse(
                        id: request["id"],
                        code: -32603,
                        message: "MCP client has been released."
                    )
                }
                return await self.handleIncomingRequest(request)
            }
            try effectiveOptions.abortSignal?.throwIfAborted()
            isClosed = false
            try await mcpRunWithRequestOptions(
                effectiveOptions,
                timeoutMessage: { timeout in "MCP client initialization timed out after \(timeout)ms" },
                abortMessage: "MCP client initialization was aborted"
            ) { [transport] _ in
                try await transport.start()
            }

            if let initialInitializeResult {
                try await applyInitializeResult(initialInitializeResult)
                return
            }

            if protocolVersionDiscovery, transport.supportsProtocolVersionDiscovery {
                let discovered = try await tryProtocolDiscovery(options: effectiveOptions)
                if discovered {
                    return
                }
            }

            protocolEra = .legacy
            protocolVersion = Self.latestLegacyProtocolVersion
            await transport.setProtocolVersion(protocolVersion)
            let result = try await request(
                method: "initialize",
                params: .object([
                    "protocolVersion": .string(Self.latestLegacyProtocolVersion),
                    "capabilities": clientCapabilities,
                    "clientInfo": clientInfo.jsonValue
                ]),
                skipCapabilityCheck: true,
                options: effectiveOptions
            )
            try await applyInitializeResult(result)
            try effectiveOptions.abortSignal?.throwIfAborted()
            try await notify(method: "notifications/initialized", options: effectiveOptions)
            try effectiveOptions.abortSignal?.throwIfAborted()
        } catch {
            try? await close()
            if timeoutController?.signal.isAborted == true, let timeout {
                throw MCPClientError(message: "MCP client initialization timed out after \(timeout)ms")
            }
            if externalSignal?.isAborted == true {
                throw MCPClientError(message: "MCP client initialization was aborted")
            }
            throw error
        }
    }

    private func tryProtocolDiscovery(options: MCPRequestOptions) async throws -> Bool {
        protocolEra = .modern
        protocolVersion = Self.latestProtocolVersion
        await transport.setProtocolVersion(protocolVersion)

        do {
            let result = try await request(
                method: "server/discover",
                skipCapabilityCheck: true,
                options: MCPRequestOptions(
                    abortSignal: options.abortSignal,
                    timeoutMilliseconds: transport.waitsForProtocolVersionDiscovery ? nil : 1_000
                )
            )
            try applyDiscoverResult(result)
            return true
        } catch let error as MCPClientError {
            if let code = error.code, [-32020, -32021, -32022].contains(code) {
                if code == -32022, let values = error.data?["supported"]?.arrayValue,
                   values.allSatisfy({ $0.stringValue != nil }) {
                    let supported = values.compactMap(\.stringValue)
                    if !supported.contains(protocolVersion), supported.contains(where: { $0 <= Self.latestLegacyProtocolVersion && Self.supportedProtocolVersions.contains($0) }) {
                        throw MCPClientError(message: "MCP server rejected protocol version \(protocolVersion) during discovery. Server-supported versions: \(supported.joined(separator: ", ")). The client does not automatically switch to legacy initialization after this error. If this is a known legacy server, set protocolVersionDiscovery: false to use initialize.", code: error.code, data: error.data, statusCode: error.statusCode, url: error.url, responseBody: error.responseBody, cause: error)
                    }
                }
                throw error
            }
            return false
        } catch {
            if transport.waitsForProtocolVersionDiscovery { throw error }
            return false
        }
    }

    private func applyDiscoverResult(_ result: JSONValue) throws {
        guard let supportedVersions = result["supportedVersions"]?.arrayValue?.compactMap(\.stringValue),
              result["supportedVersions"]?.arrayValue?.count == supportedVersions.count,
              let capabilities = result["capabilities"]?.objectValue,
              capabilities["extensions"] == nil || capabilities["extensions"]?.objectValue != nil else {
            throw MCPClientError(message: "Server sent invalid protocol discovery result.")
        }
        guard supportedVersions.contains(protocolVersion) else {
            throw MCPClientError(
                message: "Server does not support the requested protocol version: \(protocolVersion)"
            )
        }

        if let serverInfoValue = result["_meta"]?["io.modelcontextprotocol/serverInfo"] {
            serverInfo = try MCPImplementation(json: serverInfoValue)
        }
        serverCapabilities = .object(capabilities)
        instructions = result["instructions"]?.stringValue
        initializeResult = .object([
            "protocolVersion": .string(protocolVersion),
            "capabilities": serverCapabilities,
            "serverInfo": serverInfo.jsonValue,
            "instructions": instructions.map(JSONValue.string)
        ])
    }

    private func applyInitializeResult(_ result: JSONValue) async throws {
        let capabilities = result["capabilities"] ?? .object([:])
        guard let protocolVersion = result["protocolVersion"]?.stringValue,
              capabilities["extensions"] == nil || capabilities["extensions"]?.objectValue != nil else {
            throw MCPClientError(message: "Server sent invalid initialize result.")
        }
        guard Self.supportedProtocolVersions.contains(protocolVersion) else {
            throw MCPClientError(message: "Server's protocol version is not supported: \(protocolVersion)")
        }
        serverCapabilities = capabilities
        protocolEra = .legacy
        self.protocolVersion = protocolVersion
        serverInfo = try MCPImplementation(json: result["serverInfo"] ?? .object([:]))
        initializeResult = result
        instructions = result["instructions"]?.stringValue
        await transport.setProtocolVersion(protocolVersion)
    }

    private func handleIncomingRequest(_ message: JSONValue) async -> JSONValue {
        let id = message["id"]
        guard let method = message["method"]?.stringValue else {
            return mcpJSONRPCErrorResponse(id: id, code: -32600, message: "Invalid MCP request.")
        }

        if method == "ping" {
            return mcpJSONRPCResultResponse(id: id, result: .object([:]))
        }

        guard method == "elicitation/create" else {
            return mcpJSONRPCErrorResponse(
                id: id,
                code: -32601,
                message: "Unsupported request method: \(method)"
            )
        }

        guard let elicitationRequestHandler else {
            return mcpJSONRPCErrorResponse(
                id: id,
                code: -32601,
                message: "No elicitation handler registered on client"
            )
        }

        let request: MCPElicitationRequest
        do {
            request = try MCPElicitationRequest(params: message["params"] ?? .object([:]))
        } catch let error as MCPClientError {
            return mcpJSONRPCErrorResponse(
                id: id,
                code: -32602,
                message: "Invalid elicitation request: \(error.message)",
                data: error.data
            )
        } catch {
            return mcpJSONRPCErrorResponse(id: id, code: -32602, message: "Invalid elicitation request: \(error)")
        }

        // Handler failures are internal errors (-32603) carrying the error
        // message, and are also reported through `onUncaughtError`.
        do {
            let result = try await elicitationRequestHandler(request)
            return mcpJSONRPCResultResponse(id: id, result: result.rawValue)
        } catch {
            onUncaughtError?(error)
            let errorMessage: String
            if let error = error as? MCPClientError {
                errorMessage = error.message
            } else {
                errorMessage = (error as NSError).localizedDescription
            }
            return mcpJSONRPCErrorResponse(id: id, code: -32603, message: errorMessage)
        }
    }

    private func request(
        method: String,
        params: JSONValue? = nil,
        skipCapabilityCheck: Bool = false,
        options: MCPRequestOptions? = nil
    ) async throws -> JSONValue {
        guard !isClosed else {
            throw MCPClientError(message: "Attempted to send a request from a closed client")
        }
        if !skipCapabilityCheck {
            try assertCapability(capabilityName(for: method), method: method)
        }
        let scopedOptions = MCPRequestOptions(
            abortSignal: mergeAbortSignals(options?.abortSignal, closeController.signal),
            maxTotalTimeoutMilliseconds: options?.maxTotalTimeoutMilliseconds
        )
        return try await mcpRunWithRequestOptions(
            scopedOptions,
            timeoutMessage: { timeout in "Request timed out after \(timeout)ms" },
            abortMessage: "Request was aborted",
            abortError: { [closed = closeController.signal] in MCPClientError(message: closed.isAborted ? "Connection closed" : "Request was aborted") }
        ) { effectiveOptions in
            try await self.requestRounds(method: method, params: params, options: effectiveOptions, requestOptions: options)
        }
    }

    private enum InputRound: Sendable {
        case complete(JSONValue)
        case next([String: JSONValue])
    }

    /// Continuations always rebuild from the original request. Answers and
    /// opaque state from an earlier round never leak into a later one.
    private func requestRounds(method: String, params: JSONValue?, options: MCPRequestOptions, requestOptions: MCPRequestOptions?) async throws -> JSONValue {
        var nextParams = params?.objectValue ?? [:]
        for round in 0...10 {
            let callParams = nextParams
            let outcome: InputRound
            do {
                outcome = try await mcpRunWithRequestOptions(
                    MCPRequestOptions(
                        abortSignal: options.abortSignal,
                        timeoutMilliseconds: requestOptions?.timeoutMilliseconds,
                        onProgress: requestOptions?.onProgress,
                        resetTimeoutOnProgress: requestOptions?.resetTimeoutOnProgress ?? false
                    ),
                    timeoutMessage: { "Request timed out after \($0)ms" },
                    abortMessage: "Request was aborted",
                    abortError: { [closed = closeController.signal] in MCPClientError(message: closed.isAborted ? "Connection closed" : "Request was aborted") }
                ) { roundOptions in
                    try await self.requestRound(method: method, originalParams: params, params: callParams, round: round, options: roundOptions)
                }
            } catch let error as MCPClientError {
                throw error
            } catch {
                // Upstream only wraps failures inside the modern multi-round
                // request loop; single legacy requests and discovery reject
                // with the transport's original error.
                guard protocolEra == .modern, ["tools/call", "prompts/get", "resources/read"].contains(method) else {
                    throw error
                }
                throw MCPClientError(message: "Failed to process server response", cause: error)
            }
            switch outcome {
            case let .complete(value): return value
            case let .next(params): nextParams = params
            }
        }
        throw MCPClientError(message: "Request still requires input after 10 rounds")
    }

    private func requestRound(method: String, originalParams: JSONValue?, params: [String: JSONValue], round: Int, options: MCPRequestOptions) async throws -> InputRound {
        try Task.checkCancellation(); try options.abortSignal?.throwIfAborted()
        guard !isClosed else { throw MCPClientError(message: "MCP client closed during request.") }
        let id = requestID; requestID += 1
        var prepared = modernRequestParams(from: originalParams == nil && params.isEmpty ? nil : .object(params))
        if let callback = options.onProgress {
            var object = prepared?.objectValue ?? [:]
            var metadata = object["_meta"]?.objectValue ?? [:]
            metadata["progressToken"] = .number(Double(id))
            object["_meta"] = .object(metadata)
            prepared = .object(object)
            progress[id] = (Observer(callback, report: onUncaughtError), options.progressClock, options.abortSignal)
        }
        defer { progress[id] = nil }
        let message = JSONValue.object(["jsonrpc": "2.0", "id": .number(Double(id)), "method": .string(method), "params": prepared])
        var requestOptions = options
        requestOptions.transportHeaders = try toolRequestHeaders(method: method, params: prepared)
        let response: JSONValue
        do {
            let dropsReplies = transport.dropsAbortedResponses
            let registration = options.abortSignal?.addAbortHandler { [weak self, cancelled, closed = closeController.signal] reason in
                guard !closed.isAborted else { return }
                if !dropsReplies { cancelled.record(id) }
                Task { await self?.sendCancellationNotification(id, reason: reason) }
            }
            defer { registration?.cancel() }
            response = try await transport.request(message, options: requestOptions)
        }
        progress[id] = nil
        try options.abortSignal?.throwIfAborted()
        let value = try result(from: response, expectedID: id)
        guard protocolEra == .modern, value["resultType"]?.stringValue == "input_required" else { return .complete(value) }
        guard ["tools/call", "resources/read", "prompts/get"].contains(method) else {
            throw MCPClientError(message: "Input-required results are not supported for \(method) on protocol \(protocolVersion)")
        }
        guard round < 10 else { throw MCPClientError(message: "Request still requires input after 10 rounds") }
        options.progressClock?.reset()
        let state = value["requestState"]
        let input = value["inputRequests"]
        guard (state == nil || state?.stringValue != nil), (input == nil || input?.objectValue != nil), input != nil || state != nil else {
            throw MCPClientError(message: "Failed to process server response: invalid input_required result")
        }
        let requests = input?.objectValue ?? [:]
        var answers: [String: JSONValue] = [:]
        for (key, request) in requests.sorted(by: { $0.key < $1.key }) {
            try Task.checkCancellation(); try options.abortSignal?.throwIfAborted()
            let method = request["method"]?.stringValue ?? "unknown"
            guard method == "elicitation/create", request["params"]?["mode"] == nil || request["params"]?["mode"] == "form" else {
                throw MCPClientError(message: "Unsupported input request: \(method). Only form elicitation is supported.")
            }
            guard let handler = elicitationRequestHandler else {
                throw MCPClientError(message: "Server requested input, but no handler is registered. Use onElicitationRequest to handle elicitation.")
            }
            guard request["params"]?["requestedSchema"]?["type"] == "object" else {
                throw MCPClientError(message: "Failed to process server response: form requestedSchema must be an object schema")
            }
            let answer = try await handler(MCPElicitationRequest(params: request["params"] ?? .object([:])))
            try Task.checkCancellation(); try options.abortSignal?.throwIfAborted()
            guard ["accept", "decline", "cancel"].contains(answer.rawValue["action"]?.stringValue ?? ""),
                  answer.rawValue["content"] == nil || answer.rawValue["content"]?.objectValue != nil else {
                throw MCPClientError(message: "Failed to process elicitation response")
            }
            answers[key] = answer.rawValue
        }
        if answers.isEmpty { try await Task.sleep(nanoseconds: 250_000_000) }
        try options.abortSignal?.throwIfAborted()
        guard !isClosed else { throw MCPClientError(message: "Connection closed") }
        var next = originalParams?.objectValue ?? [:]
        if !answers.isEmpty { next["inputResponses"] = .object(answers) }
        if let state { next["requestState"] = state }
        return .next(next)
    }

    private func notify(
        method: String,
        params: JSONValue? = nil,
        options: MCPRequestOptions? = nil
    ) async throws {
        let message = JSONValue.object([
            "jsonrpc": .string("2.0"),
            "method": .string(method),
            "params": params
        ])
        try await mcpRunWithRequestOptions(
            options,
            timeoutMessage: { timeout in "Request timed out after \(timeout)ms" },
            abortMessage: "Request was aborted"
        ) { [transport] effectiveOptions in
            try effectiveOptions.abortSignal?.throwIfAborted()
            try await transport.notify(message)
        }
    }

    private func result(from response: JSONValue, expectedID: Int) throws -> JSONValue {
        if let responseID = response["id"]?.intValue, responseID != expectedID {
            throw MCPClientError(message: "Protocol error: received response for id \(responseID), expected \(expectedID).")
        }
        if let error = response["error"] {
            throw MCPClientError(
                message: error["message"]?.stringValue ?? "Unknown MCP error.",
                code: error["code"]?.intValue,
                data: error["data"]
            )
        }
        guard let result = response["result"] else {
            throw MCPClientError(message: "Expected MCP JSON-RPC response with result.")
        }
        if protocolEra == .modern {
            guard let resultType = result["resultType"]?.stringValue else {
                throw MCPClientError(message: "Modern MCP result is missing resultType")
            }
            guard ["complete", "input_required"].contains(resultType) else { throw MCPClientError(message: "Unknown modern MCP resultType.") }
        }
        return result
    }

    private func assertCapability(_ capability: String, method: String) throws {
        guard capability != "initialize" else { return }
        guard ["tools", "resources", "prompts", "events", "completions"].contains(capability) else {
            throw MCPClientError(message: "Unsupported method: \(method)")
        }
        // Upstream checks truthiness, so an explicit `null`/`false` capability
        // is treated as absent.
        switch serverCapabilities[capability] {
        case nil, .null?, .bool(false)?:
            if capability == "events",
               let eventsExtension = serverCapabilities["extensions"]?[mcpEventsExtensionName],
               eventsExtension != .null {
                return
            }
            throw MCPClientError(message: "Server does not support \(capability)")
        default:
            return
        }
    }

    private func capabilityName(for method: String) -> String {
        switch method {
        case "tools/list", "tools/call": return "tools"
        case "resources/list", "resources/read", "resources/templates/list": return "resources"
        case "prompts/list", "prompts/get": return "prompts"
        case "events/list", "events/subscribe", "events/unsubscribe": return "events"
        case "completion/complete": return "completions"
        default: return method
        }
    }

    private func modernRequestParams(from params: JSONValue?) -> JSONValue? {
        guard protocolEra == .modern else { return params }
        var object = params?.objectValue ?? [:]
        var metadata = object["_meta"]?.objectValue ?? [:]
        metadata["io.modelcontextprotocol/protocolVersion"] = .string(protocolVersion)
        metadata["io.modelcontextprotocol/clientCapabilities"] = clientCapabilities
        metadata["io.modelcontextprotocol/clientInfo"] = clientInfo.jsonValue
        object["_meta"] = .object(metadata)
        return .object(object)
    }

    private func toolRequestHeaders(method: String, params: JSONValue?) throws -> [String: String]? {
        guard protocolEra == .modern,
              method == "tools/call",
              let toolName = params?["name"]?.stringValue,
              let bindings = toolHeaderBindings[toolName],
              !bindings.isEmpty,
              let arguments = params?["arguments"] else {
            return nil
        }
        do {
            return try createMCPToolHeaders(bindings: bindings, arguments: arguments)
        } catch {
            throw MCPClientError(message: "Failed to create MCP headers for tool \"\(toolName)\"")
        }
    }

    private func prepareToolDefinitions(
        _ definitions: MCPListToolsResult,
        resetHeaderBindings: Bool = false
    ) -> MCPListToolsResult {
        guard protocolEra == .modern, transport.supportsMCPToolParameterHeaders else {
            return definitions
        }
        if resetHeaderBindings {
            toolHeaderBindings.removeAll()
        }

        let tools = definitions.tools.filter { definition in
            switch mcpToolHeaderBindings(from: definition.inputSchema) {
            case let .success(bindings):
                toolHeaderBindings[definition.name] = bindings
                return true
            case let .failure(error):
                onUncaughtError?(MCPClientError(
                    message: "Ignoring MCP tool \"\(definition.name)\": \(error)"
                ))
                return false
            }
        }
        var rawValue = definitions.rawValue.objectValue ?? [:]
        rawValue["tools"] = .array(tools.map(\.jsonValue))
        return MCPListToolsResult(
            tools: tools,
            nextCursor: definitions.nextCursor,
            metadata: definitions.metadata,
            resultType: definitions.resultType,
            rawValue: .object(rawValue)
        )
    }

    /// Mirrors `retryWithExponentialBackoff` from provider-utils: 2s initial
    /// delay doubling per retry, abort-aware waits, unwrapped first-attempt
    /// failures and `MCPClientError` wrappers for exhausted/non-retryable
    /// later attempts.
    private func callToolWithRetry(
        options: MCPRequestOptions?,
        repeatable: Bool,
        execute: () async throws -> JSONValue
    ) async throws -> JSONValue {
        guard maxRetries > 0 else {
            return try await execute()
        }
        var errors: [Error] = []
        var delayMilliseconds = toolCallRetryInitialDelayMilliseconds
        while true {
            do {
                return try await execute()
            } catch {
                if error is CancellationError || options?.abortSignal?.isAborted == true {
                    throw error
                }
                errors.append(error)
                let tryNumber = errors.count
                let errorMessage = mcpRetryErrorMessage(error)
                if tryNumber > maxRetries {
                    throw MCPClientError(
                        message: "Failed after \(tryNumber) attempts. Last error: \(errorMessage)",
                        cause: error
                    )
                }
                guard mcpShouldRetryToolCall(error, repeatable: repeatable) else {
                    if tryNumber == 1 { throw error }
                    throw MCPClientError(
                        message: "Failed after \(tryNumber) attempts with non-retryable error: '\(errorMessage)'",
                        cause: error
                    )
                }
                try await mcpRetryDelay(milliseconds: delayMilliseconds, abortSignal: options?.abortSignal)
                delayMilliseconds *= 2
            }
        }
    }

    /// Test hook for the provider-utils retry delay (2000ms by default).
    func setToolCallRetryInitialDelayMilliseconds(_ milliseconds: Int) {
        toolCallRetryInitialDelayMilliseconds = milliseconds
    }

    private func tool(from definition: MCPToolDefinition, schema: MCPToolSchema? = nil) -> AITool {
        // Existing connected conversion omits invalid app metadata on its
        // nonthrowing path. Detached definitions validate it before conversion.
        let tool = MCPForwardedTool(
            definition: definition,
            clientName: clientInfo.name,
            appMeta: try? MCPApps.toolMeta(from: definition)
        )
        return tool.makeTool(schema: schema) { [self] arguments, context in
            // Like upstream, converted tools keep their client alive; the
            // client never retains its tools, so there is no cycle.
            try context.abortSignal?.throwIfAborted()
            let result = try await self.callTool(
                name: definition.name,
                arguments: arguments,
                options: context.abortSignal.map { MCPRequestOptions(abortSignal: $0) },
                repeatable: definition.toolAnnotations?.readOnlyHint == true || definition.toolAnnotations?.idempotentHint == true
            )
            return try mcpTypedToolOutput(result, outputSchema: schema?.outputSchema, toolName: definition.name)
        }
    }
}

private final class MCPRequestRace<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var timeoutTask: Task<Void, Never>?
    private var operationTask: Task<Void, Never>?
    private var abortRegistration: AIAbortHandlerRegistration?
    private var completed = false

    init(continuation: CheckedContinuation<Value, Error>) {
        self.continuation = continuation
    }

    func install(
        timeoutTask: Task<Void, Never>?,
        operationTask: Task<Void, Never>,
        abortRegistration: AIAbortHandlerRegistration?
    ) {
        lock.lock()
        if completed {
            lock.unlock()
            timeoutTask?.cancel()
            operationTask.cancel()
            abortRegistration?.cancel()
            return
        }
        self.timeoutTask = timeoutTask
        self.operationTask = operationTask
        self.abortRegistration = abortRegistration
        lock.unlock()
    }

    func resolve(_ result: Result<Value, Error>) {
        lock.lock()
        guard !completed, let continuation else {
            lock.unlock()
            return
        }
        completed = true
        self.continuation = nil
        let timeoutTask = self.timeoutTask
        let operationTask = self.operationTask
        let abortRegistration = self.abortRegistration
        self.timeoutTask = nil
        self.operationTask = nil
        self.abortRegistration = nil
        lock.unlock()

        timeoutTask?.cancel()
        operationTask?.cancel()
        abortRegistration?.cancel()
        continuation.resume(with: result)
    }
}

private func mcpNanoseconds(_ milliseconds: Int) -> UInt64 {
    let (value, overflow) = UInt64(max(0, milliseconds)).multipliedReportingOverflow(by: 1_000_000)
    return overflow ? UInt64.max : value
}

private func mcpRunWithRequestOptions<Value: Sendable>(
    _ options: MCPRequestOptions?,
    timeoutMessage: @escaping @Sendable (Int) -> String,
    abortMessage: String,
    abortError: (@Sendable () -> MCPClientError)? = nil,
    operation: @escaping @Sendable (MCPRequestOptions) async throws -> Value
) async throws -> Value {
    let externalSignal = options?.abortSignal
    if externalSignal?.isAborted == true {
        throw abortError?() ?? MCPClientError(message: abortMessage)
    }
    let timeout = options?.effectiveTimeoutMilliseconds
    if let timeout, timeout <= 0 { throw MCPClientError(message: timeoutMessage(timeout)) }
    guard externalSignal != nil || timeout != nil else {
        return try await operation(options ?? MCPRequestOptions())
    }

    let timeoutController = timeout.map { _ in AIAbortController() }
    let combinedSignal = mergeAbortSignals(externalSignal, timeoutController?.signal)
    let timing = MCPRequestTiming.active
    let clock = options?.resetTimeoutOnProgress == true && timeout != nil ? MCPProgressClock(now: timing.now) : nil
    let effectiveOptions: MCPRequestOptions = {
        var copy = MCPRequestOptions(abortSignal: combinedSignal, transportHeaders: options?.transportHeaders)
        copy.onProgress = options?.onProgress
        copy.progressClock = clock
        return copy
    }()

    return try await withCheckedThrowingContinuation { continuation in
        let race = MCPRequestRace<Value>(continuation: continuation)
        let abortRegistration = externalSignal?.addAbortHandler { _ in
            race.resolve(.failure(abortError?() ?? MCPClientError(message: abortMessage)))
        }
        let timeoutTask: Task<Void, Never>? = if let timeout, let timeoutController {
            Task {
                let duration = mcpNanoseconds(timeout)
                do {
                    if let clock {
                        while true {
                            let remaining = clock.remaining(duration)
                            if remaining == 0 { break }
                            try await timing.sleep(remaining)
                        }
                    } else {
                        try await timing.sleep(duration)
                    }
                    try Task.checkCancellation()
                    let message = timeoutMessage(timeout)
                    timeoutController.abort(reason: message, reasonName: "TimeoutError")
                    race.resolve(.failure(MCPClientError(message: message)))
                } catch {}
            }
        } else {
            nil
        }

        let operationTask = Task {
            do {
                try effectiveOptions.abortSignal?.throwIfAborted()
                let value = try await operation(effectiveOptions)
                if externalSignal?.isAborted == true {
                    race.resolve(.failure(abortError?() ?? MCPClientError(message: abortMessage)))
                } else if timeoutController?.signal.isAborted == true, let timeout {
                    race.resolve(.failure(MCPClientError(message: timeoutMessage(timeout))))
                } else {
                    race.resolve(.success(value))
                }
            } catch {
                if externalSignal?.isAborted == true {
                    race.resolve(.failure(abortError?() ?? MCPClientError(message: abortMessage)))
                } else if timeoutController?.signal.isAborted == true, let timeout {
                    race.resolve(.failure(MCPClientError(message: timeoutMessage(timeout))))
                } else {
                    race.resolve(.failure(error))
                }
            }
        }
        race.install(
            timeoutTask: timeoutTask,
            operationTask: operationTask,
            abortRegistration: abortRegistration
        )
    }
}

private func mcpShouldRetryToolCall(_ error: Error, repeatable: Bool) -> Bool {
    let statusCode = (error as? MCPClientError)?.statusCode ?? (error as? AIAPICallError)?.statusCode
    if let status = statusCode {
        return repeatable && (status == 408 || status == 409 || status == 429 || status >= 500)
    }
    // A refused connection cannot have delivered the call. A reset or timeout can.
    if let error = error as? URLError {
        return error.code == .cannotConnectToHost || (repeatable && [.networkConnectionLost, .timedOut].contains(error.code))
    }
    if let error = error as? POSIXError {
        return error.code == .ECONNREFUSED || (repeatable && [.ECONNRESET, .ETIMEDOUT, .EPIPE].contains(error.code))
    }
    return false
}
private func mcpRetryErrorMessage(_ error: Error) -> String {
    if let error = error as? MCPClientError { return error.message }
    return getErrorMessage(error)
}

private func mcpRetryDelay(milliseconds: Int, abortSignal: AIAbortSignal?) async throws {
    try abortSignal?.throwIfAborted()
    guard milliseconds > 0 else { return }
    let (nanoseconds, overflow) = UInt64(milliseconds).multipliedReportingOverflow(by: 1_000_000)
    try await Task.sleep(nanoseconds: overflow ? UInt64.max : nanoseconds)
    try abortSignal?.throwIfAborted()
}

/// Explicit schemas for `MCPClient.tools(schemas:)`.
public struct MCPToolSchema: Sendable {
    public var inputSchema: JSONValue
    public var outputSchema: JSONValue?

    public init(inputSchema: JSONValue, outputSchema: JSONValue? = nil) {
        self.inputSchema = inputSchema
        self.outputSchema = outputSchema
    }
}

/// Upstream `extractStructuredContent`: tool errors bypass validation.
private func mcpTypedToolOutput(_ result: MCPCallToolResult, outputSchema: JSONValue?, toolName: String) throws -> JSONValue {
    guard let outputSchema, !result.isError else { return result.rawValue }
    if let structuredContent = result.structuredContent, structuredContent != .null {
        do {
            try AIJSONSchemaValidator.validate(structuredContent, schema: outputSchema)
        } catch {
            throw MCPClientError(
                message: "Tool \"\(toolName)\" returned structuredContent that does not match the expected outputSchema",
                cause: error
            )
        }
        return structuredContent
    }
    if let text = result.content.first(where: { $0["type"] == "text" })?["text"]?.stringValue {
        let parsed = safeParseJSON(text, schema: outputSchema)
        guard parsed.success, let value = parsed.value else {
            throw MCPClientError(
                message: "Tool \"\(toolName)\" returned content that does not match the expected outputSchema",
                cause: MCPClientError(message: parsed.errorDescription ?? "Invalid JSON")
            )
        }
        return value
    }
    throw MCPClientError(message: "Tool \"\(toolName)\" did not return structuredContent or parseable text content")
}
