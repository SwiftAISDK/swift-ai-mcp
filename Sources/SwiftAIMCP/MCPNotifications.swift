import Foundation
import SwiftAIProvider

/// Inbound notifications and unmatched replies on multiplexed transports.
/// Requests with an id still use the separate request handler.
public typealias MCPInboundHandler = @Sendable (JSONValue) async -> Void
public typealias MCPNotificationHandler = @Sendable (JSONValue) async throws -> Void
public typealias MCPProgressHandler = @Sendable (MCPProgressNotificationParams) async throws -> Void

private let subscriptionKey = "io.modelcontextprotocol/subscriptionId"

func mcpNotificationID(_ value: JSONValue?) -> Int? {
    if let number = value?.doubleValue { return Int(exactly: number) }
    return value?.stringValue.flatMap(Int.init)
}

private func validIdentifier(_ value: JSONValue?) -> Bool {
    value?.stringValue != nil || value?.doubleValue.flatMap(Int.init(exactly:)) != nil
}

private func validMeta(_ value: JSONValue?) -> Bool {
    guard let value else { return true }
    return value.objectValue != nil && (value[subscriptionKey] == nil || validIdentifier(value[subscriptionKey]))
}

public struct MCPProgressNotificationParams: Equatable, Sendable {
    public let progressToken: JSONValue
    public let progress: Double
    public let total: Double?
    public let message: String?
    public let rawValue: JSONValue

    public init(json: JSONValue) throws {
        guard let token = json["progressToken"], validIdentifier(token),
              let progress = json["progress"]?.doubleValue, progress.isFinite,
              json["total"] == nil || json["total"]?.doubleValue?.isFinite == true,
              json["message"] == nil || json["message"]?.stringValue != nil,
              validMeta(json["_meta"]) else {
            throw MCPClientError(message: "Invalid MCP progress notification")
        }
        self.progressToken = token
        self.progress = progress
        self.total = json["total"]?.doubleValue
        self.message = json["message"]?.stringValue
        self.rawValue = json
    }
}

public struct MCPCancelledNotificationParams: Equatable, Sendable {
    public let requestID: JSONValue
    public let reason: String?
    public let rawValue: JSONValue

    public init(json: JSONValue) throws {
        guard let id = json["requestId"], validIdentifier(id),
              json["reason"] == nil || json["reason"]?.stringValue != nil,
              validMeta(json["_meta"]) else {
            throw MCPClientError(message: "Invalid MCP cancellation notification")
        }
        self.requestID = id
        self.reason = json["reason"]?.stringValue
        self.rawValue = json
    }
}

public struct MCPSubscriptionFilter: Equatable, Sendable {
    public let rawValue: JSONValue
    public var toolsListChanged: Bool? { rawValue["toolsListChanged"]?.boolValue }
    public var promptsListChanged: Bool? { rawValue["promptsListChanged"]?.boolValue }
    public var resourcesListChanged: Bool? { rawValue["resourcesListChanged"]?.boolValue }
    public var resourceSubscriptions: [String]? { rawValue["resourceSubscriptions"]?.arrayValue?.compactMap(\.stringValue) }

    public init(
        toolsListChanged: Bool? = nil,
        promptsListChanged: Bool? = nil,
        resourcesListChanged: Bool? = nil,
        resourceSubscriptions: [String]? = nil
    ) {
        rawValue = .object([
            "toolsListChanged": toolsListChanged.map(JSONValue.bool),
            "promptsListChanged": promptsListChanged.map(JSONValue.bool),
            "resourcesListChanged": resourcesListChanged.map(JSONValue.bool),
            "resourceSubscriptions": resourceSubscriptions.map { .array($0.map(JSONValue.string)) }
        ])
    }

    public init(json: JSONValue) throws {
        guard json.objectValue != nil,
              ["toolsListChanged", "promptsListChanged", "resourcesListChanged"].allSatisfy({
                  json[$0] == nil || json[$0]?.boolValue != nil
              }),
              json["resourceSubscriptions"] == nil ||
                json["resourceSubscriptions"]?.arrayValue?.allSatisfy({ $0.stringValue != nil }) == true else {
            throw MCPClientError(message: "Invalid MCP subscription filter")
        }
        rawValue = json
    }
}

public struct MCPSubscriptionsListenResult: Equatable, Sendable {
    public let rawValue: JSONValue
    public init(json: JSONValue) throws {
        guard json.objectValue != nil, validMeta(json["_meta"]),
              json["resultType"] == nil || json["resultType"]?.stringValue != nil else {
            throw MCPClientError(message: "Failed to parse server response")
        }
        rawValue = json
    }
}

public struct MCPSubscriptionNotification: Equatable, Sendable {
    public enum Method: String, Sendable {
        case toolsListChanged = "notifications/tools/list_changed"
        case promptsListChanged = "notifications/prompts/list_changed"
        case resourcesListChanged = "notifications/resources/list_changed"
        case resourceUpdated = "notifications/resources/updated"
    }

