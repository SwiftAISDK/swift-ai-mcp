import Foundation
import SwiftAIProvider
import SwiftAIMCP
import Testing

private let webCart = WebMCPTool(
    name: "getCart", title: "Shopping cart", description: "Read the current cart",
    origin: "https://shop.example", window: "cart-frame"
)
private let otherOrigin = "https://other.example"

@Suite struct WebMCPTransportTests {
    @Test func discoversSchemasAndBrowserMetadataThroughThePublicClient() async throws {
        var tool = webCart
        tool.inputSchema = ["type": "object", "additionalProperties": ["type": "string"]]
        tool.outputSchema = ["type": "object", "properties": ["items": ["type": "number"]]]
        tool.annotations = [
            "readOnlyHint": true, "untrustedContentHint": true, "consequentialHint": false, "debugging": false
        ]
        let (client, _, context) = try await connect(tools: [tool], fromOrigins: [tool.origin])
        #expect(await client.serverInfo.name == "webmcp")
        #expect(await client.initializeResult["capabilities"] == ["tools": [:]])
        let definitions = try await client.listTools()
        let definition = try #require(definitions.tools.first)
        #expect(definitions.tools.count == 1)
        #expect(await context.lookups == [[tool.origin]])
        #expect(definition.name.range(of: #"^webmcp_[A-Za-z0-9_-]{43}_getCart$"#, options: .regularExpression) != nil)
        #expect(definition.title == tool.title)
        #expect(definition.description == tool.description)
        #expect(definition.inputSchema == tool.inputSchema)
        #expect(definition.outputSchema == tool.outputSchema)
        #expect(definition.annotations == ["readOnlyHint": true])
        #expect(definition.metadata == ["ai-sdk.dev/webmcp": [
            "name": .string(tool.name), "origin": .string(tool.origin), "annotations": .object(tool.annotations ?? [:])
        ]])
        let serialized = try JSONEncoder().encode(definitions.rawValue)
        #expect(!String(decoding: serialized, as: UTF8.self).contains("window"))
        #expect(!String(decoding: serialized, as: UTF8.self).contains("cart-frame"))
        try await client.close()
    }

    struct OutputFixture: Sendable {
        let serialized: String
        let value: JSONValue
        let text: String
    }

    @Test(arguments: [
        OutputFixture(serialized: #"{"items":2}"#, value: ["items": 2], text: #"{"items":2}"#),
        OutputFixture(serialized: #""Cart is empty""#, value: "Cart is empty", text: "Cart is empty"),
        OutputFixture(serialized: "null", value: .null, text: "null"),
        OutputFixture(serialized: "[1,true]", value: [1, true], text: "[1,true]"),
        OutputFixture(serialized: #"{"isError":true,"content":[]}"#, value: ["isError": true, "content": []], text: #"{"isError":true,"content":[]}"#)
    ])
    func serializedWebOutputStaysApplicationData(_ fixture: OutputFixture) async throws {
        let (client, _, context) = try await connect(execute: { _, _, _ in fixture.serialized })
        let tools = try await client.tools()
        let cart = try #require(tools["getCart"])
        #expect(cart.parameters["type"] == "object")
        let result = try await cart.execute(["productId": "shirt"])
        let invocation = try #require(await context.calls.last)
        #expect(invocation.tool == webCart)
        #expect(invocation.input == ["productId": "shirt"])
        #expect(!invocation.signal.isAborted)
        let content: JSONValue = [["type": "text", "text": .string(fixture.text)]]
        #expect(result["content"] == content)
        #expect(result["structuredContent"] == fixture.value)
        #expect(result["isError"] == false)
        #expect(try await cart.toModelOutput?(.init(toolCallID: "1", input: [:], output: result)) == [
            "type": "content", "value": content
        ])
        try await client.close()
    }

    @Test func discoversBeforeDirectCallAndSuppliesEmptyArguments() async throws {
        let (client, _, context) = try await connect()
        _ = try await client.callTool(name: "getCart")
        #expect(await context.lookups == [nil])
        try await assertInvocation(context, of: webCart)
        try await client.close()
    }

    @Test func sameOriginSourceFramesRemainBoundAcrossDiscoveryReordering() async throws {
        var page = webCart
        page.title = nil
        page.window = nil
        page.source = "page"
        var frame = page
        frame.source = "other-frame"
        let (client, _, context) = try await connect(tools: [page, frame])
        #expect(try await names(client) == ["getCart", "getCart_2"])
        await context.setTools([frame, page])
        #expect(try await names(client) == ["getCart_2", "getCart"])
        _ = try await client.callTool(name: "getCart")
        try await assertInvocation(context, of: page)
        _ = try await client.callTool(name: "getCart_2")
        try await assertInvocation(context, of: frame)
        try await client.close()
    }

    @Test func collisionsStayBoundToFramesOriginsAndOriginalNames() async throws {
        var otherFrame = webCart
        otherFrame.window = "other-frame"
        var secondary = webCart
        secondary.origin = otherOrigin
        var suffixed = webCart
        suffixed.name = "getCart_2"
        let (client, _, context) = try await connect(tools: [webCart, otherFrame, secondary, suffixed])
        #expect(try await names(client) == ["getCart", "getCart_2", "getCart_3", "getCart_2_2"])
        await context.setTools([suffixed, secondary, otherFrame])
        #expect(try await names(client) == ["getCart_2_2", "getCart_3", "getCart_2"])
        _ = try await client.callTool(name: "getCart_2")
        try await assertInvocation(context, of: otherFrame)
        await assertUnknown(client, "getCart")
        try await client.close()
    }

    @Test func distinctBrowserSpellingsDoNotReplaceExistingRegistrations() async throws {
        let composed = renamed(webCart, "caf\u{E9}")
        let decomposed = renamed(webCart, "cafe\u{301}")
        let (client, _, context) = try await connect(tools: [composed, decomposed])
        let aliases = try await names(client)
        #expect(Set(aliases).count == 2)
        let first = try #require(aliases.first)
        let last = try #require(aliases.last)
        _ = try await client.callTool(name: first)
        #expect(await context.calls.last.map { Array($0.tool.name.utf8) } == Array(composed.name.utf8))
        _ = try await client.callTool(name: last)
        #expect(await context.calls.last.map { Array($0.tool.name.utf8) } == Array(decomposed.name.utf8))
        try await client.close()
    }

    @Test func namespacesOriginsIndependentlyOfDiscoveryOrder() async throws {
        let secondary = secondaryCart()
        let fromOrigins = [secondary.origin]
        let (client, _, context) = try await connect(tools: [secondary], fromOrigins: fromOrigins)
        let secondaryName = try #require(try await names(client).first)
        #expect(secondaryName.range(of: #"^webmcp_[A-Za-z0-9_-]{43}_getCart$"#, options: .regularExpression) != nil)
        #expect(secondaryName.utf16.count <= 64)
        #expect(try await client.tools()["getCart"] == nil)
        await assertUnknown(client, "getCart", arguments: ["secret": "input"])
        #expect(await context.calls.isEmpty)

        await context.setTools([secondary, webCart])
        let discovered = try await names(client)
        #expect(discovered.count == 2)
        #expect(discovered.first == secondaryName)
        let localName = try #require(discovered.last)
        #expect(localName != secondaryName)
        _ = try await client.callTool(name: localName)
        try await assertInvocation(context, of: webCart)
        try await client.close()

        let (reordered, _, _) = try await connect(tools: [webCart, secondary], fromOrigins: fromOrigins)
        #expect(try await names(reordered) == Array(discovered.reversed()))
        try await reordered.close()
    }

    @Test func craftedAndLongNamesCannotClaimAnotherOriginNamespace() async throws {
        let (client, _, context) = try await connect(fromOrigins: [otherOrigin])
        let trustedName = try #require(try await names(client).first)
        let repeated = String(repeating: "x", count: 128)
        let sibling = String(repeating: "x", count: 127) + "y"
        await context.setTools([secondaryCart(name: trustedName), renamed(webCart, repeated), renamed(webCart, sibling), secondaryCart(name: repeated)])
        let aliases = try await names(client)
        #expect(Set(aliases).count == 4)
        #expect(!aliases.contains(trustedName))
        for alias in aliases {
            #expect(alias.range(of: #"^webmcp_[A-Za-z0-9_-]{43}_"#, options: .regularExpression) != nil)
            #expect(alias.utf16.count <= 64)
        }
        #expect(aliases[1].prefix(51) == aliases[2].prefix(51))
        #expect(aliases[1].prefix(51) != aliases[3].prefix(51))
        try await client.close()
    }

    @Test func releasesUnavailableDescriptorsAndReservesAliasesForOriginalOwners() async throws {
        let (client, _, context) = try await connect()
        #expect(try await names(client) == ["getCart"])
        await context.setTools([])
        #expect(try await names(client).isEmpty)
        await assertUnknown(client, "getCart")
        #expect(await context.calls.isEmpty)

        var replacement = webCart
        replacement.window = "new-window"
        await context.setTools([replacement])
        #expect(try await names(client) == ["getCart_2"])
        await context.setTools([webCart])
        #expect(try await names(client) == ["getCart"])
        try await client.close()
    }

    @Test func exhaustedOriginCannotReuseAReservedName() async throws {
        let (client, _, context) = try await connect()
        #expect(try await names(client) == ["getCart"])
        for index in 1..<1_024 {
            await context.setTools([renamed(webCart, "tool_\(index)")])
            _ = try await names(client)
        }
        let last = renamed(webCart, "tool_1023")
        var replacement = webCart
        replacement.window = "new-window"
        await context.setTools([replacement, last])
        #expect(try await names(client) == [last.name])
        _ = try await client.callTool(name: last.name)
        try await assertInvocation(context, of: last)
        await assertUnknown(client, "getCart")
        await context.setTools([])
        #expect(try await names(client).isEmpty)
        await assertUnknown(client, "tool_1023")
        await context.setTools([webCart])
        #expect(try await names(client) == ["getCart"])
        try await client.close()
    }

    @Test func oversizedSnapshotKeepsToolsFromOtherOrigins() async throws {
        let oversized = (0..<1_025).map { secondaryCart(name: "tool_\($0)") } + [webCart]
        let (client, _, context) = try await connect(tools: oversized, fromOrigins: [otherOrigin])
        let aliases = try await names(client)
        #expect(aliases.count == 1_025)
        let trustedName = try #require(aliases.last)
        _ = try await client.callTool(name: trustedName)
        try await assertInvocation(context, of: webCart)
        await context.setTools([webCart])
        #expect(try await names(client) == [trustedName])
        try await client.close()
    }

    @Test func rotatingOriginQuotaDoesNotBlockNewLocalTools() async throws {
        let (client, _, context) = try await connect(fromOrigins: [otherOrigin])
        let trustedName = try #require(try await names(client).first)
        var secondaryName: String?
        for index in 0..<1_024 {
            await context.setTools([secondaryCart(name: "rotating_\(index)"), webCart])
            let aliases = try await names(client)
            #expect(aliases.count == 2)
            secondaryName = aliases.first
        }
        let newTrusted = renamed(webCart, "newTrustedTool")
        await context.setTools([secondaryCart(name: "overflow"), webCart, newTrusted])
        let listed = try await client.listTools().tools
        #expect(listed.map { $0.metadata?["ai-sdk.dev/webmcp"]?["name"] } == ["getCart", "newTrustedTool"])
        #expect(listed.map { $0.metadata?["ai-sdk.dev/webmcp"]?["origin"] } == [.string(webCart.origin), .string(webCart.origin)])
        #expect(listed.first?.name == trustedName)
        _ = try await client.callTool(name: trustedName)
        await assertUnknown(client, try #require(secondaryName))

        let newName = try #require(listed.last?.name)
        await context.setTools([newTrusted])
        #expect(try await names(client) == [newName])
        _ = try await client.callTool(name: newName)
        try await assertInvocation(context, of: newTrusted)
        await assertUnknown(client, trustedName)
        try await client.close()
    }

    @Test func refreshesDefinitionsAndExecutionDescriptorOnRediscovery() async throws {
        let (client, _, context) = try await connect()
        #expect(try await client.listTools().tools.first?.inputSchema == ["type": "object", "properties": [:]])
        var updated = webCart
        updated.description = "Updated cart"
        updated.inputSchema = ["type": "object", "properties": ["currency": ["type": "string"]]]
        await context.setTools([updated])
        let definition = try #require(try await client.listTools().tools.first)
        #expect(definition.name == "getCart")
        #expect(definition.description == updated.description)
        #expect(definition.inputSchema == updated.inputSchema)
        _ = try await client.callTool(name: "getCart")
        try await assertInvocation(context, of: updated)
        try await client.close()
    }

    @Test func callbackFailureIsAToolResultAndPermissionFailureIsARequestError() async throws {
        let context = FixtureWebMCPContext()
        await context.setErrors([
            .init(name: "OperationError", message: "Cart service unavailable"),
            .init(name: "NotAllowedError", message: "Tools are disabled")
        ])
        let client = try await MCPClient.connect(transport: WebMCPTransport(modelContext: context))
        let result = try await client.callTool(name: "getCart")
        #expect(result.isError)
        #expect(result.content == [["type": "text", "text": "Cart service unavailable"]])
        await #expect {
            _ = try await client.callTool(name: "getCart")
        } throws: { error in
            guard let error = error as? MCPClientError else { return false }
            #expect(error.message == "Tools are disabled")
            #expect(error.code == -32603)
            #expect(error.data == ["name": "NotAllowedError"])
            return true
        }
        try await client.close()
    }

    @Test(arguments: ["not JSON: private result", #"{"items":2,"private":"private result","__proto__":{}}"#])
    func invalidToolResultsDoNotExposeSerializedData(_ text: String) async throws {
        let (client, transport, _) = try await connect(execute: { _, _, _ in text })
        await #expect {
            _ = try await client.callTool(name: "getCart")
        } throws: { error in
            guard let error = error as? MCPClientError else { return false }
            #expect(error.code == -32603)
            #expect(error.message == "Invalid JSON returned by WebMCP tool")
            return true
        }
        #expect(try await transport.request([
            "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "getCart"]
        ]) == [
            "jsonrpc": "2.0", "id": 1, "error": ["code": -32603, "message": "Invalid JSON returned by WebMCP tool"]
        ])
        try await client.close()
    }

    @Test(arguments: [false, true])
    func abortAndCloseCancelTheBridgeInvocation(close: Bool) async throws {
        let started = AIAbortController()
        let (client, _, context) = try await connect(execute: { _, _, signal in
            started.abort()
            _ = await signal.waitUntilAborted()
            try signal.throwIfAborted()
            return "{}"
        })
        let controller = AIAbortController()
        defer { controller.abort() }
        let invocation = Task {
            try await client.callTool(name: "getCart", options: .init(abortSignal: controller.signal))
        }
        for _ in 0..<500 where !started.signal.isAborted {
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(started.signal.isAborted)
        if close {
            try await client.close()
        } else {
            controller.abort()
        }
        await #expect(throws: (any Error).self) { try await invocation.value }
        #expect(await context.calls.last?.signal.isAborted == true)
        try await client.close()
    }

    @Test func unsupportedMethodsAndInvalidArgumentsReturnJSONRPCErrors() async throws {
        let (client, transport, context) = try await connect()
        #expect(try await transport.request(["jsonrpc": "2.0", "id": 1, "method": "unknown"]) == [
            "jsonrpc": "2.0", "id": 1, "error": ["code": -32601, "message": "Unsupported WebMCP method: unknown"]
        ])
        #expect(try await transport.request([
            "jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "getCart", "arguments": []]
        ]) == [
            "jsonrpc": "2.0", "id": 2, "error": ["code": -32602, "message": "Invalid WebMCP tool call"]
        ])
        #expect(await context.calls.isEmpty)
        try await client.close()
    }
}

