// @ai-sdk/mcp 2.0.115, tool/mcp-client.test.ts and index.test-d.ts.
@testable import SwiftAIMCP
import Foundation
import SwiftAIProvider
import Testing

private final class NotificationLog<Value: Sendable>: @unchecked Sendable {
    private var values: [Value] = []
    private let lock = NSLock()
    func append(_ value: Value) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }
    func waitForCount(_ count: Int) async throws {
        for _ in 0..<2000 {
            if snapshot().count >= count { return }
            try await Task.sleep(nanoseconds: 500_000)
        }
        throw MCPClientError(message: "Missing callback. Expected \(count), got \(snapshot().count).")
    }
    func snapshot() -> [Value] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}

private actor NotificationTransport: MCPTransport {
    let supportsProtocolVersionDiscovery: Bool
    let sendsCancellationNotification: Bool
    let dropsAbortedResponses: Bool
    var cursors: [String?] = []
    var sent: [JSONValue] = []
    var signals: [Int: AIAbortSignal] = [:]
    var replies: [Int: CheckedContinuation<JSONValue, Error>] = [:]
    var inbound: MCPInboundHandler?
    let cursor: @Sendable (Int) -> String?

    init(
        modern: Bool = true, cancel: Bool = false, drops: Bool = false,
        cursor: @escaping @Sendable (Int) -> String? = { _ in nil }
    ) {
        supportsProtocolVersionDiscovery = modern
        sendsCancellationNotification = cancel
        dropsAbortedResponses = drops
        self.cursor = cursor
    }
    func setInboundHandler(_ handler: MCPInboundHandler?) async { inbound = handler }
    func start() async throws {}
    func close() async throws {
        for reply in replies.values { reply.resume(throwing: MCPClientError(message: "Connection closed")) }
        replies.removeAll()
    }
    func notify(_ message: JSONValue) async throws { sent.append(message) }
    func request(_ message: JSONValue) async throws -> JSONValue { try await request(message, options: nil) }
    func request(_ message: JSONValue, options: MCPRequestOptions?) async throws -> JSONValue {
        let id = try #require(message["id"]?.intValue)
        let result: JSONValue
        switch message["method"] {
        case "server/discover":
            result = ["resultType": "complete", "supportedVersions": ["2026-07-28"], "capabilities": ["tools": [:]]]
        case "initialize":
            result = ["protocolVersion": "2025-11-25", "serverInfo": ["name": "scripted-cursor-server", "version": "1.0.0"],
                      "capabilities": ["tools": [:]]]
        case "tools/list":
            cursors.append(message["params"]?["cursor"]?.stringValue)
            let page = cursors.count
            result = .object([
                "tools": [["name": .string("page-\(page)-tool"), "inputSchema": ["type": "object"]]],
                "nextCursor": cursor(page).map(JSONValue.string)
            ])
        default:
            signals[id] = options?.abortSignal
            sent.append(message)
            let registration = options?.abortSignal?.addAbortHandler { [weak self] _ in
                Task { await self?.fail(id) }
            }
            defer { registration?.cancel() }
            return try await withCheckedThrowingContinuation { replies[id] = $0 }
        }
        return ["jsonrpc": "2.0", "id": .number(Double(id)), "result": result]
    }

    func emit(_ message: JSONValue) async { await inbound?(message) }
    func pending(_ index: Int = 0) async throws -> JSONValue {
        for _ in 0..<2000 {
            let requests = sent.filter { $0["id"] != nil }
            if index < requests.count { return requests[index] }
            try await Task.sleep(nanoseconds: 500_000)
        }
        throw MCPClientError(message: "Request was never sent")
    }
    func cancellation() async throws -> JSONValue {
        for _ in 0..<2000 {
            if let value = sent.last(where: { $0["method"] == "notifications/cancelled" }) { return value }
            try await Task.sleep(nanoseconds: 500_000)
        }
        throw MCPClientError(message: "Cancellation was never sent")
    }
    func finish(_ id: Int, result: JSONValue = ["resultType": "complete"]) {
        replies.removeValue(forKey: id)?.resume(returning: ["jsonrpc": "2.0", "id": .number(Double(id)), "result": result])
    }
    func fail(_ id: Int) {
        replies.removeValue(forKey: id)?.resume(throwing: MCPClientError(message: "Connection closed"))
    }
    func acknowledge(_ request: JSONValue) async {
        await emit([
            "jsonrpc": "2.0", "method": "notifications/subscriptions/acknowledged",
            "params": ["notifications": request["params"]?["notifications"] ?? [:],
                       "_meta": ["io.modelcontextprotocol/subscriptionId": request["id"] ?? .null]]
        ])
    }
}

