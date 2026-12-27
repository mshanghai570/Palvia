import Foundation
import SwiftData

final class MCPService {
    private let modelContext: ModelContext
    init(modelContext: ModelContext) { self.modelContext = modelContext }

    func servers() -> [MCPServer] {
        (try? modelContext.fetch(FetchDescriptor<MCPServer>(sortBy: [SortDescriptor(\.createdAt)]))) ?? []
    }

    func addGitHubServer(token: String? = nil) throws -> MCPServer {
        let server = MCPServer(name: "GitHub", endpoint: "https://api.githubcopilot.com/mcp/")
        modelContext.insert(server)
        if let token, !token.isEmpty { try KeychainMCPSecretStore.save(token, reference: server.credentialReference ?? "") }
        try modelContext.save()
        return server
    }

    func discover(_ server: MCPServer) async throws {
        guard server.isEnabled else { return }
        guard server.transport == .streamableHTTP else {
            server.statusRaw = MCPConnectionStatus.unsupported.rawValue
            server.lastError = MCPClientError.unsupportedTransport.localizedDescription
            try? modelContext.save()
            throw MCPClientError.unsupportedTransport
        }
        guard let endpoint = MCPServerEndpoint.url(from: server.endpoint) else { throw MCPClientError.invalidEndpoint }
        server.statusRaw = MCPConnectionStatus.connecting.rawValue
        server.lastError = nil
        try? modelContext.save()
        let token = try KeychainMCPSecretStore.load(reference: server.credentialReference)
        let client = MCPClient(endpoint: endpoint, token: token, sessionID: server.sessionID)
        do {
            server.sessionID = try await client.initialize()
            server.discoveredTools = try await client.listTools()
            server.lastResponseFormat = await client.responseFormat()
            server.statusRaw = MCPConnectionStatus.connected.rawValue
            server.updatedAt = Date()
            try modelContext.save()
        } catch {
            server.sessionID = nil
            server.lastResponseFormat = await client.responseFormat()
            server.statusRaw = MCPConnectionStatus.error.rawValue
            server.lastError = error.localizedDescription
            try? modelContext.save()
            throw error
        }
    }

    func updateCredential(_ secret: String?, for server: MCPServer) throws {
        if let secret, !secret.isEmpty { try KeychainMCPSecretStore.save(secret, reference: server.credentialReference ?? "") }
        else { KeychainMCPSecretStore.delete(reference: server.credentialReference) }
    }

    func delete(_ server: MCPServer) {
        KeychainMCPSecretStore.delete(reference: server.credentialReference)
        modelContext.delete(server)
        try? modelContext.save()
    }

    func invoke(alias: String, arguments: [String: Any], for agent: Agent) async throws -> ToolCallResult {
        guard let resolved = resolvedTool(alias: alias, agent: agent) else { throw MCPClientError.malformedResponse }
        guard let endpoint = MCPServerEndpoint.url(from: resolved.server.endpoint) else { throw MCPClientError.invalidEndpoint }
        let token = try KeychainMCPSecretStore.load(reference: resolved.server.credentialReference)
        let client = MCPClient(endpoint: endpoint, token: token, sessionID: resolved.server.sessionID)
        do {
            if resolved.server.sessionID == nil { resolved.server.sessionID = try await client.initialize() }
            let result = try await client.callTool(name: resolved.tool.name, arguments: arguments)
            resolved.server.sessionID = await client.currentSessionID()
            resolved.server.statusRaw = MCPConnectionStatus.connected.rawValue
            resolved.server.lastError = nil
            try? modelContext.save()
            let text = result.content.compactMap(\.text).joined(separator: "\n")
            return ToolCallResult(result.isError == true ? "[MCP Error] \(text)" : text)
        } catch {
            resolved.server.sessionID = nil
            resolved.server.statusRaw = MCPConnectionStatus.error.rawValue
            resolved.server.lastError = error.localizedDescription
            try? modelContext.save()
            throw error
        }
    }

    func toolDefinitions(for agent: Agent) -> [LLMToolDefinition] {
        servers().flatMap { server -> [LLMToolDefinition] in
            guard server.isEnabled, server.status == .connected else { return [] }
            return server.discoveredTools.compactMap { tool in
                guard server.allowedToolNames.isEmpty || server.allowedToolNames.contains(tool.name) else { return nil }
                let alias = MCPToolAlias.make(server: server.name, tool: tool.name)
                guard agent.isMCPToolAllowed(alias) else { return nil }
                return LLMToolDefinition(function: LLMFunctionDefinition(name: alias, description: "MCP \(server.name): \(tool.description ?? tool.name)", parameters: tool.inputSchema))
            }
        }
    }

    private func resolvedTool(alias: String, agent: Agent) -> (server: MCPServer, tool: MCPTool)? {
        for server in servers() where server.isEnabled && server.status == .connected {
            for tool in server.discoveredTools where MCPToolAlias.make(server: server.name, tool: tool.name) == alias {
                guard (server.allowedToolNames.isEmpty || server.allowedToolNames.contains(tool.name)), agent.isMCPToolAllowed(alias) else { return nil }
                return (server, tool)
            }
        }
        return nil
    }
}

enum MCPToolAlias {
    static func make(server: String, tool: String) -> String { "mcp_\(slug(server))_\(slug(tool))" }
    private static func slug(_ value: String) -> String {
        value.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "_" }.joined().replacingOccurrences(of: "__", with: "_")
    }
}

enum MCPServerEndpoint {
    static func url(from rawValue: String) -> URL? {
        let trimmedValue = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmedValue),
              url.scheme?.lowercased() == "https",
              url.host != nil else {
            return nil
        }
        return url
    }
}