private actor FixtureWebMCPContext: WebMCPModelContext {
    struct Invocation: Sendable {
        let tool: WebMCPTool
        let input: [String: JSONValue]
        let signal: AIAbortSignal
    }
    typealias Execute = @Sendable (WebMCPTool, [String: JSONValue], AIAbortSignal) async throws -> String

    private var tools: [WebMCPTool]
    private var errors: [WebMCPModelContextError] = []
    private let execute: Execute
    private(set) var lookups: [[String]?] = []
    private(set) var calls: [Invocation] = []

    init(tools: [WebMCPTool] = [webCart], execute: @escaping Execute = { _, _, _ in #"{"items":2}"# }) {
        self.tools = tools
        self.execute = execute
    }

    func setTools(_ tools: [WebMCPTool]) { self.tools = tools }
    func setErrors(_ errors: [WebMCPModelContextError]) { self.errors = errors }

    func getTools(fromOrigins: [String]?) -> [WebMCPTool] {
        lookups.append(fromOrigins)
        return tools
    }

    func executeTool(_ tool: WebMCPTool, input: [String: JSONValue], abortSignal: AIAbortSignal) async throws -> String {
        calls.append(.init(tool: tool, input: input, signal: abortSignal))
        if !errors.isEmpty { throw errors.removeFirst() }
        return try await execute(tool, input, abortSignal)
    }
}

private func connect(
    tools: [WebMCPTool] = [webCart],
    fromOrigins: [String]? = nil,
    execute: @escaping FixtureWebMCPContext.Execute = { _, _, _ in #"{"items":2}"# }
) async throws -> (MCPClient, WebMCPTransport, FixtureWebMCPContext) {
    let context = FixtureWebMCPContext(tools: tools, execute: execute)
    let transport = WebMCPTransport(modelContext: context, fromOrigins: fromOrigins)
    return (try await MCPClient.connect(transport: transport), transport, context)
}

private func names(_ client: MCPClient) async throws -> [String] {
    try await client.listTools().tools.map(\.name)
}

private func renamed(_ tool: WebMCPTool, _ name: String) -> WebMCPTool {
    var tool = tool
    tool.name = name
    return tool
}

private func secondaryCart(name: String = "getCart") -> WebMCPTool {
    var tool = renamed(webCart, name)
    tool.origin = otherOrigin
    tool.window = "other-window"
    return tool
}

private func assertInvocation(_ context: FixtureWebMCPContext, of tool: WebMCPTool) async throws {
    let invocation = try #require(await context.calls.last)
    #expect(invocation.tool == tool)
    #expect(invocation.input.isEmpty)
    #expect(!invocation.signal.isAborted)
}

private func assertUnknown(_ client: MCPClient, _ name: String, arguments: JSONValue = [:]) async {
    await #expect {
        _ = try await client.callTool(name: name, arguments: arguments)
    } throws: { error in
        (error as? MCPClientError)?.code == -32602
    }
}
