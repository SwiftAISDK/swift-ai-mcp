import Foundation
import CryptoKit
import SwiftAIProvider
import SwiftAITransport
import SwiftAIProviderUtilities
import SwiftAI


/// Successful OAuth responses can contain credentials. Keep their raw bytes
/// out of the parsing error, including its associated values.
func parseMCPOAuthResponse(_ response: AIHTTPResponse) throws -> JSONValue {
    do {
        return try decodeJSONBody(response.body)
    } catch {
        throw MCPClientError(message: "Invalid OAuth JSON response.", statusCode: response.statusCode)
    }
}

func throwOAuthServerErrorIfNeeded(_ response: AIHTTPResponse) throws {
    guard !(200..<300).contains(response.statusCode) else { return }
    if let raw = try? response.jsonValue(), let error = raw["error"]?.stringValue {
        throw MCPOAuthServerError(
            statusCode: response.statusCode,
            code: error,
            message: raw["error_description"]?.stringValue ?? "",
            uri: raw["error_uri"]?.stringValue
        )
    }
    throw MCPOAuthServerError(
        statusCode: response.statusCode,
        message: "HTTP \(response.statusCode): Invalid OAuth error response. Raw body: \(response.bodyText)"
    )
}

func generateCodeVerifier() -> String {
    var bytes = [UInt8]()
    bytes.reserveCapacity(32)
    for _ in 0..<32 {
        bytes.append(UInt8.random(in: UInt8.min...UInt8.max))
    }
    return mcpOAuthBase64URL(Data(bytes))
}

func codeChallenge(for verifier: String) -> String {
    mcpOAuthBase64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
}

func mcpOAuthBase64URL(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

func resourceURLStripSlash(_ resource: URL) -> String {
    let href = resource.absoluteString
    if resource.path == "/", href.hasSuffix("/") {
        return String(href.dropLast())
    }
    return href
}

func resourceURLFromServerURL(_ url: URL) -> URL {
    var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
    components?.fragment = nil
    if components?.path.isEmpty == true { components?.path = "/" }
    return components?.url ?? url
}

func checkResourceAllowed(requestedResource: URL, configuredResource: URL) -> Bool {
    guard requestedResource.scheme == configuredResource.scheme,
          requestedResource.host == configuredResource.host,
          requestedResource.port == configuredResource.port else {
        return false
    }
    let requestedPath = requestedResource.path.hasSuffix("/") ? requestedResource.path : "\(requestedResource.path)/"
    let configuredPath = configuredResource.path.hasSuffix("/") ? configuredResource.path : "\(configuredResource.path)/"
    guard requestedPath.count >= configuredPath.count else { return false }
    return requestedPath.hasPrefix(configuredPath)
}

private func matchesMCPOAuthOrigin(_ endpoint: URL, _ origin: URL) -> Bool {
    // URLComponents can reject a long loopback hostname that URL already parsed.
    // Compare the parsed authority directly, including the port, in that case.
    if isSameOrigin(endpoint.absoluteString, origin.absoluteString) { return true }
    guard let scheme = endpoint.scheme?.lowercased(), scheme == origin.scheme?.lowercased(),
          let host = endpoint.host, !host.isEmpty, host == origin.host,
          isLoopbackMCPOAuthURL(origin) else { return false }
    return endpoint.port == origin.port
}

func assertSafeMCPOAuthEndpoint(_ endpointURL: URL, trustedOrigin: URL? = nil) throws {
    let scheme = endpointURL.scheme?.lowercased()
    if let trustedOrigin,
       matchesMCPOAuthOrigin(endpointURL, trustedOrigin),
       (scheme == "http" || scheme == "https"),
       endpointURL.host?.isEmpty == false {
        return
    }

    do {
        guard scheme == "http" || scheme == "https" else {
            throw AIError.invalidArgument(
                argument: "url",
                message: "URL scheme must be http or https."
            )
        }
        _ = try validateDownloadURL(endpointURL.absoluteString)
    } catch {
        throw MCPClientError(
            message: "OAuth endpoint URL is not allowed: \(endpointURL.absoluteString)"
        )
    }
}

func isLoopbackMCPOAuthURL(_ url: URL) -> Bool {
    guard let rawHost = url.host?.lowercased(), !rawHost.isEmpty else { return false }
    let host = String(rawHost.reversed().drop(while: { $0 == "." }).reversed())
    if host == "localhost" || host.hasSuffix(".localhost") || host == "::1" || host == "[::1]" {
        return true
    }
    let octets = host.split(separator: ".", omittingEmptySubsequences: false)
    return octets.count == 4
        && octets.first == "127"
        && octets.allSatisfy { UInt8($0) != nil }
}

func trustedMCPOAuthCredentialOrigin(_ authorizationServerURL: URL) -> URL? {
    isLoopbackMCPOAuthURL(authorizationServerURL) ? authorizationServerURL : nil
}

extension String {
    var trimmedTrailingSlashForOAuthDiscovery: String {
        var value = self == "/" ? "" : self
        while value.hasSuffix("/") {
            value.removeLast()
        }
        return value
    }
}


extension Array where Element == URLQueryItem {
    /// `URLSearchParams.set`: replaces the first entry in place, removes
    /// later duplicates and appends only when the name is new.
    mutating func set(name: String, value: String) {
        guard let index = firstIndex(where: { $0.name == name }) else {
            append(URLQueryItem(name: name, value: value))
            return
        }
        self[index] = URLQueryItem(name: name, value: value)
        var position = index + 1
        while position < count {
            if self[position].name == name { remove(at: position) } else { position += 1 }
        }
    }
}

/// Configured endpoints retain their trust. Metadata-derived URLs require the
/// native DNS-pinned GET path or an explicitly supplied protected transport.
func sendMCPOAuthEndpoint(_ request: AIHTTPRequest, trustedOrigin: URL?, transport: any AITransport) async throws -> AIHTTPResponse {
    try assertSafeMCPOAuthEndpoint(request.url, trustedOrigin: trustedOrigin)
    if let trustedOrigin, matchesMCPOAuthOrigin(request.url, trustedOrigin) {
        return try await transport.send(request)
    }
    guard transport is URLSessionTransport else {
        // Like an explicit upstream fetch, this is the caller's connect-time
        // DNS-validation boundary; custom transports must enforce that policy.
        return try await transport.send(request)
    }
    guard request.method == "GET" else {
        throw MCPClientError(message: "Untrusted OAuth token and registration endpoints require a custom transport with connect-time DNS validation.")
    }
    do { return try await transport.sendValidatedDownload(request) }
    catch { throw MCPClientError(message: "OAuth discovery requires a DNS-pinned transport: \(String(describing: error))", cause: error) }
}
