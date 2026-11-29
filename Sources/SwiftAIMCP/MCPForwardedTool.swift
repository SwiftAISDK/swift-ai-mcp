import SwiftAI
import SwiftAIProvider

/// A dynamic tool declaration that can be sent to a model independently of
/// the connection or process that executes it.
public struct MCPForwardedTool: Sendable {
    public let definition: MCPToolDefinition
    public let title: String?
    public let inputSchema: JSONValue
    public let metadata: [String: JSONValue]

    /// Use this value in `LanguageModelRequest.tools` for externally handled calls.
    public var schema: JSONValue {
        var object = inputSchema.objectValue ?? [:]
        if let description = definition.description {
            object["description"] = .string(description)
        }
        return .object(object)
    }

    /// Formats a result supplied by the application as model-facing content.
    public func toModelOutput(_ output: JSONValue) -> JSONValue {
        mcpToolModelOutput(from: output)
    }

    /// Binds the declaration to the executor that owns the tool.
    public func forwarding(
        execute: @escaping @Sendable (JSONValue, AIToolExecutionContext) async throws -> JSONValue
    ) -> AITool {
        makeTool(execute: execute)
    }

    init(definition: MCPToolDefinition, clientName: String? = nil, appMeta: MCPAppToolMeta?) {
        self.definition = definition
        var schema = definition.inputSchema.objectValue ?? ["type": .string("object")]
        if schema["properties"] == nil {
            schema["properties"] = .object([:])
        }
        schema["additionalProperties"] = .bool(false)
        inputSchema = .object(schema)

        title = definition.title ?? definition.toolAnnotations?.title
        var metadata: [String: JSONValue] = ["toolName": .string(definition.name)]
        if let clientName {
            metadata["clientName"] = .string(clientName)
        }
        if let title {
            metadata["title"] = .string(title)
        }
        if let annotations = definition.toolAnnotations {
            metadata["annotations"] = annotations.jsonValue
        }
        if let appMeta, appMeta.resourceURI != nil, var app = appMeta.rawValue.objectValue {
            app["mimeType"] = .string(MCPApps.appMIMEType)
            metadata["app"] = .object(app)
        }
        self.metadata = metadata
    }

    func makeTool(
        schema: MCPToolSchema? = nil,
        execute: @escaping @Sendable (JSONValue, AIToolExecutionContext) async throws -> JSONValue
    ) -> AITool {
        var mcpProviderMetadata = metadata
        mcpProviderMetadata["_meta"] = definition.metadata
        var tool = AITool.dynamic(
            name: definition.name,
            description: definition.description,
            parameters: schema?.inputSchema ?? inputSchema,
            providerMetadata: ["mcp": .object(mcpProviderMetadata)],
            toModelOutput: { toModelOutput($0.output) },
            executeWithContext: execute,
            execute: { try await execute($0, AIToolExecutionContext()) }
        )
        tool.dynamic = schema == nil
        tool.title = title
        tool.metadata = metadata
        return tool
    }
}

/// Validates and converts tool definitions without connecting or executing them.
public func createMCPTools(_ definitions: [MCPToolDefinition]) throws -> [String: MCPForwardedTool] {
    do {
        for definition in definitions {
            guard definition.inputSchema.objectValue != nil,
                  definition.inputSchema["properties"] == nil || definition.inputSchema["properties"]?.objectValue != nil,
                  definition.outputSchema == nil || definition.outputSchema?.objectValue != nil,
                  definition.metadata == nil || definition.metadata?.objectValue != nil else {
                throw MCPClientError(message: "Invalid schema or metadata for tool \"\(definition.name)\"")
            }
            _ = try validatedMCPToolAnnotations(definition.annotations)
        }
    } catch {
        throw MCPClientError(message: "Invalid MCP tool definitions", cause: error)
    }

    return try definitions.reduce(into: [:]) { tools, definition in
        guard tools[definition.name] == nil else {
            throw MCPClientError(message: "Duplicate MCP tool name \"\(definition.name)\"")
        }
        do {
            tools[definition.name] = MCPForwardedTool(definition: definition, appMeta: try MCPApps.toolMeta(from: definition))
        } catch {
            throw MCPClientError(message: "Invalid MCP tool definition \"\(definition.name)\"", cause: error)
        }
    }
}

/// Decodes an externally supplied JSON array of MCP tool definitions.
public func createMCPTools(fromJSON definitions: JSONValue) throws -> [String: MCPForwardedTool] {
    let typed: [MCPToolDefinition]
    do {
        guard let values = definitions.arrayValue else {
            throw MCPClientError(message: "Expected an array of MCP tool definitions")
        }
        typed = try values.map { value in
            guard value["inputSchema"] != nil,
                  value["title"] == nil || value["title"]?.stringValue != nil,
                  value["description"] == nil || value["description"]?.stringValue != nil else {
                throw MCPClientError(message: "Invalid MCP tool definition fields")
            }
            return try MCPToolDefinition(json: value)
        }
    } catch {
        throw MCPClientError(message: "Invalid MCP tool definitions", cause: error)
    }
    return try createMCPTools(typed)
}
