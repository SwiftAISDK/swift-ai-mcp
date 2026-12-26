import Foundation
import SwiftAIProvider
import SwiftAITransport
import SwiftAIProviderUtilities
import SwiftAI


public struct MCPRequestOptions: Sendable {
    public var abortSignal: AIAbortSignal?
    public var timeoutMilliseconds: Int?
    public var maxTotalTimeoutMilliseconds: Int?
    public var onProgress: MCPProgressHandler?
    public var resetTimeoutOnProgress = false
    var progressClock: MCPProgressClock?
    var transportHeaders: [String: String]?

    public init(
        abortSignal: AIAbortSignal? = nil,
        timeoutMilliseconds: Int? = nil,
        maxTotalTimeoutMilliseconds: Int? = nil,
        onProgress: MCPProgressHandler? = nil,
        resetTimeoutOnProgress: Bool = false
    ) {
        self.abortSignal = abortSignal
        self.timeoutMilliseconds = timeoutMilliseconds
        self.maxTotalTimeoutMilliseconds = maxTotalTimeoutMilliseconds
        self.transportHeaders = nil
        self.onProgress = onProgress
        self.resetTimeoutOnProgress = resetTimeoutOnProgress
    }

    init(
        abortSignal: AIAbortSignal?,
        timeoutMilliseconds: Int? = nil,
        maxTotalTimeoutMilliseconds: Int? = nil,
        transportHeaders: [String: String]?
    ) {
        self.abortSignal = abortSignal
        self.timeoutMilliseconds = timeoutMilliseconds
        self.maxTotalTimeoutMilliseconds = maxTotalTimeoutMilliseconds
        self.transportHeaders = transportHeaders
    }

    var effectiveTimeoutMilliseconds: Int? {
        switch (timeoutMilliseconds, maxTotalTimeoutMilliseconds) {
        case let (timeout?, maximum?): min(timeout, maximum)
        case let (timeout?, nil): timeout
        case let (nil, maximum?): maximum
        case (nil, nil): nil
        }
    }
}

public final class MCPHTTPTransport: MCPTransport, @unchecked Sendable {
    public var dropsAbortedResponses: Bool { isModernProtocol }
    private let inbound = MCPInboundReceiver()

    public func setInboundHandler(_ handler: MCPInboundHandler?) async {
        await inbound.install(handler)
    }

    public let supportsProtocolVersionDiscovery = true
    public let waitsForProtocolVersionDiscovery = true
    public let supportsMCPToolParameterHeaders = true
    private let url: URL
    var eventEndpoint: URL { url }
    private let headers: [String: String]
    private let transport: any AITransport
    private let streamingTransport: (any AIStreamingTransport)?
    private let authProvider: (any MCPOAuthProvider)?
    private let authorizationRecovery = MCPAuthorizationRecoveryCoordinator()
    private var protocolVersion: String?
    private var sessionID: String?
    private let terminateSessionOnClose: Bool
    private let onSessionIDChange: (@Sendable (String?) -> Void)?
    private let onSessionExpired: (@Sendable (String) -> Void)?
    private var requestHandler: (@Sendable (JSONValue) async -> JSONValue)?
    private var inboundTask: Task<Void, Never>?
    private var isStarted = false
    private var lastInboundEventID: String?
    private let maxInboundReconnectAttempts: Int
    private let inboundReconnectDelayNanoseconds: UInt64
    /// Upstream defaults `redirect` to `'error'`: redirects are not followed
    /// and a redirect response fails the request.
    private let followRedirects: Bool