    public let method: Method
    public let params: JSONValue?
    public var uri: String? { params?["uri"]?.stringValue }
    public var subscriptionID: JSONValue? { params?["_meta"]?[subscriptionKey] }

    public init(json: JSONValue) throws {
        guard let method = json["method"]?.stringValue.flatMap(Method.init(rawValue:)),
              json["params"] == nil || json["params"]?.objectValue != nil,
              validMeta(json["params"]?["_meta"]),
              method != .resourceUpdated || json["params"]?["uri"]?.stringValue != nil else {
            throw MCPClientError(message: "Invalid MCP subscription change")
        }
        self.method = method
        self.params = json["params"]
    }
}

public struct MCPSubscriptionsAcknowledgedNotificationParams: Equatable, Sendable {
    public let notifications: MCPSubscriptionFilter
    public let rawValue: JSONValue
    public var subscriptionID: JSONValue? { rawValue["_meta"]?[subscriptionKey] }

    public init(json: JSONValue) throws {
        guard let filter = json["notifications"], validMeta(json["_meta"]) else {
            throw MCPClientError(message: "Invalid MCP subscription acknowledgment")
        }
        notifications = try MCPSubscriptionFilter(json: filter)
        rawValue = json
    }
}

public struct MCPSubscriptionCloseResult: Sendable {
    public let graceful: Bool
    public let reason: String?
    public let error: (any Error)?
}

public struct MCPSubscription: Sendable {
    public let id: Int
    public let notifications: MCPSubscriptionFilter
    let completion: MCPSubscriptionCompletion
    let cancel: @Sendable () async -> Void

    public func close() async { await cancel() }
    public var closed: MCPSubscriptionCloseResult { get async { await completion.wait() } }
}

actor MCPSubscriptionCompletion {
    private var result: MCPSubscriptionCloseResult?
    private var listeners: [CheckedContinuation<MCPSubscriptionCloseResult, Never>] = []

    func wait() async -> MCPSubscriptionCloseResult {
        if let result { return result }
        return await withCheckedContinuation { listeners.append($0) }
    }

    func resolve(_ result: MCPSubscriptionCloseResult) {
        self.result = result
        for listener in listeners { listener.resume(returning: result) }
        listeners.removeAll()
    }
}

/// The transport can still return a cancelled id on a shared stream. Bound both
/// the retention time and count, and ignore each cancelled reply only once.
final class MCPCancelledRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(id: Int, time: UInt64)] = []

    func record(_ id: Int, now: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        lock.lock()
        defer { lock.unlock() }
        expire(now)
        if entries.count == 1024 { entries.removeFirst() }
        entries.append((id, now))
    }

    func consume(_ id: Int, now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        expire(now)
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return false }
        entries.remove(at: index)
        return true
    }

    private func expire(_ now: UInt64) {
        while let first = entries.first, now >= first.time, now - first.time >= 60_000_000_000 {
            entries.removeFirst()
        }
    }
}

/// Time source for the request deadlines, scoped to the calling task.
struct MCPRequestTiming: Sendable {
    let now: @Sendable () -> UInt64
    let sleep: @Sendable (UInt64) async throws -> Void

    @TaskLocal static var active = MCPRequestTiming(
        now: { DispatchTime.now().uptimeNanoseconds },
        sleep: { try await Task.sleep(nanoseconds: $0) }
    )
}

/// Reset only the inactivity deadline. The outer total timeout stays fixed.
final class MCPProgressClock: @unchecked Sendable {
    private let lock = NSLock()
    private let now: @Sendable () -> UInt64
    private var lastUpdate: UInt64

    init(now: @escaping @Sendable () -> UInt64) {
        self.now = now
        lastUpdate = now()
    }

    func reset() {
        lock.lock()
        lastUpdate = now()
        lock.unlock()
    }

    func remaining(_ duration: UInt64) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        let elapsed = now() - lastUpdate
        return duration - min(duration, elapsed)
    }
}

/// A validated envelope for standard notifications. Unknown extensions still
/// reach the raw onNotification observer unchanged.
public enum MCPNotification: Equatable, Sendable {
    case progress(MCPProgressNotificationParams)
    case cancelled(MCPCancelledNotificationParams)
    case acknowledged(MCPSubscriptionsAcknowledgedNotificationParams)
    case change(MCPSubscriptionNotification)

    public init(json: JSONValue) throws {
        let params = json["params"] ?? .null
        switch json["method"] {
        case "notifications/progress": self = .progress(try .init(json: params))
        case "notifications/cancelled": self = .cancelled(try .init(json: params))
        case "notifications/subscriptions/acknowledged": self = .acknowledged(try .init(json: params))
        default: self = .change(try .init(json: json))
        }
    }
}
