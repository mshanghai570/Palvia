import XCTest
import SwiftData
@testable import Palvia

@MainActor
final class ACPServiceTests: XCTestCase {
    func testInvokeReturnsCompletedStreamedTextNotPromptAcknowledgement() async throws {
        let context = try makeContext()
        let caller = Agent(name: "Lead")
        let configuration = ACPAgentConfiguration(
            name: "Companion",
            endpoint: "wss://agent.example.com/acp",
            workingDirectory: "/agent-side/project"
        )
        context.insert(caller)
        context.insert(configuration)
        try context.save()

        let peer = ACPServiceScriptedTransport(eventsAfterPrompt: [
            .state(sessionID: "s1", state: .running),
            .messageChunk(sessionID: "s1", text: "completed delegated answer"),
            .state(sessionID: "s1", state: .idle)
        ])
        let service = ACPService(modelContext: context, transportFactory: { _, _ in peer })

        let result = try await service.invoke(
            alias: ACPAgentAlias.make(configuration.name, id: configuration.id),
            arguments: ["task": "Fix it"],
            for: caller
        )

        XCTAssertEqual(result.text, "completed delegated answer")
        let roots = await peer.createdWorkingDirectories
        XCTAssertEqual(roots, ["/agent-side/project"])
    }

    func testInvokeWithoutAWorkingDirectoryFailsBeforeOpeningATransport() async throws {
        let context = try makeContext()
        let caller = Agent(name: "Lead")
        let configuration = ACPAgentConfiguration(name: "Companion", endpoint: "wss://agent.example.com/acp")
        context.insert(caller)
        context.insert(configuration)
        try context.save()

        let peer = ACPServiceScriptedTransport(eventsAfterPrompt: [])
        let service = ACPService(modelContext: context, transportFactory: { _, _ in peer })

        do {
            _ = try await service.invoke(
                alias: ACPAgentAlias.make(configuration.name, id: configuration.id),
                arguments: ["task": "Fix it"],
                for: caller
            )
            XCTFail("Expected an unconfigured workspace to be rejected")
        } catch let error as ACPClientError {
            XCTAssertEqual(error.errorDescription, ACPClientError.workspaceNotConfigured.errorDescription)
        }

        let roots = await peer.createdWorkingDirectories
        XCTAssertTrue(roots.isEmpty, "No session may be opened without a working directory")
    }

    func testInvokeRejectsARelativeWorkingDirectory() async throws {
        let context = try makeContext()
        let caller = Agent(name: "Lead")
        let configuration = ACPAgentConfiguration(
            name: "Companion",
            endpoint: "wss://agent.example.com/acp",
            workingDirectory: "relative/project"
        )
        context.insert(caller)
        context.insert(configuration)
        try context.save()

        let peer = ACPServiceScriptedTransport(eventsAfterPrompt: [])
        let service = ACPService(modelContext: context, transportFactory: { _, _ in peer })

        do {
            _ = try await service.invoke(
                alias: ACPAgentAlias.make(configuration.name, id: configuration.id),
                arguments: ["task": "Fix it"],
                for: caller
            )
            XCTFail("Expected a relative workspace to be rejected")
        } catch let error as ACPClientError {
            XCTAssertEqual(
                error.errorDescription,
                ACPClientError.invalidWorkspace("relative/project").errorDescription
            )
        }

        let roots = await peer.createdWorkingDirectories
        XCTAssertTrue(roots.isEmpty, "No session may be opened for a relative root")
    }

    func testToolDefinitionsOmitAgentsWithoutAUsableWorkingDirectory() async throws {
        let context = try makeContext()
        let caller = Agent(name: "Lead")
        let configured = ACPAgentConfiguration(
            name: "Configured",
            endpoint: "wss://configured.example.com/acp",
            workingDirectory: "/agent-side/project"
        )
        let unconfigured = ACPAgentConfiguration(name: "Unconfigured", endpoint: "wss://unconfigured.example.com/acp")
        context.insert(caller)
        context.insert(configured)
        context.insert(unconfigured)
        configured.statusRaw = ACPAgentStatus.connected.rawValue
        unconfigured.statusRaw = ACPAgentStatus.connected.rawValue
        try context.save()

        let names = ACPService(modelContext: context)
            .toolDefinitions(for: caller)
            .map(\.function.name)

        XCTAssertTrue(names.contains(ACPAgentAlias.make(configured.name, id: configured.id)))
        XCTAssertFalse(
            names.contains(ACPAgentAlias.make(unconfigured.name, id: unconfigured.id)),
            "An agent with no working directory must not be offered as a tool"
        )
    }

