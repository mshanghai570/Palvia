import Foundation
import SwiftData

final class ACPService {
    typealias TransportFactory = @Sendable (URL, String?) -> any ACPTransport
    typealias MCPCredentialLoader = @Sendable (String?) async throws -> String?

    private let modelContext: ModelContext
    private let transportFactory: TransportFactory
    private let mcpCredentialLoader: MCPCredentialLoader

    init(
        modelContext: ModelContext,
        transportFactory: @escaping TransportFactory = { endpoint, token in
            ACPWebSocketTransport(endpoint: endpoint, token: token)
        },
        mcpCredentialLoader: @escaping MCPCredentialLoader = { reference in
            try KeychainMCPSecretStore.load(reference: reference)
        }
    ) {
        self.modelContext = modelContext
        self.transportFactory = transportFactory
        self.mcpCredentialLoader = mcpCredentialLoader
    }

    func agents() -> [ACPAgentConfiguration] {
        (try? modelContext.fetch(FetchDescriptor<ACPAgentConfiguration>(sortBy: [SortDescriptor(\.createdAt)]))) ?? []
    }

    func discover(_ agent: ACPAgentConfiguration) async throws -> ACPAgentCapabilities {
        guard agent.isEnabled else { throw ACPClientError.disconnected }
        guard agent.transport == .webSocket else {
            agent.statusRaw = ACPAgentStatus.unsupported.rawValue
            throw ACPClientError.unsupportedTransport
        }
        guard let endpoint = URL(string: agent.endpoint) else { throw ACPClientError.invalidEndpoint }
        agent.statusRaw = ACPAgentStatus.connecting.rawValue
        try? modelContext.save()
        do {
            let token = try KeychainMCPSecretStore.load(reference: agent.credentialReference)
            let transport = ACPWebSocketTransport(endpoint: endpoint, token: token)
            let capabilities = try await transport.connect()
            agent.capabilitiesRaw = try JSONEncoder().encode(capabilities)
            agent.statusRaw = ACPAgentStatus.connected.rawValue
            agent.lastError = nil
            agent.updatedAt = Date()
            try modelContext.save()
            await transport.disconnect()
            return capabilities
        } catch {
            agent.statusRaw = ACPAgentStatus.error.rawValue
            agent.lastError = error.localizedDescription
            try? modelContext.save()
            throw error
        }
    }

    func saveCredential(_ credential: String?, for agent: ACPAgentConfiguration) throws {
        if let credential, !credential.isEmpty { try KeychainMCPSecretStore.save(credential, reference: agent.credentialReference ?? "") }
        else { KeychainMCPSecretStore.delete(reference: agent.credentialReference) }
    }

    func delete(_ agent: ACPAgentConfiguration) {
        KeychainMCPSecretStore.delete(reference: agent.credentialReference)
        modelContext.delete(agent)
        try? modelContext.save()
    }

    /// ACP agents are exposed as normal, narrowly scoped Palvia tools. The
    /// configured agent owns its credentials; only the task text crosses this
    /// boundary. No Palvia tools, MCP servers, or credentials are inherited.
    func toolDefinitions(for agent: Agent) -> [LLMToolDefinition] {
        agents().compactMap { configuration in
            guard configuration.isEnabled,
                  configuration.status == .connected,
                  // Without a usable workspace root every session would fail
                  // at session/new, so do not offer the model a dead tool.
                  configuration.hasValidWorkingDirectory,
                  agent.isACPAgentAllowed(configuration.id)
            else { return nil }
            let alias = ACPAgentAlias.make(configuration.name, id: configuration.id)
            return ToolDefinitionBuilder.build(
                name: alias,
                description: "Delegate an independent task to ACP agent \(configuration.name) in its working directory \(configuration.workingDirectory). It receives only this task and its configured permissions. Return its final result to the user.",
                properties: ["task": ToolDefinitionBuilder.stringParam("A self-contained task for the external agent")],
                required: ["task"]
            )
        }
    }

    func invoke(
        alias: String,
        arguments: [String: Any],
        for caller: Agent,
        eventHandler: @escaping ACPExecutionSession.EventHandler = { _ in },
        permissionHandler: @escaping ACPExecutionSession.PermissionHandler = { _ in .cancelled }
    ) async throws -> ToolCallResult {
        guard let configuration = agents().first(where: {
            ACPAgentAlias.make($0.name, id: $0.id) == alias && $0.isEnabled && caller.isACPAgentAllowed($0.id)
        }) else { throw ACPClientError.disconnected }
        guard configuration.transport == .webSocket else { throw ACPClientError.unsupportedTransport }
        guard let endpoint = URL(string: configuration.endpoint) else { throw ACPClientError.invalidEndpoint }
        guard let task = arguments["task"] as? String, !task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ACPClientError.malformedMessage
        }
        // ACP resolves cwd on the agent's host. Validate the configured root
        // before opening a socket so a misconfiguration reads as a
        // configuration error rather than a mysterious transport failure.
        let workingDirectory = try ACPWorkspace.validatedRoot(configuration.workingDirectory)
        let mcpServerSources = forwardedMCPServerSources(for: configuration)

        let token = try KeychainMCPSecretStore.load(reference: configuration.credentialReference)
        let transport = transportFactory(endpoint, token)
        do {
            let result = try await ACPExecutionSession(
                transport: transport,
                workingDirectory: workingDirectory,
                mcpServerSources: mcpServerSources,
                mcpCredentialLoader: mcpCredentialLoader,
                eventHandler: eventHandler,
                permissionHandler: permissionHandler
            ).run(task: task)
            configuration.statusRaw = ACPAgentStatus.connected.rawValue
            configuration.lastError = nil
            configuration.updatedAt = Date()
            try? modelContext.save()
            return ToolCallResult(result)
        } catch {
            configuration.statusRaw = ACPAgentStatus.error.rawValue
            configuration.lastError = error.localizedDescription
            try? modelContext.save()
            throw error
        }
    }

    /// Resolves only explicit, enabled Streamable HTTP selections. These are
    /// non-secret until ACP capability negotiation admits the session payload.
    private func forwardedMCPServerSources(for configuration: ACPAgentConfiguration) -> [ACPMCPServerSource] {
        let selectedIDs = configuration.forwardedMCPServerIDs
        guard !selectedIDs.isEmpty else { return [] }
        return MCPService(modelContext: modelContext).servers().compactMap { server in
            guard selectedIDs.contains(server.id),
                  server.isEnabled,
                  server.transport == .streamableHTTP,
                  let endpoint = URL(string: server.endpoint),
                  endpoint.scheme?.lowercased() == "https"
            else { return nil }
            return ACPMCPServerSource(
                name: server.name,
                url: server.endpoint,
                credentialReference: server.credentialReference
            )
        }
    }
}

enum ACPAgentAlias {
    static func make(_ name: String, id: UUID) -> String {
        let slug = name.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "_" }.joined()
        return "acp_\(slug)_\(id.uuidString.prefix(8).lowercased())_delegate"
    }
}
