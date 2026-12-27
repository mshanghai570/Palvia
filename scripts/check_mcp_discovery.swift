import Foundation

private let toolJSON = ##"{"name":"update_issue_type","description":"Fixture","inputSchema":{"type":"object","properties":{"issue_type":{"anyOf":[{"type":"string","minLength":1},{"type":"null"}]},"priority":{"enum":[1,2,3]},"labels":{"type":"array","items":{"$ref":"#/$defs/label"}}},"$defs":{"label":{"type":"string"}},"additionalProperties":{"type":"string"},"required":["issue_type"]}}"##

private final class DiscoveryStub: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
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
        let object = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
        let method = object["method"] as! String
        let id = object["id"] as? Int ?? 0
        let scenario = request.url!.lastPathComponent
        let isStream = scenario.hasPrefix("sse")
        let result = method == "initialize" ? #"{"protocolVersion":"2025-03-26"}"# : "{\"tools\":[\(toolJSON)]}"
        var body = "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":\(result)}"
        if isStream {
            body = ": keepalive\r\nevent: message\r\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{}}\r\n\r\nevent: message\r\ndata: \(body)\r\n\r\n"
        }
        let notification = method == "notifications/initialized"
        let response = HTTPURLResponse(url: request.url!, statusCode: notification ? 202 : 200, httpVersion: nil, headerFields: ["Content-Type": isStream ? "text/event-stream; charset=utf-8" : "application/json", "Mcp-Session-Id": "fixture-session"])!
        if method != "initialize" { precondition(request.value(forHTTPHeaderField: "Mcp-Session-Id") == "fixture-session") }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !notification {
            // Chunk boundaries must not affect SSE framing or UTF-8 decoding.
            for byte in body.utf8 { client?.urlProtocol(self, didLoad: Data([byte])) }
        }
        client?.urlProtocolDidFinishLoading(self)
    }
}

@main
private struct CheckMCPDiscovery {
    static func main() async {
        var failures = 0
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DiscoveryStub.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        for scenario in ["json", "sse"] {
            do {
                let client = MCPClient(endpoint: URL(string: "https://test.invalid/\(scenario)")!, token: "fixture-token", urlSession: session)
                _ = try await client.initialize()
                let tools = try await client.listTools()
                precondition(tools.count == 1 && tools[0].name == "update_issue_type")
                let original = try JSONSerialization.jsonObject(with: Data(toolJSON.utf8)) as! NSDictionary
                let encoded = try JSONEncoder().encode(tools[0])
                let roundTrip = try JSONSerialization.jsonObject(with: encoded) as! NSDictionary
                precondition(original.isEqual(to: roundTrip as! [AnyHashable: Any]))
                print("PASS: \(scenario) discovery and complete schema round-trip")
            } catch {
                failures += 1
                print("FAIL: \(scenario): \(error)")
            }
        }
        if failures > 0 { exit(1) }
    }
}
