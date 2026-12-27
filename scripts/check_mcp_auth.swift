// Run against the production client without a simulator:
// swiftc -parse-as-library Palvia/Services/MCP/MCPClient.swift scripts/check_mcp_auth.swift -o /tmp/check_mcp_auth
// /tmp/check_mcp_auth
import Foundation

// Only satisfies the client's unrelated tools/list result type in this harness.
struct MCPTool: Decodable {}

private final class AuthenticationStub: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let scenario = request.url!.lastPathComponent
        let expected = scenario == "missing" ? nil : "Bearer test-secret"
        guard request.value(forHTTPHeaderField: "Authorization") == expected else {
            client?.urlProtocol(self, didFailWithError: URLError(.userAuthenticationRequired))
            return
        }
        var status = scenario == "forbidden" ? 403 : 401
        var body = "server body contains test-secret"
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(contentsOf: buffer.prefix(count))
            }
        }
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        precondition(object?["method"] as? String != nil)
        if scenario == "notification", object?["method"] as? String == "initialize" {
            status = 200
            body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2025-03-26\"}}"
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json", "Mcp-Session-Id": "test-session"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main
private struct CheckMCPAuthentication {
    static func main() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AuthenticationStub.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        for (scenario, token) in [("missing", nil), ("missing", " \n"), ("supplied", " \ntest-secret\n"), ("notification", "test-secret"), ("forbidden", "test-secret")] as [(String, String?)] {
            let client = MCPClient(endpoint: URL(string: "https://test.invalid/\(scenario)")!, token: token, urlSession: session)
            do {
                _ = try await client.initialize()
                fatalError("Expected authentication failure")
            } catch let error as MCPClientError {
                switch error {
                case .unauthorized(let supplied):
                    precondition(scenario != "forbidden")
                    precondition(supplied == (scenario != "missing"))
                case .httpStatus(let status):
                    precondition(scenario == "forbidden" && status == 403)
                default: fatalError("Unexpected error: \(error)")
                }
                precondition(!error.localizedDescription.contains("test-secret"))
                if scenario == "notification" {
                    let sessionID = await client.currentSessionID()
                    precondition(sessionID == "test-session")
                }
                print("PASS: \(scenario)")
            }
        }
    }
}