private final class ManualRequestTiming: @unchecked Sendable {
    private struct Sleeper {
        let deadline: UInt64
        let continuation: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private var instant: UInt64 = 0
    private var sleepers: [UUID: Sleeper] = [:]

    var timing: MCPRequestTiming {
        MCPRequestTiming(now: { self.now }, sleep: { try await self.sleep($0) })
    }

    var now: UInt64 { lock.withLock { instant } }

    private func sleep(_ duration: UInt64) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.withLock {
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        sleepers[id] = Sleeper(deadline: instant + duration, continuation: continuation)
                    }
                }
            }
        } onCancel: {
            let sleeper = self.lock.withLock { self.sleepers.removeValue(forKey: id) }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    func waitForSleep(until deadline: UInt64) async throws {
        for _ in 0..<2_000 {
            if lock.withLock({ sleepers.values.contains { $0.deadline == deadline } }) { return }
            // This wait only synchronizes task startup. It cannot advance MCP time.
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        throw MCPClientError(message: "Timer was not scheduled for \(deadline)ns")
    }

    func advance(to deadline: UInt64) {
        let ready = lock.withLock {
            precondition(deadline >= instant)
            instant = deadline
            let ids = sleepers.filter { $0.value.deadline <= instant }.keys
            return ids.compactMap { sleepers.removeValue(forKey: $0) }
        }
        for sleeper in ready { sleeper.continuation.resume() }
    }
}

private func expectMCPFailure<T>(_ message: String, _ operation: () async throws -> T) async throws {
    do {
        _ = try await operation()
        Issue.record("Expected \(message)")
    } catch let error as MCPClientError {
        #expect(error.message.contains(message))
    }
}

@Suite(.timeLimit(.minutes(1)))
struct MCPNotificationTests {
    @Test(arguments: [1, 2, 100])
    func automaticToolsBoundAndManualPagination(_ limit: Int) async throws {
        let transport = NotificationTransport(modern: false) { page in
            switch limit {
            case 1: "same-cursor"
            case 2: page % 2 == 1 ? "first-cursor" : "second-cursor"
            default: "cursor-\(page)"
            }
        }
        let client = try await MCPClient.connect(transport: transport)
        let error = limit == 100 ? "MCP tools pagination exceeded 100 pages" : "Repeated MCP tools pagination cursor"
        try await expectMCPFailure(error) { try await client.tools() }
        let cursors = await transport.cursors
        switch limit {
        case 1: #expect(cursors == [nil, "same-cursor"])
        case 2: #expect(cursors == [nil, "first-cursor", "second-cursor"])
        default:
            #expect(cursors.count == 100)
            #expect(Set(cursors).count == 100)
            let manual = try await client.listTools(cursor: "manual-cursor")
            #expect(manual.tools.map(\.name) == ["page-101-tool"])
        }
        try await client.close()
    }

    @Test func globalNotificationsUnsubscribeAndErrors() async throws {
        let transport = NotificationTransport()
        let first = NotificationLog<JSONValue>(), second = NotificationLog<JSONValue>(), errors = NotificationLog<String>()
        let client = try await MCPClient.connect(transport: transport, onUncaughtError: { errors.append(String(describing: $0)) })
        await transport.emit(["jsonrpc": "2.0", "method": "notifications/unknown", "params": ["detail": "ignored"]])
        let unsubscribe = await client.onNotification { first.append($0) }
        await client.onNotification { second.append($0) }
        let one: JSONValue = ["jsonrpc": "2.0", "method": "notifications/tools/list_changed"]
        let two: JSONValue = ["jsonrpc": "2.0", "method": "notifications/resources/updated", "params": ["uri": "file:///demo.txt"]]
        await transport.emit(one)
        await unsubscribe()
        await transport.emit(two)
        try await first.waitForCount(1)
        try await second.waitForCount(2)
        #expect(first.snapshot() == [one])
        #expect(second.snapshot() == [one, two])
        #expect(errors.snapshot().isEmpty)
        await client.onNotification { _ in throw MCPClientError(message: "sync") }
        await client.onNotification { _ in await Task.yield(); throw MCPClientError(message: "async") }
        await client.onNotification { first.append($0) }
        await transport.emit(two)
        try await errors.waitForCount(2)
        try await first.waitForCount(2)
        #expect(errors.snapshot().count == 2)
        #expect(first.snapshot() == [one, two])
        #expect(await transport.sent.isEmpty)
        try await client.close()
    }

    @Test(arguments: [true, false])
    func abortAndTimeoutOnOptedInTransport(_ timeout: Bool) async throws {
        let transport = NotificationTransport(cancel: true)
        let client = try await MCPClient.connect(transport: transport)
        let controller = AIAbortController()
        let call = Task {
            try await client.callTool(name: "hanging-tool", options: .init(
                abortSignal: controller.signal, timeoutMilliseconds: timeout ? 10 : nil
            ))
        }
        let request = try await transport.pending()
        if !timeout { controller.abort(reason: "user cancelled") }
        let expected = "Request timed out after 10ms"
        try await expectMCPFailure(timeout ? expected : "Request was aborted") { try await call.value }
        let notification = try await transport.cancellation()
        #expect(notification == [
            "jsonrpc": "2.0", "method": "notifications/cancelled",
            "params": ["requestId": request["id"] ?? .null, "reason": .string(timeout ? expected : "user cancelled")]
        ])
        try await client.close()
    }

    @Test(arguments: [true, false])
    func abortedReplyAndUnknownID(_ drops: Bool) async throws {
        let transport = NotificationTransport(drops: drops)
        let errors = NotificationLog<String>()
        let client = try await MCPClient.connect(transport: transport, onUncaughtError: { errors.append(String(describing: $0)) })
        let controller = AIAbortController()
        let call = Task { try await client.callTool(name: "hanging-tool", options: .init(abortSignal: controller.signal)) }
        let request = try await transport.pending()
        controller.abort(reason: "stop")
        try await expectMCPFailure("Request was aborted") { try await call.value }
        await transport.emit(["jsonrpc": "2.0", "id": request["id"] ?? .null, "result": ["content": [["type": "text", "text": "late"]]]])
        #expect(errors.snapshot().count == (drops ? 1 : 0))
        await transport.emit(["jsonrpc": "2.0", "id": 999999, "result": ["content": [["type": "text", "text": "unknown"]]]])
        #expect(errors.snapshot().count == (drops ? 2 : 1))
        #expect(errors.snapshot().last?.contains("Received a response for an unknown message ID") == true)
        #expect(await transport.sent.count == 1)
        try await client.close()
    }

    @Test func boundAndExpireCancelledIDs() {
        let ids = MCPCancelledRequests()
        for id in 0..<1025 { ids.record(id, now: 0) }
        #expect(!ids.consume(0, now: 0))
        #expect(ids.consume(1024, now: 0))
        #expect(!ids.consume(1024, now: 0))
        #expect(!ids.consume(1023, now: 60_001_000_000))
    }

    @Test(arguments: [true, false])
    func progressTokensAndLateEvents(_ modern: Bool) async throws {
        let transport = NotificationTransport(modern: modern)
        let client = try await MCPClient.connect(transport: transport)
        let progress = NotificationLog<MCPProgressNotificationParams>(), global = NotificationLog<JSONValue>()
        await client.onNotification { global.append($0) }
        let call = Task {
            try await client.callTool(name: "progress-tool", arguments: ["task": "demo"],
                                      options: .init(onProgress: { progress.append($0) }))
        }
        let request = try await transport.pending()
        let id = try #require(request["id"])
        let meta = try #require(request["params"]?["_meta"])
        #expect(meta["progressToken"] == id)
        #expect(meta["io.modelcontextprotocol/protocolVersion"] == (modern ? .string("2026-07-28") : nil))
        let match: JSONValue = ["progressToken": id, "progress": 1, "total": 2, "message": "halfway"]
        await transport.emit(["jsonrpc": "2.0", "method": "notifications/progress", "params": match])
        await transport.emit(["jsonrpc": "2.0", "method": "notifications/progress", "params": ["progressToken": "unknown-token", "progress": 1]])
        let content: JSONValue = [["type": "text", "text": "done"]]
        await transport.finish(try #require(id.intValue), result: .object(["content": content, "resultType": modern ? JSONValue.string("complete") : Optional<JSONValue>.none]))
        let result = try await call.value
        #expect(result.content == content.arrayValue)
        await transport.emit(["jsonrpc": "2.0", "method": "notifications/progress",
                              "params": ["progressToken": id, "progress": 2, "total": 2, "message": "too-late"]])
        try await progress.waitForCount(1)
        try await global.waitForCount(3)
        #expect(progress.snapshot().map(\.rawValue) == [match])
        #expect(global.snapshot().count == 3)
        try await client.close()
    }

    @Test func resetInactivityTimeoutAndEnforceTotal() async throws {
        let transport = NotificationTransport()
        let client = try await MCPClient.connect(transport: transport)
        let clock = ManualRequestTiming()
        let received = NotificationLog<Double>()

        try await MCPRequestTiming.$active.withValue(clock.timing) {
            for (index, maximum) in [350, 250].enumerated() {
                let start = clock.now
                func time(_ milliseconds: UInt64) -> UInt64 { start + milliseconds * 1_000_000 }
                let call = Task {
                    try await client.callTool(name: "progress-tool", options: .init(
                        timeoutMilliseconds: 100, maxTotalTimeoutMilliseconds: maximum,
                        onProgress: { if index == 0 { received.append($0.progress) } },
                        resetTimeoutOnProgress: true
                    ))
                }
                defer { call.cancel() }
                let request = try await transport.pending(index)
                let id = try #require(request["id"])
                try await clock.waitForSleep(until: time(UInt64(maximum)))

                func emitProgress(_ step: Int) async {
                    await transport.emit(["jsonrpc": "2.0", "method": "notifications/progress",
                                          "params": ["progressToken": id, "progress": .number(Double(step)), "total": 3]])
                }

                try await clock.waitForSleep(until: time(100))
                clock.advance(to: time(70))
                await emitProgress(1)
                clock.advance(to: time(100))
                try await clock.waitForSleep(until: time(170))

                clock.advance(to: time(140))
                await emitProgress(2)
                clock.advance(to: time(170))
                try await clock.waitForSleep(until: time(240))

                clock.advance(to: time(210))
                if maximum == 350 {
                    await transport.finish(try #require(id.intValue), result: ["resultType": "complete", "content": [["type": "text", "text": "finished"]]])
                    #expect(try await call.value.content.first?["text"] == "finished")
                    try await received.waitForCount(2)
                    #expect(received.snapshot() == [1, 2])
                } else {
                    await emitProgress(3)
                    clock.advance(to: time(240))
                    try await clock.waitForSleep(until: time(310))
                    clock.advance(to: time(250))
                    try await expectMCPFailure("Request timed out after 250ms") { try await call.value }
                }
            }
            for options in [MCPRequestOptions(timeoutMilliseconds: 0, resetTimeoutOnProgress: true),
                            MCPRequestOptions(timeoutMilliseconds: 100, maxTotalTimeoutMilliseconds: 0, resetTimeoutOnProgress: true)] {
                try await expectMCPFailure("Request timed out after 0ms") { try await client.callTool(name: "zero-timeout", options: options) }
            }
        }

        #expect(await transport.sent.count == 2)
        try await client.close()
    }
}

extension MCPNotificationTests {
    @Test func concurrentSubscriptionsWaitForAckAndRouteChanges() async throws {
        let transport = NotificationTransport()
        let global = NotificationLog<JSONValue>(), errors = NotificationLog<String>()
        let client = try await MCPClient.connect(
            transport: transport, clientName: "ai-sdk-mcp-client",
            onUncaughtError: { errors.append(String(describing: $0)) }
        )
        await client.onNotification { global.append($0) }
        let first = NotificationLog<MCPSubscriptionNotification>(), second = NotificationLog<MCPSubscriptionNotification>()
        let filter = MCPSubscriptionFilter(
            toolsListChanged: true, promptsListChanged: true, resourcesListChanged: true,
            resourceSubscriptions: ["file:///a.txt", "file:///b.txt"]
        )
        let other = MCPSubscriptionFilter(resourcesListChanged: true, resourceSubscriptions: ["file:///c.txt"])
        let open1 = Task { try await client.subscribe(notifications: filter) { first.append($0) } }
        let request1 = try await transport.pending()
        let open2 = Task { try await client.subscribe(notifications: other) { second.append($0) } }
        let request2 = try await transport.pending(1)
        #expect(request1["method"] == "subscriptions/listen")
        #expect(request2["method"] == "subscriptions/listen")
        #expect(request1["params"] == [
            "notifications": filter.rawValue,
            "_meta": ["io.modelcontextprotocol/protocolVersion": "2026-07-28",
                      "io.modelcontextprotocol/clientInfo": ["name": "ai-sdk-mcp-client", "version": "1.0.0"],
                      "io.modelcontextprotocol/clientCapabilities": [:]]
        ])
        let id1 = try #require(request1["id"]?.intValue), id2 = try #require(request2["id"]?.intValue)
        func event(_ method: String, _ id: Int, _ uri: String? = nil) -> JSONValue {
            ["jsonrpc": "2.0", "method": .string("notifications/" + method),
             "params": .object(["_meta": ["io.modelcontextprotocol/subscriptionId": .number(Double(id))],
                                "uri": uri.map(JSONValue.string)])]
        }
        let tools = event("tools/list_changed", id1)
        let prompts = event("prompts/list_changed", id1)
        let resources = event("resources/list_changed", id2)
        let a = event("resources/updated", id1, "file:///a.txt")
        let c = event("resources/updated", id2, "file:///c.txt")
        await transport.emit(tools)
        #expect(first.snapshot().isEmpty)
        #expect(errors.snapshot().count == 1)
        await transport.acknowledge(request2)
        await transport.acknowledge(request1)
        let sub1 = try await open1.value, sub2 = try await open2.value
        #expect(sub1.id == id1)
        #expect(sub1.notifications == filter)
        #expect(sub2.id == id2)
        #expect(sub2.notifications == other)
        for change in [tools, prompts, resources, a, c] { await transport.emit(change) }
        let expected1 = try [tools, prompts, a].map(MCPSubscriptionNotification.init(json:))
        let expected2 = try [resources, c].map(MCPSubscriptionNotification.init(json:))
        try await first.waitForCount(3)
        try await second.waitForCount(2)
        try await global.waitForCount(8)
        #expect(first.snapshot() == expected1)
        #expect(second.snapshot() == expected2)
        #expect(global.snapshot().count == 8)
        await transport.finish(id1, result: [
            "resultType": "complete", "_meta": ["io.modelcontextprotocol/subscriptionId": .number(Double(id1))]
        ])
        let completed = await sub1.closed
        #expect(completed.graceful && completed.error == nil && completed.reason == nil)
        #expect(await transport.signals[id1]?.isAborted == true)
        await sub2.close()
        let cancelled = await sub2.closed
        #expect(!cancelled.graceful && cancelled.reason == "Subscription closed by client")
        try await client.close()
    }

    @Test func legacyAndPrematureCompletionRejectListen() async throws {
        let legacy = try await MCPClient.connect(transport: NotificationTransport(modern: false))
        try await expectMCPFailure("subscriptions/listen requires MCP protocol version 2026-07-28") {
            try await legacy.subscribe(notifications: .init(toolsListChanged: true)) { _ in }
        }
        try await legacy.close()
        let transport = NotificationTransport()
        let client = try await MCPClient.connect(transport: transport)
        let open = Task { try await client.subscribe(notifications: .init(toolsListChanged: true)) { _ in } }
        let request = try await transport.pending()
        await transport.finish(try #require(request["id"]?.intValue))
        try await expectMCPFailure("Server closed subscription before sending acknowledgment") { try await open.value }
        try await client.close()
    }

    @Test(arguments: ["server", "stdio", "HTTP", "disconnect", "close", "abort"])
    func subscriptionEndings(_ mode: String) async throws {
        let transport = NotificationTransport(cancel: mode != "HTTP", drops: mode == "HTTP")
        let errors = NotificationLog<String>()
        let client = try await MCPClient.connect(transport: transport, onUncaughtError: { errors.append(String(describing: $0)) })
        let external = AIAbortController()
        let open = Task {
            try await client.subscribe(notifications: .init(promptsListChanged: true), options: .init(abortSignal: external.signal)) { _ in }
        }
        let request = try await transport.pending()
        let id = try #require(request["id"]?.intValue)
        let signal = try #require(await transport.signals[id])
        #expect(!signal.isAborted)
        await transport.acknowledge(request)
        let subscription = try await open.value
        switch mode {
        case "server":
            for value in [999999, id] {
                await transport.emit(["jsonrpc": "2.0", "method": "notifications/cancelled",
                                      "params": ["requestId": .number(Double(value)), "reason": .string(value == id ? "server shutdown" : "unknown")]])
            }
        case "disconnect": await transport.fail(id)
        case "close": try await client.close()
        case "abort": external.abort(reason: "stop")
        default:
            await subscription.close()
            await subscription.close()
        }
        let closed = await subscription.closed
        #expect(!closed.graceful)
        #expect(signal.isAborted)
        switch mode {
        case "server": #expect(closed.reason == "server shutdown")
        case "disconnect", "close": #expect(closed.error is MCPClientError)
        case "abort": #expect(closed.reason == "stop")
        default: #expect(closed.reason == "Subscription closed by client")
        }
        if mode == "stdio" || mode == "abort" {
            let notification = try await transport.cancellation()
            #expect(notification == ["jsonrpc": "2.0", "method": "notifications/cancelled",
                                     "params": ["requestId": .number(Double(id)), "reason": .string(closed.reason ?? "")]])
            #expect(await transport.sent.count == 2)
        } else {
            #expect(await transport.sent.count == 1)
        }
        #expect(errors.snapshot().isEmpty)
        try await client.close()
    }

    @Test func subscriptionTimeoutOnlyAppliesBeforeAcknowledgment() async throws {
        let transport = NotificationTransport(cancel: true)
        let client = try await MCPClient.connect(transport: transport)
        try await expectMCPFailure("Request timed out after 10ms") {
            try await client.subscribe(notifications: .init(), options: .init(timeoutMilliseconds: 10)) { _ in }
        }
        let cancellation = try await transport.cancellation()
        #expect(cancellation["params"]?["reason"] == "Request timed out after 10ms")
        let open = Task { try await client.subscribe(notifications: .init(), options: .init(timeoutMilliseconds: 100)) { _ in } }
        let request = try await transport.pending(1)
        await transport.acknowledge(request)
        let subscription = try await open.value
        try await Task.sleep(nanoseconds: 120_000_000)
        #expect(await transport.signals[subscription.id]?.isAborted == false)
        await transport.finish(subscription.id)
        #expect(await subscription.closed.graceful)
        try await client.close()
    }

    @Test func schemasRetainExtensionsAndRejectInvalidKnownFields() throws {
        let progress = try MCPProgressNotificationParams(json: ["progressToken": "abc", "progress": 1, "total": 2, "message": "halfway"])
        #expect(progress.progressToken == "abc" && progress.progress == 1 && progress.total == 2 && progress.message == "halfway")
        let filter: JSONValue = ["toolsListChanged": true, "resourceSubscriptions": ["file:///a.txt"], "extension": "opaque"]
        let ack = try MCPSubscriptionsAcknowledgedNotificationParams(json: ["notifications": filter, "_meta": ["io.modelcontextprotocol/subscriptionId": "4"]])
        #expect(ack.notifications.rawValue == filter)
        #expect(ack.subscriptionID == "4")
        #expect(throws: MCPClientError.self) { try MCPProgressNotificationParams(json: ["progressToken": 1.5, "progress": 1]) }
        #expect(throws: MCPClientError.self) { try MCPCancelledNotificationParams(json: ["requestId": false]) }
        #expect(throws: MCPClientError.self) { try MCPSubscriptionFilter(json: ["resourceSubscriptions": [false]]) }
        #expect(throws: MCPClientError.self) { try MCPSubscriptionNotification(json: ["method": "notifications/resources/updated"]) }
        #expect(throws: MCPClientError.self) { try MCPSubscriptionsListenResult(json: ["resultType": 1]) }
    }
}