    public init(
        url: URL,
        headers: [String: String] = [:],
        transport: any AITransport = URLSessionTransport.shared,
        authProvider: (any MCPOAuthProvider)? = nil,
        initialSessionID: String? = nil,
        initialProtocolVersion: String? = nil,
        terminateSessionOnClose: Bool = true,
        onSessionIDChange: (@Sendable (String?) -> Void)? = nil,
        onSessionExpired: (@Sendable (String) -> Void)? = nil,
        maxInboundReconnectAttempts: Int = 2,
        inboundReconnectDelayNanoseconds: UInt64 = 1_000_000_000,
        followRedirects: Bool = false
    ) {
        self.url = url
        self.headers = headers
        self.transport = transport
        self.streamingTransport = transport as? any AIStreamingTransport
        self.authProvider = authProvider
        // Matches upstream `{ type: 'http' }`, which starts in the stateless
        // (modern) protocol until initialization negotiates a legacy version.
        self.protocolVersion = initialProtocolVersion ?? MCPClient.latestProtocolVersion
        self.followRedirects = followRedirects
        self.sessionID = initialSessionID
        self.terminateSessionOnClose = terminateSessionOnClose
        self.onSessionIDChange = onSessionIDChange
        self.onSessionExpired = onSessionExpired
        self.maxInboundReconnectAttempts = maxInboundReconnectAttempts
        self.inboundReconnectDelayNanoseconds = inboundReconnectDelayNanoseconds
    }

    public convenience init(
        url: String,
        headers: [String: String] = [:],
        transport: any AITransport = URLSessionTransport.shared,
        authProvider: (any MCPOAuthProvider)? = nil,
        initialSessionID: String? = nil,
        initialProtocolVersion: String? = nil,
        terminateSessionOnClose: Bool = true,
        onSessionIDChange: (@Sendable (String?) -> Void)? = nil,
        onSessionExpired: (@Sendable (String) -> Void)? = nil,
        maxInboundReconnectAttempts: Int = 2,
        inboundReconnectDelayNanoseconds: UInt64 = 1_000_000_000,
        followRedirects: Bool = false
    ) throws {
        try self.init(
            url: requireURL(url),
            headers: headers,
            transport: transport,
            authProvider: authProvider,
            initialSessionID: initialSessionID,
            initialProtocolVersion: initialProtocolVersion,
            terminateSessionOnClose: terminateSessionOnClose,
            onSessionIDChange: onSessionIDChange,
            onSessionExpired: onSessionExpired,
            maxInboundReconnectAttempts: maxInboundReconnectAttempts,
            inboundReconnectDelayNanoseconds: inboundReconnectDelayNanoseconds,
            followRedirects: followRedirects
        )
    }

    public func setRequestHandler(_ handler: (@Sendable (JSONValue) async -> JSONValue)?) async {
        requestHandler = handler
    }

    public func setProtocolVersion(_ protocolVersion: String?) async {
        self.protocolVersion = protocolVersion
        guard isStarted else { return }
        if isModernProtocol {
            inboundTask?.cancel()
            inboundTask = nil
        } else if inboundTask == nil {
            startInboundSSE()
        }
    }

    public func start() async throws {
        guard !isStarted else {
            throw MCPClientError(message: "MCP HTTP Transport Error: Transport already started. Note: client.connect() calls start() automatically.")
        }
        isStarted = true
        guard !isModernProtocol else { return }
        startInboundSSE()
    }

    private func startInboundSSE() {
        guard !isModernProtocol, inboundTask == nil else { return }
        inboundTask = Task { [weak self] in
            await self?.openInboundSSELoop()
        }
    }

    private func openInboundSSELoop() async {
        defer { if !Task.isCancelled { inboundTask = nil } }
        guard !isModernProtocol else { return }
        var attempts = 0
        while !Task.isCancelled {
            do {
                let shouldReconnectAfterError = try await openInboundSSEOnce()
                if !shouldReconnectAfterError { return }
                return
            } catch is CancellationError {
                return
            } catch {
                guard attempts < maxInboundReconnectAttempts else { return }
                // Upstream: initial delay * 1.5^attempt, capped at 30 seconds.
                let delay = min(Double(inboundReconnectDelayNanoseconds) * pow(1.5, Double(attempts)), 30_000_000_000)
                attempts += 1
                try? await Task.sleep(nanoseconds: UInt64(delay))
            }
        }
    }

