import XCTest
import SwiftData
@testable import Palvia

final class MCPFoundationTests: XCTestCase {
    @MainActor
    func testServerPersistsOnlyCredentialReference() throws {
        let server = MCPServer(name: "GitHub", endpoint: "https://example.com/mcp")
        XCTAssertEqual(server.transport, .streamableHTTP)
        XCTAssertTrue(server.credentialReference?.hasPrefix("mcp.") == true)
        XCTAssertNil(server.discoveredToolsRaw)
    }

    func testToolAliasIsStableAndNamespaced() {
        XCTAssertEqual(MCPToolAlias.make(server: "GitHub", tool: "search_code"), "mcp_github_search_code")
        XCTAssertNotEqual(
            MCPToolAlias.make(server: "GitHub", tool: "search_code"),
            MCPToolAlias.make(server: "Other", tool: "search_code")
        )
    }

    func testHTTPSMCPServerEndpointTrimsPastedWhitespace() throws {
        let endpoint = try XCTUnwrap(MCPServerEndpoint.url(from: " \nhttps://api.githubcopilot.com/mcp/ \n"))
        XCTAssertEqual(endpoint.absoluteString, "https://api.githubcopilot.com/mcp/")
    }

    func testMCPToolDecodesGitHubWrappedInputSchema() throws {
        let data = Data("""
        {
          "name": "list_notifications",
          "description": "List notifications.",
          "inputSchema": {
            "json": {
              "type": "object",
              "properties": { "page": { "type": "number" } }
            }
          }
        }
        """.utf8)

        let tool = try JSONDecoder().decode(MCPTool.self, from: data)
        XCTAssertEqual(tool.inputSchema.type, "object")
        XCTAssertEqual(tool.inputSchema.properties?["page"]?.type, "number")
    }

    @MainActor
    func testSubAgentStartsWithNoMCPAccess() throws {
        let schema = Schema([Agent.self, AgentConfig.self, Session.self, Message.self, LLMProvider.self,
                             CodeSnippet.self, CronJob.self, Skill.self, InstalledSkill.self,
                             SessionEmbedding.self, MCPServer.self])
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let parent = Agent(name: "Lead")
        context.insert(parent)
        let child = AgentService(modelContext: context).createSubAgent(name: "Child", parentAgent: parent)
        XCTAssertTrue(parent.isMCPToolAllowed("mcp_github_search_code"))
        XCTAssertFalse(child.isMCPToolAllowed("mcp_github_search_code"))
    }

    @MainActor
    func testExplicitMCPAllowlistRoundTrips() {
        let agent = Agent(name: "Lead")
        agent.allowedMCPToolNames = ["mcp_github_search_code"]
        XCTAssertTrue(agent.isMCPToolAllowed("mcp_github_search_code"))
        XCTAssertFalse(agent.isMCPToolAllowed("mcp_github_create_issue"))
    }

    @MainActor
    func testConnectedInventoryRespectsServerAndAgentAllowlists() throws {
        let schema = Schema([Agent.self, AgentConfig.self, Session.self, Message.self, LLMProvider.self,
                             CodeSnippet.self, CronJob.self, Skill.self, InstalledSkill.self,
                             SessionEmbedding.self, MCPServer.self])
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let agent = Agent(name: "Lead")
        agent.allowedMCPToolNames = ["mcp_github_search_code"]
        let server = MCPServer(name: "GitHub", endpoint: "https://example.com/mcp")
        server.statusRaw = MCPConnectionStatus.connected.rawValue
        server.allowedToolNames = ["search_code"]
        server.discoveredTools = [
            MCPTool(name: "search_code", description: "Search", inputSchema: JSONSchema()),
            MCPTool(name: "create_issue", description: "Create", inputSchema: JSONSchema())
        ]
        context.insert(agent)
        context.insert(server)
        try context.save()

        let definitions = MCPService(modelContext: context).toolDefinitions(for: agent)
        XCTAssertEqual(definitions.map { $0.function.name }, ["mcp_github_search_code"])
        XCTAssertFalse(definitions.contains { $0.function.name == "mcp_github_create_issue" })
    }

    @MainActor
    func testDisabledServerRejectsInvocationBeforeNetwork() async throws {
        let schema = Schema([Agent.self, AgentConfig.self, Session.self, Message.self, LLMProvider.self,
                             CodeSnippet.self, CronJob.self, Skill.self, InstalledSkill.self,
                             SessionEmbedding.self, MCPServer.self])
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let agent = Agent(name: "Lead")
        let server = MCPServer(name: "GitHub", endpoint: "https://example.com/mcp")
        server.isEnabled = false
        server.statusRaw = MCPConnectionStatus.connected.rawValue
        server.discoveredTools = [MCPTool(name: "search_code", description: "Search", inputSchema: JSONSchema())]
        context.insert(agent)
        context.insert(server)
        try context.save()

        do {
            _ = try await MCPService(modelContext: context).invoke(
                alias: "mcp_github_search_code", arguments: [:], for: agent
            )
            XCTFail("disabled server should not be invoked")
        } catch MCPClientError.malformedResponse {
            // Expected: resolvedTool rejects disabled servers before any URLSession call.
        } catch {
            XCTFail("unexpected disabled-server error: \(error)")
        }
    }