extension MCPNotificationTests {
    @Test func typedNotificationEnvelopes() throws {
        let params: JSONValue = ["progressToken": 1, "progress": 50, "total": 100, "message": "halfway"]
        let progress = try MCPProgressNotificationParams(json: params)
        #expect(try MCPNotification(json: ["method": "notifications/progress", "params": params]) == .progress(progress))
        let options = MCPRequestOptions(
            timeoutMilliseconds: 1000, maxTotalTimeoutMilliseconds: 5000, onProgress: { (_: MCPProgressNotificationParams) in },
            resetTimeoutOnProgress: true
        )
        #expect(options.resetTimeoutOnProgress)
        let filter: JSONValue = [
            "toolsListChanged": true, "promptsListChanged": true, "resourcesListChanged": true,
            "resourceSubscriptions": ["file:///example.txt"]
        ]
        let ack = try MCPSubscriptionsAcknowledgedNotificationParams(json: ["notifications": filter])
        #expect(try MCPNotification(json: ["method": "notifications/subscriptions/acknowledged", "params": ack.rawValue]) == .acknowledged(ack))
        #expect(try MCPSubscriptionsListenResult(json: ["resultType": "complete"]).rawValue["resultType"] == "complete")
        for method in ["tools", "prompts", "resources"] {
            let raw: JSONValue = ["method": .string("notifications/\(method)/list_changed")]
            #expect(try MCPNotification(json: raw) == .change(MCPSubscriptionNotification(json: raw)))
        }
        let raw: JSONValue = ["method": "notifications/resources/updated", "params": ["uri": "file:///example.txt"]]
        let change = try MCPSubscriptionNotification(json: raw)
        #expect(try MCPNotification(json: raw) == .change(change))
        #expect(change.uri == "file:///example.txt")
    }

    @Test func suspendedHandlerDoesNotHoldUpAnotherObserver() async throws {
        let transport = NotificationTransport()
        let client = try await MCPClient.connect(transport: transport)
        let blocker = AIAbortController()
        let log = NotificationLog<JSONValue>()
        await client.onNotification { _ in _ = await blocker.signal.waitUntilAborted() }
        await client.onNotification { log.append($0) }
        let send = Task { await transport.emit(["jsonrpc": "2.0", "method": "notifications/unknown"]) }
        defer { blocker.abort() }
        try await log.waitForCount(1)
        await send.value
        try await client.close()
    }
}