    @discardableResult
    private func openInboundSSEOnce() async throws -> Bool {
        guard !isModernProtocol else { return false }
        let requestSessionID = sessionID
        if let streamingTransport {
            let response = try await sendRawStream(
                method: "GET",
                accept: "text/event-stream",
                body: nil,
                extraHeaders: lastInboundEventID.map { ["last-event-id": $0] } ?? [:],
                transport: streamingTransport
            )
            if response.statusCode == 405 {
                return false
            }
            guard (200..<300).contains(response.statusCode) else {
                response.cancelBody()
                if response.statusCode == 404, let requestSessionID {
                    expireSessionID(requestSessionID)
                }
                throw MCPClientError(
                    message: "MCP HTTP Transport Error: GET SSE failed: \(mcpHTTPStatusLine(response.statusCode))",
                    statusCode: response.statusCode,
                    url: url.absoluteString
                )
            }
            _ = try await handleStreamingResponse(response, expectedID: nil)
            return true
        }

        let response = try await sendRaw(
            method: "GET",
            accept: "text/event-stream",
            body: nil,
            extraHeaders: lastInboundEventID.map { ["last-event-id": $0] } ?? [:]
        )
        if response.statusCode == 405 {
            return false
        }
        guard (200..<300).contains(response.statusCode) else {
            if response.statusCode == 404, let requestSessionID {
                expireSessionID(requestSessionID)
            }
            throw MCPClientError(
                message: "MCP HTTP Transport Error: GET SSE failed: \(mcpHTTPStatusLine(response.statusCode))",
                statusCode: response.statusCode,
                url: url.absoluteString,
                responseBody: response.bodyText
            )
        }
        _ = try await handleBufferedResponse(response, expectedID: nil)
        return true
    }

    public func request(_ message: JSONValue) async throws -> JSONValue {
        try await request(message, options: nil)
    }

    public func request(_ message: JSONValue, options: MCPRequestOptions?) async throws -> JSONValue {
        let response = try await send(message, options: options)
        try options?.abortSignal?.throwIfAborted()
        let expectedID = message["id"]?.intValue
        if let responseID = expectedID, let array = response.arrayValue {
            guard let match = array.first(where: { $0["id"]?.intValue == responseID }) else {
                throw MCPClientError(message: "MCP HTTP Transport Error: response batch did not include id \(responseID).")
            }
            return match
        }
        return response
    }

    public func notify(_ message: JSONValue) async throws {
        try await sendNotification(message)
    }

    public func close() async throws {
        inboundTask?.cancel()
        inboundTask = nil
        defer { isStarted = false }
        guard !isModernProtocol, terminateSessionOnClose, sessionID != nil else { return }
        _ = try? await sendRaw(
            method: "DELETE",
            accept: "application/json",
            body: nil
        )
    }

    private func send(_ message: JSONValue, options: MCPRequestOptions? = nil) async throws -> JSONValue {
        try options?.abortSignal?.throwIfAborted()
        let isInitializeRequest = message["method"]?.stringValue == "initialize"
        let extraHeaders = modernRequestHeaders(for: message, options: options)
        if let streamingTransport {
            let response = try await sendRawStream(
                method: "POST",
                accept: "application/json, text/event-stream",
                body: try encodeJSONBody(message),
                extraHeaders: extraHeaders,
                includeSessionID: !isInitializeRequest,
                abortSignal: options?.abortSignal,
                expectsRPCResponse: message["id"] != nil,
                transport: streamingTransport
            )
            restartInboundSSEAfterAccepted(response.statusCode)
            let signal = options?.abortSignal
            let reader = Task {
                try await self.handleStreamingResponse(response, expectedID: message["id"]?.intValue, abortSignal: signal)
            }
            let registration = signal?.addAbortHandler { _ in reader.cancel() }
            defer { registration?.cancel() }
            return try await withTaskCancellationHandler {
                do {
                    return try await reader.value
                } catch {
                    try signal?.throwIfAborted()
                    throw error
                }
            } onCancel: {
                reader.cancel()
            }
        }

        let response = try await sendRaw(
            method: "POST",
            accept: "application/json, text/event-stream",
            body: try encodeJSONBody(message),
            extraHeaders: extraHeaders,
            includeSessionID: !isInitializeRequest,
            abortSignal: options?.abortSignal,
            expectsRPCResponse: message["id"] != nil
        )
        try options?.abortSignal?.throwIfAborted()
        restartInboundSSEAfterAccepted(response.statusCode)
        return try await handleBufferedResponse(response, expectedID: message["id"]?.intValue, abortSignal: options?.abortSignal)
    }

