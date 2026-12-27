import Foundation
import Security

/// A small standards-based JSON-RPC client for MCP Streamable HTTP servers.
/// URLSession is the viable transport on iOS; launching a user-configured
/// stdio process is intentionally unsupported in the app sandbox.
actor MCPClient {
    private let endpoint: URL
    private let token: String?
    private var sessionID: String?
    private var lastResponseFormat: String?
    private var requestID = 0
    private let urlSession: URLSession

    init(endpoint: URL, token: String?, sessionID: String? = nil, urlSession: URLSession = .shared) {
        self.endpoint = endpoint
        self.token = token?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.sessionID = sessionID
        self.urlSession = urlSession
    }

    func initialize() async throws -> String? {
        let result: MCPInitializeResult = try await request(
            method: "initialize",
            params: MCPInitializeParams(protocolVersion: "2025-03-26")
        )
        _ = result
        try await notify(method: "notifications/initialized")
        return sessionID
    }

    func listTools() async throws -> [MCPTool] {
        let result: MCPToolsListResult = try await request(method: "tools/list", params: EmptyParams())
        return result.tools
    }

    func callTool(name: String, arguments: [String: Any]) async throws -> MCPCallToolResult {
        let result: MCPCallToolResult = try await request(
            method: "tools/call", params: MCPToolCallParams(name: name, arguments: JSONValue(arguments))
        )
        return result
    }

    func currentSessionID() -> String? { sessionID }

    /// Safe diagnostic metadata only: never includes response bodies, headers,
    /// credentials, or server-provided error text.
    func responseFormat() -> String? { lastResponseFormat }

    private func request<Params: Encodable, Result: Decodable>(method: String, params: Params) async throws -> Result {
        requestID += 1
        let body = MCPRequest(id: requestID, method: method, params: params)
        let (data, response) = try await post(body)
        guard let http = response as? HTTPURLResponse else { throw MCPClientError.invalidResponse }
        if let header = http.value(forHTTPHeaderField: "Mcp-Session-Id") { sessionID = header }
        lastResponseFormat = describeResponseFormat(data: data, response: http)
        try validateStatus(http)
        let responseData = try responseBody(data, response: http, requestID: requestID)
        do {
            let envelope = try JSONDecoder().decode(MCPResponse<Result>.self, from: responseData)
            if let error = envelope.error { throw MCPClientError.server(code: error.code, message: error.message) }
            guard let result = envelope.result else { throw MCPClientError.malformedResponse }
            return result
        } catch let error as MCPClientError {
            throw error
        } catch {
            throw MCPClientError.decoding
        }
    }

    private func notify<Params: Encodable>(method: String, params: Params = EmptyParams()) async throws {
        let body = MCPNotification(method: method, params: params)
        let (_, response) = try await post(body)
        guard let http = response as? HTTPURLResponse else {
            throw MCPClientError.invalidResponse
        }
        try validateStatus(http)
    }

    private func describeResponseFormat(data: Data, response: HTTPURLResponse) -> String {
        let contentType = response.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        if contentType.contains("text/event-stream") { return "SSE (text/event-stream)" }
        if contentType.contains("application/json") { return "JSON (application/json)" }
        let prefix = String(data: data.prefix(32), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if prefix.hasPrefix("data:") { return "SSE (data frame; content type omitted)" }
        if contentType.isEmpty { return "Unknown (content type omitted)" }
        return "Unknown (\(contentType))"
    }

    private func responseBody(_ data: Data, response: HTTPURLResponse, requestID: Int) throws -> Data {
        let contentType = response.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        let looksLikeSSE = contentType.contains("text/event-stream")
            || String(data: data.prefix(32), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("data:") == true
        guard looksLikeSSE else { return data }

        // Normalize all SSE newline forms before splitting. A Streamable HTTP
        // response commonly uses CRLF; treating the two bytes as literal text
        // leaves the JSON-RPC payload with a trailing carriage return and makes decoding
        // fail with Swift's generic "data isn't in the correct format" error.
        let normalizedText = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var dataLines: [String] = []
        var payloads: [Data] = []
        for line in normalizedText.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            if line.isEmpty {
                if !dataLines.isEmpty {
                    let payload = dataLines.joined(separator: "\n")
                    if let payloadData = payload.data(using: .utf8) { payloads.append(payloadData) }
                    dataLines.removeAll()
                }
            } else if line.hasPrefix("data:") {
                var value = String(line.dropFirst(5))
                if value.first == " " { value.removeFirst() }
                dataLines.append(value)
            }
        }
        if !dataLines.isEmpty,
           let payloadData = dataLines.joined(separator: "\n").data(using: .utf8) {
            payloads.append(payloadData)
        }

        for payload in payloads {
            guard let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { continue }
            let matchesID: Bool
            if let id = object["id"] as? NSNumber {
                matchesID = id.intValue == requestID
            } else if let id = object["id"] as? String {
                matchesID = id == String(requestID)
            } else {
                matchesID = false
            }
            if matchesID { return payload }
        }
        throw MCPClientError.malformedResponse
    }

    private func validateStatus(_ response: HTTPURLResponse) throws {
        if response.statusCode == 401 {
            throw MCPClientError.unauthorized(tokenSupplied: token?.isEmpty == false)
        }
        guard (200...299).contains(response.statusCode) else {
            throw MCPClientError.httpStatus(response.statusCode)
        }
    }

    private func post<Body: Encodable>(_ body: Body) async throws -> (Data, URLResponse) {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("Palvia/1.0", forHTTPHeaderField: "User-Agent")
        if let token, !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let sessionID { request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id") }
        request.httpBody = try JSONEncoder().encode(body)
        do { return try await urlSession.data(for: request) }
        catch is CancellationError { throw CancellationError() }
        catch { throw MCPClientError.network(error.localizedDescription) }
    }
}

enum MCPClientError: LocalizedError {
    case unauthorized(tokenSupplied: Bool)
    case invalidEndpoint, unsupportedTransport, invalidResponse, malformedResponse
    case httpStatus(Int), server(code: Int, message: String), network(String), decoding
    case credentialStoreFailed(OSStatus), credentialLoadFailed(OSStatus)
    var errorDescription: String? {
        switch self {
        case .unauthorized(let supplied):
            return supplied
                ? "Authentication failed (HTTP 401). Palvia supplied a Bearer token, but the server did not accept authentication. For GitHub, use an active GitHub personal access token, without the Bearer prefix."
                : "Authentication failed (HTTP 401). No saved Bearer token was available. Enter a token, then tap Discover Tools."
        case .invalidEndpoint: return "The MCP server endpoint is invalid."
        case .unsupportedTransport: return "This MCP transport is not supported on iOS."
        case .invalidResponse: return "The MCP server returned an invalid response."
        case .malformedResponse: return "The MCP server response did not contain a result."
        case .httpStatus(let status): return "The MCP server returned HTTP \(status)."
        case .server(_, let message): return "MCP server error: \(message)"
        case .network(let message): return "MCP connection failed: \(message)"
        case .decoding: return "The MCP server returned data in an unexpected format. It may be using an unsupported response format."
        case .credentialStoreFailed: return "Could not save MCP credentials in Keychain."
        case .credentialLoadFailed: return "Could not read MCP credentials from Keychain."
        }
    }
}

private struct EmptyParams: Codable {}
private struct MCPRequest<Params: Encodable>: Encodable { let jsonrpc = "2.0"; let id: Int; let method: String; let params: Params }
private struct MCPNotification<Params: Encodable>: Encodable { let jsonrpc = "2.0"; let method: String; let params: Params }
private struct MCPResponse<Result: Decodable>: Decodable { let result: Result?; let error: MCPRPCError? }
private struct MCPRPCError: Decodable { let code: Int; let message: String }
private struct MCPInitializeParams: Encodable { let protocolVersion: String; let capabilities: [String: String] = [:]; let clientInfo = MCPClientInfo(name: "Palvia", version: "1.0") }
private struct MCPClientInfo: Encodable { let name: String; let version: String }
private struct MCPInitializeResult: Decodable { let protocolVersion: String? }
private struct MCPToolsListResult: Decodable { let tools: [MCPTool] }
private struct MCPToolCallParams: Encodable { let name: String; let arguments: JSONValue }
struct MCPCallToolResult: Decodable { let content: [MCPContent]; let isError: Bool? }
struct MCPContent: Decodable { let type: String; let text: String? }

/// Preserves arbitrary JSON tool arguments without exposing credentials.
struct JSONValue: Encodable {
    let value: Any
    init(_ value: Any) { self.value = value }
    func encode(to encoder: Encoder) throws {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])
        let json = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        var container = encoder.singleValueContainer()
        if let string = json as? String { try container.encode(string) }
        else if let bool = json as? Bool { try container.encode(bool) }
        else if let number = json as? NSNumber { try container.encode(number.doubleValue) }
        else { try container.encode(try MCPAnyCodable(json)) }
    }
}

private struct MCPAnyCodable: Encodable {
    let value: Any
    init(_ value: Any) throws { self.value = value }
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        if let dict = value as? [String: Any] { try container.encode(dict.mapValues { MCPAnyCodable(unsafe: $0) }) }
        else if let array = value as? [Any] { try container.encode(array.map { MCPAnyCodable(unsafe: $0) }) }
        else if let string = value as? String { try container.encode(string) }
        else if let bool = value as? Bool { try container.encode(bool) }
        else if let number = value as? NSNumber { try container.encode(number.doubleValue) }
        else { try container.encodeNil() }
    }
    private init(unsafe value: Any) { self.value = value }
}