    func testHeadlessInvocationCancelsPermissionRequest() async throws {
        let context = try makeContext()
        let caller = Agent(name: "Lead")
        let configuration = ACPAgentConfiguration(
            name: "Companion",
            endpoint: "wss://agent.example.com/acp",
            workingDirectory: "/agent-side/project"
        )
        context.insert(caller)
        context.insert(configuration)
        try context.save()

        let request = ACPPermissionRequest(
            id: "permission-1",
            sessionID: "s1",
            summary: "Write a file?",
            options: [ACPPermissionOption(id: "allow", name: "Allow")]
        )
        let peer = ACPServiceScriptedTransport(eventsAfterPrompt: [
            .state(sessionID: "s1", state: .running),
            .permissionRequest(request),
            .messageChunk(sessionID: "s1", text: "done"),
            .state(sessionID: "s1", state: .idle)
        ])
        let service = ACPService(modelContext: context, transportFactory: { _, _ in peer })

        _ = try await service.invoke(
            alias: ACPAgentAlias.make(configuration.name, id: configuration.id),
            arguments: ["task": "Fix it"],
            for: caller
        )

        let permissionOutcomes = await peer.permissionOutcomes
        XCTAssertEqual(permissionOutcomes.count, 1)
        XCTAssertEqual(permissionOutcomes.first?.0, "permission-1")
        XCTAssertEqual(permissionOutcomes.first?.1, .cancelled)
    }

    func testSelectedEnabledHTTPSMCPServerIsForwardedWithItsSessionCredential() async throws {
        let context = try makeContext()
        let caller = Agent(name: "Lead")
        let configuration = ACPAgentConfiguration(name: "Companion", endpoint: "wss://agent.example.com/acp", workingDirectory: "/agent/project")
        let selected = MCPServer(name: "Mac Tools", endpoint: "https://mac.example.com/mcp")
        let unselected = MCPServer(name: "GitHub", endpoint: "https://github.example.com/mcp")
        configuration.forwardedMCPServerIDs = [selected.id]
        context.insert(caller); context.insert(configuration); context.insert(selected); context.insert(unselected)
        try context.save()
        let selectedCredentialReference = selected.credentialReference

        let peer = ACPServiceScriptedTransport(capabilities: ACPAgentCapabilities(supportsMCPHTTP: true), eventsAfterPrompt: [])
        let service = ACPService(
            modelContext: context,
            transportFactory: { _, _ in peer },
            mcpCredentialLoader: { reference in reference == selectedCredentialReference ? "session-secret" : nil }
        )

        _ = try await service.invoke(alias: ACPAgentAlias.make(configuration.name, id: configuration.id), arguments: ["task": "Fix it"], for: caller)

        let servers = await peer.createdMCPServers
        XCTAssertEqual(servers, [
            ACPMCPServer(name: "Mac Tools", url: "https://mac.example.com/mcp", headers: [.init(name: "Authorization", value: "Bearer session-secret")])
        ])
        XCTAssertEqual(configuration.forwardedMCPServerIDsRaw, selected.id.uuidString)
        XCTAssertFalse(selected.credentialReference?.contains("session-secret") ?? false)
    }

    func testDisabledAndUnselectedMCPServersAreNotForwarded() async throws {
        let context = try makeContext()
        let caller = Agent(name: "Lead")
        let configuration = ACPAgentConfiguration(name: "Companion", endpoint: "wss://agent.example.com/acp", workingDirectory: "/agent/project")
        let disabled = MCPServer(name: "Disabled", endpoint: "https://disabled.example.com/mcp")
        let unselected = MCPServer(name: "Unselected", endpoint: "https://unselected.example.com/mcp")
        disabled.isEnabled = false
        configuration.forwardedMCPServerIDs = [disabled.id]
        context.insert(caller); context.insert(configuration); context.insert(disabled); context.insert(unselected)
        try context.save()

        let peer = ACPServiceScriptedTransport(capabilities: ACPAgentCapabilities(supportsMCPHTTP: true), eventsAfterPrompt: [])
        let service = ACPService(modelContext: context, transportFactory: { _, _ in peer })

        _ = try await service.invoke(alias: ACPAgentAlias.make(configuration.name, id: configuration.id), arguments: ["task": "Fix it"], for: caller)

        let servers = await peer.createdMCPServers
        XCTAssertTrue(servers.isEmpty)
    }