    private func sendNotification(_ message: JSONValue) async throws {
        if let streamingTransport {
            let response = try await sendRawStream(
                method: "POST",
                accept: "application/json, text/event-stream",
                body: try encodeJSONBody(message),
                transport: streamingTransport
            )
            response.cancelBody()
            restartInboundSSEAfterAccepted(response.statusCode)
            return
        }

        let response = try await sendRaw(
            method: "POST",
            accept: "application/json, text/event-stream",
            body: try encodeJSONBody(message)
        )
        restartInboundSSEAfterAccepted(response.statusCode)
    }

    /// Upstream retries the optional inbound SSE stream after a 202 Accepted
    /// response when no stream is open (for example after an earlier 405).
    private func restartInboundSSEAfterAccepted(_ statusCode: Int) {
        guard statusCode == 202, isStarted, !isModernProtocol, inboundTask == nil else { return }
        startInboundSSE()
    }

    private func sendRaw(
        method: String,
        accept: String,
        body: Data?,
        extraHeaders: [String: String] = [:],
        includeSessionID: Bool = true,
        abortSignal: AIAbortSignal? = nil,
        expectsRPCResponse: Bool = false,
        triedAuth: Bool = false
    ) async throws -> AIHTTPResponse {
        try abortSignal?.throwIfAborted()
        let requestSessionID = !isModernProtocol && includeSessionID ? sessionID : nil
        let requestHeaders = try await commonHeaders(accept: accept, hasBody: body != nil, extraHeaders: extraHeaders, includeSessionID: includeSessionID)
        let response = try await transport.send(AIHTTPRequest(
            method: method,
            url: url,
            headers: requestHeaders,
            body: body,
            abortSignal: abortSignal,
            followRedirects: followRedirects
        ))
        applySessionID(from: response)
        if method == "GET", response.statusCode == 405 {
            return response
        }
        if response.statusCode == 401, let authProvider, !triedAuth {
            let parameters = mcpOAuthWWWAuthenticateParameters(from: response.headers)
            let authorized = try await authorizationRecovery.recover(
                provider: authProvider,
                failedAuthorization: mcpAuthorizationHeader(in: requestHeaders),
                resourceMetadataURL: parameters.resourceMetadataURL,
                scope: parameters.scope
            )
            guard authorized else {
                throw MCPClientError(
                    message: "MCP HTTP Transport Error: Unauthorized",
                    statusCode: response.statusCode,
                    url: url.absoluteString,
                    responseBody: response.bodyText
                )
            }
            return try await sendRaw(
                method: method,
                accept: accept,
                body: body,
                extraHeaders: extraHeaders,
                includeSessionID: includeSessionID,
                abortSignal: abortSignal,
                expectsRPCResponse: expectsRPCResponse,
                triedAuth: true
            )
        }
        if method == "POST", !(200..<300).contains(response.statusCode) {
            throw postFailure(
                statusCode: response.statusCode,
                body: response.bodyText,
                requestSessionID: requestSessionID,
                expectsRPCResponse: expectsRPCResponse
            )
        }
        if method == "GET", !(200..<300).contains(response.statusCode) {
            // The inbound SSE caller reports GET failures with upstream's
            // `GET SSE failed` diagnostics and session-expiry handling.
            return response
        }
        guard (200..<300).contains(response.statusCode) else {
            throw MCPClientError(
                message: "MCP HTTP Transport Error: \(method) \(url.absoluteString) failed with HTTP \(response.statusCode): \(response.bodyText)",
                statusCode: response.statusCode,
                url: url.absoluteString,
                responseBody: response.bodyText
            )
        }
        return response
    }

