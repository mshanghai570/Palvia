import XCTest
@testable import Palvia

final class ACPFoundationTests: XCTestCase {
    func testConfigurationUsesSeparateCredentialNamespace() {
        let config = ACPAgentConfiguration(name: "Codex companion", endpoint: "wss://agent.example.com/acp")
        XCTAssertEqual(config.transport, .webSocket)
        XCTAssertTrue(config.credentialReference?.hasPrefix("acp.") == true)
        XCTAssertTrue(config.allowedMCPToolNames.isEmpty)
        XCTAssertTrue(config.allowedPalviaToolNames.isEmpty)
    }

    @MainActor
    func testExternalAgentAliasIsNamespacedAndPermissioned() {
        let configuration = ACPAgentConfiguration(name: "Codex companion", endpoint: "wss://agent.example.com/acp")
        let alias = ACPAgentAlias.make(configuration.name, id: configuration.id)
        XCTAssertTrue(alias.hasPrefix("acp_codex_companion_"))

        let lead = Agent(name: "Lead")
        XCTAssertTrue(lead.isACPAgentAllowed(configuration.id))
        lead.allowedACPAgentIDs = []
        XCTAssertFalse(lead.isACPAgentAllowed(configuration.id))
    }

    func testTransportMockCanStreamLifecycle() async throws {
        let transport = ACPMockTransport()
        let capabilities = try await transport.connect()
        XCTAssertEqual(capabilities, ACPAgentCapabilities(supportsSessionResume: true))
        let stream = await transport.events()
        var iterator = stream.makeAsyncIterator()
        let session = try await transport.createSession(workingDirectory: "/agent-side/project", mcpServers: [])
        let result = try await transport.sendPrompt(sessionID: session, prompt: "Fix the build")
        XCTAssertEqual(result, "end_turn")
        let created = await iterator.next()
        XCTAssertEqual(created, .sessionCreated(session))
        let progress = await iterator.next()
        XCTAssertEqual(progress, .progress("Fix the build"))
        try await transport.cancel(sessionID: session)
        let cancelled = await iterator.next()
        XCTAssertEqual(cancelled, .cancelled)
    }
}

private actor ACPMockTransport: ACPTransport {
    private var continuation: AsyncStream<ACPEvent>.Continuation?
    func events() async -> AsyncStream<ACPEvent> {
        let pair = AsyncStream<ACPEvent>.makeStream()
        continuation = pair.continuation
        return pair.stream
    }
    func connect() async throws -> ACPAgentCapabilities { ACPAgentCapabilities(supportsSessionResume: true) }
    func createSession(workingDirectory: String, mcpServers: [ACPMCPServer]) async throws -> String {
        let id = "session-1"; continuation?.yield(.sessionCreated(id)); return id
    }
    func sendPrompt(sessionID: String, prompt: String) async throws -> String { continuation?.yield(.progress(prompt)); return "end_turn" }
    func cancel(sessionID: String) async throws { continuation?.yield(.cancelled) }
    func disconnect() async { continuation?.finish() }
}