    func testSelectedMCPServerRequiresHTTPAgentCapabilityBeforeItsCredentialLoads() async throws {
        let context = try makeContext()
        let caller = Agent(name: "Lead")
        let configuration = ACPAgentConfiguration(name: "Companion", endpoint: "wss://agent.example.com/acp", workingDirectory: "/agent/project")
        let selected = MCPServer(name: "Mac Tools", endpoint: "https://mac.example.com/mcp")
        configuration.forwardedMCPServerIDs = [selected.id]
        context.insert(caller); context.insert(configuration); context.insert(selected)
        try context.save()

        let peer = ACPServiceScriptedTransport(capabilities: ACPAgentCapabilities(supportsMCPHTTP: false), eventsAfterPrompt: [])
        let loader = CredentialLoadRecorder()
        let service = ACPService(
            modelContext: context,
            transportFactory: { _, _ in peer },
            mcpCredentialLoader: { reference in
                await loader.record(reference)
                return "session-secret"
            }
        )

        do {
            _ = try await service.invoke(alias: ACPAgentAlias.make(configuration.name, id: configuration.id), arguments: ["task": "Fix it"], for: caller)
            XCTFail("Expected HTTP MCP forwarding to be refused")
        } catch let error as ACPClientError {
            XCTAssertEqual(error.errorDescription, ACPClientError.unsupportedCapability("mcpCapabilities.http").errorDescription)
        }

        let servers = await peer.createdMCPServers
        let loadedReferences = await loader.references
        XCTAssertTrue(servers.isEmpty)
        XCTAssertTrue(loadedReferences.isEmpty, "The credential must not load before HTTP capability negotiation succeeds")
    }

    private func makeContext() throws -> ModelContext {
        let schema = Schema([
            Agent.self, AgentConfig.self, Session.self, Message.self, LLMProvider.self,
            CodeSnippet.self, CronJob.self, Skill.self, InstalledSkill.self,
            SessionEmbedding.self, ACPAgentConfiguration.self, MCPServer.self
        ])
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        return ModelContext(container)
    }
}

private actor ACPServiceScriptedTransport: ACPTransport {
    private let eventsAfterPrompt: [ACPEvent]
    private let stopReason: String
    private let capabilities: ACPAgentCapabilities
    private var continuation: AsyncStream<ACPEvent>.Continuation?
    private(set) var createdWorkingDirectories: [String] = []
    private(set) var createdMCPServers: [ACPMCPServer] = []
    private(set) var permissionOutcomes: [(String, ACPPermissionOutcome)] = []

    init(capabilities: ACPAgentCapabilities = .init(), eventsAfterPrompt: [ACPEvent], stopReason: String = "end_turn") {
        self.capabilities = capabilities
        self.eventsAfterPrompt = eventsAfterPrompt
        self.stopReason = stopReason
    }

    func events() async -> AsyncStream<ACPEvent> {
        let pair = AsyncStream<ACPEvent>.makeStream()
        continuation = pair.continuation
        return pair.stream
    }

    func connect() async throws -> ACPAgentCapabilities { capabilities }
    func createSession(workingDirectory: String, mcpServers: [ACPMCPServer]) async throws -> String {
        createdWorkingDirectories.append(workingDirectory)
        createdMCPServers = mcpServers
        return "s1"
    }
    func sendPrompt(sessionID: String, prompt: String) async throws -> String {
        for event in eventsAfterPrompt { continuation?.yield(event) }
        continuation?.yield(.completed(stopReason))
        return stopReason
    }
    func cancel(sessionID: String) async throws {}
    func respondToPermission(requestID: String, outcome: ACPPermissionOutcome) async throws {
        permissionOutcomes.append((requestID, outcome))
    }
    func disconnect() async { continuation?.finish() }
}

private actor CredentialLoadRecorder {
    private(set) var references: [String?] = []
    func record(_ reference: String?) { references.append(reference) }
}