    private func sendRawStream(
        method: String,
        accept: String,
        body: Data?,
        extraHeaders: [String: String] = [:],
        includeSessionID: Bool = true,
        abortSignal: AIAbortSignal? = nil,
        expectsRPCResponse: Bool = false,
        triedAuth: Bool = false,
        transport: any AIStreamingTransport
    ) async throws -> AIHTTPStreamResponse {
        try abortSignal?.throwIfAborted()
        let requestSessionID = !isModernProtocol && includeSessionID ? sessionID : nil
        let requestHeaders = try await commonHeaders(accept: accept, hasBody: body != nil, extraHeaders: extraHeaders, includeSessionID: includeSessionID)
        let response = try await transport.stream(AIHTTPRequest(
            method: method,
            url: url,
            headers: requestHeaders,
            body: body,
            abortSignal: abortSignal,
            followRedirects: followRedirects
        ))
        applySessionID(from: response)
        if method == "GET", response.statusCode == 405 {
            return response
        }
        if method == "GET", response.statusCode != 401 || authProvider == nil || triedAuth,
           !(200..<300).contains(response.statusCode) {
            return response
        }
        if response.statusCode == 401, let authProvider, !triedAuth {
            response.cancelBody()
            let parameters = mcpOAuthWWWAuthenticateParameters(from: response.headers)
            let authorized = try await authorizationRecovery.recover(
                provider: authProvider,
                failedAuthorization: mcpAuthorizationHeader(in: requestHeaders),
                resourceMetadataURL: parameters.resourceMetadataURL,
                scope: parameters.scope
            )
            guard authorized else {
                throw MCPClientError(
                    message: "MCP HTTP Transport Error: Unauthorized",
                    statusCode: response.statusCode,
                    url: url.absoluteString
                )
            }
            return try await sendRawStream(
                method: method,
                accept: accept,
                body: body,
                extraHeaders: extraHeaders,
                includeSessionID: includeSessionID,
                abortSignal: abortSignal,
                expectsRPCResponse: expectsRPCResponse,
                triedAuth: true,
                transport: transport
            )
        }
        if method == "POST", !(200..<300).contains(response.statusCode) {
            let responseBody = try await collectStreamData(response.body)
            throw postFailure(
                statusCode: response.statusCode,
                body: String(data: responseBody, encoding: .utf8),
                requestSessionID: requestSessionID,
                expectsRPCResponse: expectsRPCResponse
            )
        }
        guard (200..<300).contains(response.statusCode) else {
            throw MCPClientError(
                message: "MCP HTTP Transport Error: \(method) \(url.absoluteString) failed with HTTP \(response.statusCode)",
                statusCode: response.statusCode,
                url: url.absoluteString
            )
        }
        return response
    }

    private func postFailure(
        statusCode: Int,
        body: String?,
        requestSessionID: String?,
        expectsRPCResponse: Bool
    ) -> MCPClientError {
        if expectsRPCResponse, let body,
           let payload = try? JSONDecoder().decode(JSONValue.self, from: Data(body.utf8)),
           let response = try? MCPJSONRPC.validateMessage(payload),
           let error = response["error"],
           let message = error["message"]?.stringValue,
           let code = error["code"]?.intValue {
            return MCPClientError(
                message: message,
                code: code,
                data: error["data"],
                statusCode: statusCode,
                url: url.absoluteString,
                responseBody: body,
                cause: MCPClientError(message: message, code: code, data: error["data"])
            )
        }
        var message = "MCP HTTP Transport Error: POSTing to endpoint (HTTP \(statusCode)): \(body ?? "null")"
        if !isModernProtocol, statusCode == 404 {
            if let requestSessionID {
                expireSessionID(requestSessionID)
                message += ". The MCP session expired. Create a new client without `initialSessionID` to start a fresh session"
            } else {
                message += ". This server does not support HTTP transport. Try using `sse` transport instead"
            }
        }
        return MCPClientError(message: message, statusCode: statusCode, url: url.absoluteString, responseBody: body)
    }