    @MainActor
    func testDisconnectedServersDoNotEnterToolInventory() throws {
        let schema = Schema([Agent.self, AgentConfig.self, Session.self, Message.self, LLMProvider.self,
                             CodeSnippet.self, CronJob.self, Skill.self, InstalledSkill.self,
                             SessionEmbedding.self, MCPServer.self])
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let agent = Agent(name: "Lead")
        let server = MCPServer(name: "GitHub", endpoint: "https://example.com/mcp")
        server.discoveredTools = [MCPTool(name: "search_code", description: "Search", inputSchema: JSONSchema())]
        context.insert(agent)
        context.insert(server)
        try context.save()
        XCTAssertFalse(MCPService(modelContext: context).toolDefinitions(for: agent).contains { $0.function.name.hasPrefix("mcp_") })
    }

    func testMCPPreambleDoesNotContainCredentialTransportDetails() {
        let preamble = AppleEcosystemBridge.jsPreamble(blockedActions: [], execId: "test")
        XCTAssertFalse(preamble.localizedCaseInsensitiveContains("authorization"))
        XCTAssertFalse(preamble.localizedCaseInsensitiveContains("bearer"))
        XCTAssertFalse(preamble.localizedCaseInsensitiveContains("credential"))
    }

    func testDiscoveryDecodesJSONResponse() async throws {
        MCPDiscoveryTestStub.mode = .json
        let client = makeDiscoveryClient()
        _ = try await client.initialize()
        let tools = try await client.listTools()
        XCTAssertEqual(tools.map(\.name), ["update_issue_type"])
        XCTAssertEqual(tools[0].inputSchema.properties?["labels"]?.type, "array")
        let responseFormat = await client.responseFormat()
        XCTAssertEqual(responseFormat, "JSON (application/json)")
    }

    func testDiscoveryDecodesCRLFSSEResponseAndIgnoresNotifications() async throws {
        MCPDiscoveryTestStub.mode = .sse
        let client = makeDiscoveryClient()
        _ = try await client.initialize()
        let tools = try await client.listTools()
        XCTAssertEqual(tools.map(\.name), ["update_issue_type"])
        let responseFormat = await client.responseFormat()
        XCTAssertEqual(responseFormat, "SSE (text/event-stream)")
    }

    func testDiscoveryReportsMalformedResponse() async throws {
        MCPDiscoveryTestStub.mode = .malformed
        let client = makeDiscoveryClient()
        do {
            _ = try await client.initialize()
            _ = try await client.listTools()
            XCTFail("Malformed discovery response should fail")
        } catch MCPClientError.decoding {
            // Expected: the UI receives a useful format error.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    private func makeDiscoveryClient() -> MCPClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MCPDiscoveryTestStub.self]
        return MCPClient(endpoint: URL(string: "https://mcp.test/discovery")!, token: nil,
                         urlSession: URLSession(configuration: configuration))
    }
}

private final class MCPDiscoveryTestStub: URLProtocol, @unchecked Sendable {
    enum Mode { case json, sse, malformed }
    static var mode: Mode = .json

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let object = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]
        let method = object?["method"] as? String ?? ""
        let id = object?["id"] as? Int ?? 0
        let isNotification = method == "notifications/initialized"
        let contentType: String
        let body: String
        if isNotification {
            contentType = "application/json"; body = ""
        } else if method == "initialize" {
            contentType = "application/json"
            body = "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"protocolVersion\":\"2025-03-26\"}}"
        } else {
            switch Self.mode {
            case .json:
                contentType = "application/json"; body = Self.result(id: id)
            case .sse:
                contentType = "text/event-stream"
                body = ": keepalive\\r\\nevent: message\\r\\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}\\r\\n\\r\\nevent: message\\r\\ndata: \(Self.result(id: id))\\r\\n\\r\\n"
            case .malformed:
                contentType = "application/json"; body = "not-json"
            }
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: isNotification ? 202 : 200,
                                       httpVersion: nil, headerFields: ["Content-Type": contentType])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty { client?.urlProtocol(self, didLoad: Data(body.utf8)) }
        client?.urlProtocolDidFinishLoading(self)
    }

    private static func result(id: Int) -> String {
        "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"tools\":[{\"name\":\"update_issue_type\",\"description\":\"Fixture\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"labels\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}}}}]}}"
    }
}
