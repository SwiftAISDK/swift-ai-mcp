// Translated from @ai-sdk/mcp 2.0.115 HTTP and stdio transport tests.
import Foundation
import SwiftAIMCP
import SwiftAIProvider
import SwiftAITransport
import Testing

private let listenRequest: JSONValue = [
    "jsonrpc": "2.0", "id": 1, "method": "subscriptions/listen",
    "params": ["notifications": ["toolsListChanged": true]]
]
private let slowRequest: JSONValue = [
    "jsonrpc": "2.0", "id": 1, "method": "tools/call",
    "params": ["name": "slow-tool", "arguments": [:]]
]

private actor ReleaseMessages {
    var messages: [JSONValue] = []
    func append(_ message: JSONValue) { messages.append(message) }
}

private func releaseStream(
    chunks: [String], cancelled: AIAbortController
) -> AIHTTPStreamResponse {
    let (body, writer) = AsyncThrowingStream<Data, Error>.makeStream()
    for chunk in chunks { writer.yield(Data(chunk.utf8)) }
    return AIHTTPStreamResponse(
        statusCode: 200, headers: ["content-type": "text/event-stream"], body: body,
        cancelBody: { cancelled.abort(); writer.finish() }
    )
}

@Test(arguments: [true, false])
func mcpReleaseHTTPCommentsAndTerminalResponseStopOpenStream(_ keepAlive: Bool) async throws {
    let acknowledged: JSONValue = [
        "jsonrpc": "2.0", "method": "notifications/subscriptions/acknowledged",
        "params": ["notifications": ["toolsListChanged": true], "_meta": ["io.modelcontextprotocol/subscriptionId": 1]]
    ]
    let changed: JSONValue = [
        "jsonrpc": "2.0", "method": "notifications/tools/list_changed",
        "params": ["_meta": ["io.modelcontextprotocol/subscriptionId": 1]]
    ]
    let terminal: JSONValue = ["jsonrpc": "2.0", "id": 1, "result": ["resultType": "complete"]]
    func event(_ json: JSONValue) throws -> String {
        "event: message\ndata: " + String(decoding: try JSONEncoder().encode(json), as: UTF8.self) + "\n\n"
    }
    var chunks = try keepAlive ? [event(acknowledged), ": keep-alive\n\n:\n\n", event(changed)] : []
    chunks.append(try event(terminal))
    chunks.append(try event(changed))
    let cancelled = AIAbortController()
    let http = StreamingRecordingTransport(responses: [releaseStream(chunks: chunks, cancelled: cancelled)])
    let transport = try MCPHTTPTransport(url: "http://localhost:4000/mcp", transport: http, initialProtocolVersion: MCPClient.latestProtocolVersion)
    let recorder = ReleaseMessages()
    await transport.setInboundHandler { await recorder.append($0) }
    let response = try await transport.request(listenRequest)
    let received = await recorder.messages + [response]
    #expect(received == (keepAlive ? [acknowledged, changed, terminal] : [terminal]))
    #expect(cancelled.signal.isAborted)
}

@Test func mcpReleaseHTTPAbortCancelsOpenSSEReader() async throws {
    let cancelled = AIAbortController()
    let http = StreamingRecordingTransport(responses: [releaseStream(chunks: [": idle\n\n"], cancelled: cancelled)])
    let transport = try MCPHTTPTransport(url: "http://localhost:4000/mcp", transport: http)
    let recorder = ReleaseMessages()
    await transport.setInboundHandler { await recorder.append($0) }
    let abort = AIAbortController()
    let request = Task { try await transport.request(slowRequest, options: .init(abortSignal: abort.signal)) }
    for _ in 0..<1000 {
        if !(await http.requests()).isEmpty { break }
        try await Task.sleep(nanoseconds: 500_000)
    }
    abort.abort(reason: "cancel sse")
    await #expect(throws: AIAbortError(reason: "cancel sse")) { try await request.value }
    #expect(cancelled.signal.isAborted)
    #expect(await recorder.messages.isEmpty)
}

private actor DelayedReleaseJSON: AITransport {
    var reply: CheckedContinuation<AIHTTPResponse, Never>?
    func send(_ request: AIHTTPRequest) async throws -> AIHTTPResponse {
        await withCheckedContinuation { reply = $0 }
    }
    func finish() {
        reply?.resume(returning: jsonResponse(#"{"jsonrpc":"2.0","id":1,"result":{"resultType":"complete","content":[]}}"#))
        reply = nil
    }
}

@Test func mcpReleaseHTTPAbortDropsLateJSONOnlyAdvertisedOnModernHTTP() async throws {
    let http = DelayedReleaseJSON()
    let transport = try MCPHTTPTransport(url: "http://localhost:4000/mcp", transport: http, initialProtocolVersion: MCPClient.latestProtocolVersion)
    let recorder = ReleaseMessages()
    await transport.setInboundHandler { await recorder.append($0) }
    #expect(transport.dropsAbortedResponses)
    let abort = AIAbortController()
    let request = Task { try await transport.request(slowRequest, options: .init(abortSignal: abort.signal)) }
    for _ in 0..<1000 {
        if await http.reply != nil { break }
        try await Task.sleep(nanoseconds: 500_000)
    }
    try #require(await http.reply != nil)
    abort.abort(reason: "cancel json")
    await http.finish()
    await #expect(throws: AIAbortError(reason: "cancel json")) { try await request.value }
    #expect(await recorder.messages.isEmpty)
    let legacy = try MCPHTTPTransport(url: "http://localhost:4000/mcp", transport: http, initialProtocolVersion: MCPClient.latestLegacyProtocolVersion)
    #expect(!legacy.dropsAbortedResponses)
    #expect(try MCPSSETransport(url: "http://localhost:4000/mcp", transport: http).sendsCancellationNotification)
}

#if os(macOS) || os(Linux)
@Test func mcpReleaseStdioPreabortedRequestDoesNotWrite() async throws {
    let transport = MCPStdioTransport(command: "/bin/sh", args: ["-c", "exit 1"])
    #expect(transport.sendsCancellationNotification)
    let abort = AIAbortController()
    abort.abort(reason: "already aborted")
    await #expect(throws: AIAbortError(reason: "already aborted")) {
        try await transport.request(["jsonrpc": "2.0", "id": "1", "method": "test", "params": [:]],
                                    options: .init(abortSignal: abort.signal))
    }
}
#endif