    private func commonHeaders(accept: String, hasBody: Bool, extraHeaders: [String: String], includeSessionID: Bool = true) async throws -> [String: String] {
        var requestHeaders = headers
        requestHeaders["accept"] = accept
        requestHeaders["mcp-protocol-version"] = protocolVersion ?? MCPClient.latestLegacyProtocolVersion
        if hasBody {
            requestHeaders["content-type"] = "application/json"
        }
        if !isModernProtocol, includeSessionID, let sessionID {
            requestHeaders["mcp-session-id"] = sessionID
        }
        requestHeaders.merge(extraHeaders) { _, new in new }
        if let token = try await authProvider?.accessToken(), !token.isEmpty {
            requestHeaders["authorization"] = "Bearer \(token)"
        }
        return mcpWithUserAgentSuffix(requestHeaders)
    }

    private func setSessionID(_ sessionID: String?) {
        guard self.sessionID != sessionID else { return }
        self.sessionID = sessionID
        onSessionIDChange?(sessionID)
    }

    private func applySessionID(from response: AIHTTPResponse) {
        guard !isModernProtocol else { return }
        if let sessionID = response.headerValue("mcp-session-id") {
            setSessionID(sessionID)
        }
    }

    private func applySessionID(from response: AIHTTPStreamResponse) {
        guard !isModernProtocol else { return }
        if let sessionID = response.headerValue("mcp-session-id") {
            setSessionID(sessionID)
        }
    }

    private func expireSessionID(_ expiredSessionID: String) {
        if sessionID == expiredSessionID {
            setSessionID(nil)
        }
        onSessionExpired?(expiredSessionID)
    }

    private var isModernProtocol: Bool {
        (protocolVersion ?? MCPClient.latestProtocolVersion) == MCPClient.latestProtocolVersion
    }

    private func modernRequestHeaders(
        for message: JSONValue,
        options: MCPRequestOptions?
    ) -> [String: String] {
        guard isModernProtocol else { return [:] }
        var requestHeaders = options?.transportHeaders ?? [:]
        guard message["id"] != nil, let method = message["method"]?.stringValue else {
            return requestHeaders
        }
        requestHeaders["Mcp-Method"] = method
        let name: String?
        switch method {
        case "resources/read":
            name = message["params"]?["uri"]?.stringValue
        case "tools/call", "prompts/get", "events/subscribe", "events/unsubscribe", "events/poll", "events/stream":
            name = message["params"]?["name"]?.stringValue
        default:
            name = nil
        }
        if let name {
            requestHeaders["Mcp-Name"] = encodeMCPHeaderValue(name)
        }
        return requestHeaders
    }

    private func handleBufferedResponse(_ response: AIHTTPResponse, expectedID: Int?, abortSignal: AIAbortSignal? = nil) async throws -> JSONValue {
        if response.statusCode == 202 {
            return .object([:])
        }

        let contentType = response.headerValue("content-type") ?? ""
        if contentType.localizedCaseInsensitiveContains("text/event-stream") {
            let messages = try await parseBufferedSSEMessages(response.body, expectedID: expectedID, abortSignal: abortSignal)
            if let expectedID {
                guard let match = messages.first(where: { isMCPResponse($0, id: expectedID) }) else {
                    throw incompleteSSEError(requestID: expectedID, statusCode: response.statusCode)
                }
                return match
            }
            return .array(messages)
        }

        if contentType.isEmpty || contentType.localizedCaseInsensitiveContains("application/json") {
            return try decodeJSONBody(response.body)
        }

        throw MCPClientError(
            message: "MCP HTTP Transport Error: Unexpected content type: \(contentType)",
            statusCode: response.statusCode,
            url: url.absoluteString,
            responseBody: response.bodyText
        )
    }

