import Foundation
import SwiftAIMCP
import SwiftAIProvider
import SwiftAITransport
import Testing

@Suite struct MCPHTTPReleaseErrorTests {
    private let endpoint = URL(string: "http://localhost:4000/mcp")!

    @Test(arguments: [false, true])
    func rejectedPOSTPreservesHTTPAndJSONRPCDetails(streaming: Bool) async throws {
        let body = #"{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"Unauthorized: token expired","data":{"reason":"expired"}}}"#
        let response = AIHTTPResponse(statusCode: 401, headers: ["content-type": "application/json"], body: Data(body.utf8))
        let http: any AITransport = if streaming {
            RecordingTransport(response: response)
        } else {
            BufferedMCPHTTPErrorTransport(response: response)
        }
        let transport = MCPHTTPTransport(url: endpoint, transport: http)
        try await transport.start()
        await #expect {
            _ = try await transport.request(["jsonrpc": "2.0", "method": "tools/list", "id": 1, "params": [:]])
        } throws: { error in
            guard let error = error as? MCPClientError else { return false }
            #expect(error.message == "Unauthorized: token expired")
            #expect(error.code == -32000)
            #expect(error.data == ["reason": "expired"])
            #expect(error.statusCode == 401)
            #expect(error.url == endpoint.absoluteString)
            #expect(error.responseBody == body)
            let cause = error.cause as? MCPClientError
            #expect(cause?.code == -32000)
            #expect(cause?.message == "Unauthorized: token expired")
            #expect(cause?.data == ["reason": "expired"])
            return true
        }
        try await transport.close()
    }

    @Test func protocolDiscoveryPreservesHTTP400AndDoesNotFallBack() async throws {
        let data: JSONValue = ["requested": .string(MCPClient.latestProtocolVersion), "supported": ["2025-06-18"]]
        let body = try JSONEncoder().encode(JSONValue.object([
            "jsonrpc": "2.0",
            "id": 0,
            "error": ["code": -32022, "message": "Unsupported protocol version", "data": data]
        ]))
        let http = RecordingTransport(response: .init(statusCode: 400, headers: ["content-type": "application/json"], body: body))
        let transport = MCPHTTPTransport(url: endpoint, transport: http)
        await #expect {
            _ = try await MCPClient.connect(transport: transport)
        } throws: { error in
            guard let error = error as? MCPClientError else { return false }
            #expect(error.message.contains("protocolVersionDiscovery: false"))
            #expect(error.code == -32022)
            #expect(error.data == data)
            #expect(error.statusCode == 400)
            #expect(error.url == endpoint.absoluteString)
            #expect(error.responseBody == String(decoding: body, as: UTF8.self))
            let cause = error.cause as? MCPClientError
            #expect(cause?.message == "Unsupported protocol version")
            #expect(cause?.statusCode == 400)
            return true
        }
        let requests = await http.requests()
        #expect(requests.map(\.method) == ["POST"])
        let request = try #require(requests.first?.body)
        #expect(try JSONDecoder().decode(JSONValue.self, from: request)["method"] == "server/discover")
    }

    @Test func rejectedPOSTIsHandledByTheRequestCaller() async throws {
        let discovery = jsonResponse("""
        {"jsonrpc":"2.0","id":0,"result":{"resultType":"complete","supportedVersions":["2026-07-28"],"capabilities":{"tools":{}}}}
        """)
        let body = #"{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"Unauthorized: token expired","data":{"reason":"expired"}}}"#
        let http = RecordingTransport(responses: [
            discovery, .init(statusCode: 401, headers: ["content-type": "application/json"], body: Data(body.utf8))
        ])
        let client = try await MCPClient.connect(
            transport: MCPHTTPTransport(url: endpoint, transport: http),
            onUncaughtError: { _ in Issue.record("The request caller handles this JSON-RPC error.") }
        )
        await #expect {
            _ = try await client.listTools()
        } throws: { error in
            (error as? MCPClientError)?.statusCode == 401
        }
        try await client.close()
    }

    @Test func modernNamedEventRequestsHaveMCPNameHeader() async throws {
        let http = RecordingTransport(responses: (0..<5).map { id in
            jsonResponse(#"{"jsonrpc":"2.0","id":\#(id),"result":{}}"#)
        })
        let transport = MCPHTTPTransport(url: endpoint, transport: http, initialProtocolVersion: MCPClient.latestProtocolVersion)
        try await transport.start()
        let methods = ["events/list", "events/subscribe", "events/unsubscribe", "events/poll", "events/stream"]
        for (id, method) in methods.enumerated() {
            let params: JSONValue = method == "events/list" ? [:] : ["name": "incident.created"]
            _ = try await transport.request([
                "jsonrpc": "2.0", "id": .number(Double(id)), "method": .string(method), "params": params
            ])
        }
        let requests = await http.requests()
        #expect(requests.map { $0.headers["Mcp-Method"] } == methods.map(Optional.some))
        #expect(requests.map { $0.headers["Mcp-Name"] } == [nil] + Array(repeating: "incident.created", count: 4))
        #expect(requests.allSatisfy { $0.headers["user-agent"]?.contains("ai-sdk/2.0.110") == true })
        try await transport.close()
    }
}

private struct BufferedMCPHTTPErrorTransport: AITransport {
    let response: AIHTTPResponse
    func send(_ request: AIHTTPRequest) async throws -> AIHTTPResponse { response }
}
