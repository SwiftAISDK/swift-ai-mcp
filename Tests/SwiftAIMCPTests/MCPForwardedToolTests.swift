import SwiftAI
import SwiftAIMCP
import SwiftAIProvider
import Testing

@Suite struct MCPForwardedToolTests {
    @Test func convertsFailedMCPEnvelopesForTheModel() throws {
        let charge = try #require(createMCPTools([.init(name: "charge", inputSchema: ["type": "object"])])["charge"])
        let mixed: JSONValue = [["type": "text", "text": "Render failed"], ["type": "image", "data": "aGVsbG8=", "mimeType": "image/png"]]
        let cases: [(JSONValue, JSONValue)] = [
            (["content": [["type": "text", "text": "Payment failed: card declined"]], "isError": true], ["type": "error-text", "value": "Payment failed: card declined"]),
            (["content": [["type": "text", "text": "Payment failed"], ["type": "text", "text": "Card declined"]], "isError": true], ["type": "error-text", "value": "Payment failed\nCard declined"]),
            (["content": mixed, "_meta": ["requestId": "r-1"], "isError": true], ["type": "error-json", "value": mixed]),
            (["content": [], "structuredContent": ["error": "city not found"], "isError": true], ["type": "error-json", "value": ["error": "city not found"]]),
            (["content": [], "isError": true], ["type": "error-json", "value": .null]),
            (["structuredContent": ["code": "CARD_DECLINED"], "isError": true], ["type": "error-json", "value": ["code": "CARD_DECLINED"]]),
            (["toolResult": ["message": "legacy failure"], "isError": true], ["type": "error-json", "value": ["message": "legacy failure"]]),
            (["isError": true, "code": 42], ["type": "json", "value": ["isError": true, "code": 42]]),
        ]
        for (output, expected) in cases { #expect(charge.toModelOutput(output) == expected) }
    }

    @Test func createsDetachedToolsAndClosesSchemaWithoutChangingDefinitions() throws {
        let raw: JSONValue = [[
            "name": "getCart",
            "description": "Read the cart",
            "inputSchema": ["type": "object"],
            "execute": "ignored"
        ]]
        let tools = try createMCPTools(fromJSON: raw)
        #expect(Set(tools.keys) == ["getCart"])
        let cart = try #require(tools["getCart"])
        #expect(cart.definition.description == "Read the cart")
        #expect(cart.inputSchema == ["type": "object", "properties": [:], "additionalProperties": false])
        #expect(cart.schema["description"] == "Read the cart")
        #expect(raw.arrayValue?.first?["inputSchema"] == ["type": "object"])
        #expect(try createMCPTools([]).isEmpty)
    }

    @Test func preservesSchemasTitlesAnnotationsAndMCPMetadata() throws {
        let inputSchema: JSONValue = [
            "type": "object",
            "properties": ["currency": ["type": "string", "enum": ["USD", "EUR"]]],
            "required": ["currency"]
        ]
        let annotations: JSONValue = ["title": "Fallback title", "readOnlyHint": true]
        let meta: JSONValue = [
            "ai-sdk.dev/webmcp": ["name": "getCart", "origin": "https://shop.example"],
            "ui": ["resourceUri": "ui://cart/view.html"]
        ]
        let cart = try #require(createMCPTools([
            .init(name: "getCart", title: "Cart", inputSchema: inputSchema, annotations: annotations, metadata: meta)
        ])["getCart"])
        var closedSchema = try #require(inputSchema.objectValue)
        closedSchema["additionalProperties"] = false
        #expect(cart.inputSchema == .object(closedSchema))
        #expect(cart.title == "Cart")
        #expect(cart.metadata == [
            "toolName": "getCart",
            "title": "Cart",
            "annotations": annotations,
            "app": ["resourceUri": "ui://cart/view.html", "mimeType": "text/html;profile=mcp-app"]
        ])
        #expect(cart.definition.metadata == meta)
        let fallback = try createMCPTools([.init(name: "getCart", inputSchema: inputSchema, annotations: annotations)])
        #expect(fallback["getCart"]?.title == "Fallback title")
    }

    @Test func forwardedResultsUseTheConnectedModelOutputConversion() async throws {
        let cart = try #require(createMCPTools([.init(name: "getCart", inputSchema: ["type": "object"])])["getCart"])
        let result: JSONValue = ["content": [
            ["type": "text", "text": "Cart total: $75"],
            ["type": "image", "data": "aGVsbG8=", "mimeType": "image/png"]
        ]]
        let expected: JSONValue = ["type": "content", "value": [
            ["type": "text", "text": "Cart total: $75"],
            ["type": "file", "mediaType": "image/png", "data": ["type": "data", "data": "aGVsbG8="]]
        ]]
        #expect(cart.toModelOutput(result) == expected)

        let forwarding = cart.forwarding { input, context in
            #expect(input == [:])
            #expect(context.toolCallID == "call-1")
            return result
        }
        #expect(forwarding.dynamic)
        let output = try await forwarding.executeWithContext([:], .init(toolCallID: "call-1"))
        #expect(output == result)
        #expect(try await forwarding.toModelOutput?(.init(toolCallID: "call-1", input: [:], output: output)) == expected)
    }

    @Test(arguments: [
        JSONValue.null,
        [:],
        [.null],
        [["name": "getCart"]],
        [["name": 42, "inputSchema": [:]]],
        [["name": "getCart", "inputSchema": "invalid"]],
        [["name": "getCart", "inputSchema": [:], "annotations": ["readOnlyHint": "yes"]]]
    ])
    func rejectsMalformedDefinitions(_ definitions: JSONValue) {
        #expect {
            _ = try createMCPTools(fromJSON: definitions)
        } throws: { error in
            (error as? MCPClientError)?.message == "Invalid MCP tool definitions"
        }
    }

    @Test func rejectsDuplicateNames() {
        let definition = MCPToolDefinition(name: "getCart", inputSchema: [:])
        #expect {
            _ = try createMCPTools([definition, definition])
        } throws: { error in
            (error as? MCPClientError)?.message == "Duplicate MCP tool name \"getCart\""
        }
    }

    @Test(arguments: [
        JSONValue.object(["ui": ["resourceUri": "https://example.com/cart"]]),
        ["ui": ["resourceUri": 42]],
        ["ui/resourceUri": "https://example.com/cart"],
        ["ui/resourceUri": 42]
    ])
    func wrapsInvalidMCPAppResourceURIs(_ meta: JSONValue) {
        #expect {
            _ = try createMCPTools([.init(name: "getCart", inputSchema: [:], metadata: meta)])
        } throws: { error in
            guard let error = error as? MCPClientError else { return false }
            #expect(error.message == "Invalid MCP tool definition \"getCart\"")
            #expect((error.cause as? MCPClientError)?.message.hasPrefix("Invalid MCP App resource URI:") == true)
            return true
        }
    }

    @Test func prototypeNamesAreOrdinaryToolKeys() throws {
        let names = ["__proto__", "constructor", "toString"]
        let tools = try createMCPTools(names.map { .init(name: $0, inputSchema: ["type": "object"]) })
        #expect(Set(tools.keys) == Set(names))
        for name in names {
            let tool = try #require(tools[name])
            #expect(tool.definition.name == name)
            #expect(tool.forwarding { _, _ in .null }.dynamic)
        }
    }
}