    private func parseBufferedSSEMessages(_ data: Data, expectedID: Int?, abortSignal: AIAbortSignal?) async throws -> [JSONValue] {
        var messages: [JSONValue] = []
        for event in parseServerSentEvents(data) where event.event == nil || event.event == "message" {
            try abortSignal?.throwIfAborted()
            if let id = event.id {
                lastInboundEventID = id
            }
            do {
                let message = try decodeJSONBody(Data(event.data.utf8))
                if message["method"]?.stringValue != nil, message["id"] == nil {
                    await inbound.deliver(message)
                } else if message["method"]?.stringValue != nil, let requestHandler {
                    let response = await requestHandler(message)
                    try await sendNotification(response)
                } else {
                    messages.append(message)
                    if let expectedID, isMCPResponse(message, id: expectedID) { break }
                }
            } catch {
                throw MCPClientError(message: "MCP HTTP Transport Error: Failed to parse message")
            }
        }
        return messages
    }

    private func handleStreamingResponse(
        _ response: AIHTTPStreamResponse, expectedID: Int?, abortSignal: AIAbortSignal? = nil
    ) async throws -> JSONValue {
        defer { response.cancelBody() }
        try abortSignal?.throwIfAborted()
        if response.statusCode == 202 {
            return .object([:])
        }

        let contentType = response.headerValue("content-type") ?? ""
        if contentType.localizedCaseInsensitiveContains("text/event-stream") {
            let message: JSONValue
            do {
                message = try await processSSEStream(response.body, expectedID: expectedID)
            } catch {
                try abortSignal?.throwIfAborted()
                try Task.checkCancellation()
                guard let expectedID, !(error is MCPClientError), !(error is CancellationError) else { throw error }
                throw incompleteSSEError(requestID: expectedID, statusCode: response.statusCode, cause: error)
            }
            try abortSignal?.throwIfAborted()
            try Task.checkCancellation()
            if let expectedID, !isMCPResponse(message, id: expectedID) {
                throw incompleteSSEError(requestID: expectedID, statusCode: response.statusCode)
            }
            return message
        }

        let body = try await collectStreamData(response.body)
        try abortSignal?.throwIfAborted()
        try Task.checkCancellation()
        if contentType.isEmpty || contentType.localizedCaseInsensitiveContains("application/json") {
            return try decodeJSONBody(body)
        }

        throw MCPClientError(
            message: "MCP HTTP Transport Error: Unexpected content type: \(contentType)",
            statusCode: response.statusCode,
            url: url.absoluteString,
            responseBody: String(data: body, encoding: .utf8)
        )
    }

    private func collectStreamData(_ stream: AsyncThrowingStream<Data, Error>) async throws -> Data {
        var body = Data()
        for try await chunk in stream {
            body.append(chunk)
        }
        return body
    }

    private func processSSEStream(_ stream: AsyncThrowingStream<Data, Error>, expectedID: Int?) async throws -> JSONValue {
        func handleEvent(_ event: ServerSentEvent) async throws -> JSONValue? {
            guard event.event == nil || event.event == "message" else { return nil }
            if let eventID = event.id {
                lastInboundEventID = eventID
            }
            let message: JSONValue
            do {
                message = try decodeJSONBody(Data(event.data.utf8))
            } catch {
                throw MCPClientError(message: "MCP HTTP Transport Error: Failed to parse message")
            }

            try Task.checkCancellation()
            if message["method"]?.stringValue != nil, message["id"] == nil {
                await inbound.deliver(message)
                return nil
            }
            if message["method"]?.stringValue != nil, message["id"] != nil, let requestHandler {
                let response = await requestHandler(message)
                try await sendNotification(response)
                return nil
            }

            if let expectedID {
                return isMCPResponse(message, id: expectedID) ? message : nil
            }
            return nil
        }

        var parser = ServerSentEventParser()
        for try await chunk in stream {
            try Task.checkCancellation()
            for event in try parser.append(chunk) {
                if let message = try await handleEvent(event) {
                    return message
                }
            }
        }

        for event in try parser.finish() {
            if let message = try await handleEvent(event) {
                return message
            }
        }
        return .array([])
    }

    private func isMCPResponse(_ message: JSONValue, id: Int) -> Bool {
        message["id"]?.intValue == id && (message["result"] != nil || message["error"] != nil)
    }

    private func incompleteSSEError(requestID: Int, statusCode: Int, cause: (any Error)? = nil) -> MCPClientError {
        MCPClientError(
            message: "MCP HTTP Transport Error: SSE stream ended before the response for request \(requestID)",
            code: -32000,
            statusCode: statusCode,
            url: url.absoluteString,
            cause: cause
        )
    }
}

func mcpAuthorizationHeader(in headers: [String: String]) -> String? {
    headers.first {
        $0.key.caseInsensitiveCompare("authorization") == .orderedSame
    }?.value
}

actor MCPAuthorizationRecoveryCoordinator {
    private var nextID = 0
    private var inFlight: (id: Int, task: Task<Bool, Error>)?

    func recover(
        provider: any MCPOAuthProvider,
        failedAuthorization: String?,
        resourceMetadataURL: URL?,
        scope: String?
    ) async throws -> Bool {
        let currentAuthorization = try await provider.accessToken().flatMap { token in
            token.isEmpty ? nil : "Bearer \(token)"
        }

        // A late 401 for an older request must not invalidate credentials that
        // another request has already refreshed.
        if let currentAuthorization, currentAuthorization != failedAuthorization {
            return true
        }

        if let inFlight {
            return try await inFlight.task.value
        }

        nextID += 1
        let id = nextID
        let task = Task<Bool, Error> {
            await provider.invalidateCredentials(.tokens)
            return try await provider.authorize(
                resourceMetadataURL: resourceMetadataURL,
                scope: scope
            )
        }
        inFlight = (id, task)

        do {
            let result = try await task.value
            if inFlight?.id == id {
                inFlight = nil
            }
            return result
        } catch {
            if inFlight?.id == id {
                inFlight = nil
            }
            throw error
        }
    }
}
/// Upstream `withUserAgentSuffix(headers, 'ai-sdk/<mcp version>', runtime)`.
let mcpPackageVersion = "2.0.122"
let mcpPackageUserAgent = "ai-sdk/\(mcpPackageVersion)"

func mcpWithUserAgentSuffix(_ headers: [String: String]) -> [String: String] {
    var output = headers
    let existingKey = output.keys.first { $0.caseInsensitiveCompare("user-agent") == .orderedSame }
    let current = existingKey.flatMap { output.removeValue(forKey: $0) } ?? ""
    output["user-agent"] = [current, mcpPackageUserAgent].filter { !$0.isEmpty }.joined(separator: " ")
    return output
}

/// `status statusText` as reported by fetch for standard status codes.
func mcpHTTPStatusLine(_ statusCode: Int) -> String {
    let reasons: [Int: String] = [
        400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found",
        405: "Method Not Allowed", 406: "Not Acceptable", 408: "Request Timeout", 409: "Conflict",
        410: "Gone", 415: "Unsupported Media Type", 429: "Too Many Requests",
        500: "Internal Server Error", 501: "Not Implemented", 502: "Bad Gateway",
        503: "Service Unavailable", 504: "Gateway Timeout"
    ]
    guard let reason = reasons[statusCode] else { return "\(statusCode)" }
    return "\(statusCode) \(reason)"
}

private actor MCPInboundReceiver {
    private var handler: MCPInboundHandler?
    func install(_ handler: MCPInboundHandler?) { self.handler = handler }
    func deliver(_ message: JSONValue) async { await handler?(message) }
}
