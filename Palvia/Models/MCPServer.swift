import Foundation
import SwiftData

/// Persisted, non-secret configuration for a remote MCP server. Credentials are
/// deliberately represented only by a Keychain reference.
@Model
final class MCPServer {
    var id: UUID = UUID()
    var name: String = ""
    var endpoint: String = ""
    var transportRaw: String = MCPTransport.streamableHTTP.rawValue
    var isEnabled: Bool = true
    var allowedToolNamesRaw: String?
    var discoveredToolsRaw: Data?
    var statusRaw: String = MCPConnectionStatus.disconnected.rawValue
    var lastError: String?
    /// Non-sensitive transport metadata used to diagnose server compatibility.
    var lastResponseFormat: String?
    var sessionID: String?
    var credentialReference: String?
    var createdAt: Date = Date()
    var updatedAt: Date = Date()

    init(name: String, endpoint: String, transport: MCPTransport = .streamableHTTP) {
        self.id = UUID()
        self.name = name
        self.endpoint = endpoint
        self.transportRaw = transport.rawValue
        self.credentialReference = "mcp.\(id.uuidString)"
    }

    var transport: MCPTransport { MCPTransport(rawValue: transportRaw) ?? .streamableHTTP }
    var status: MCPConnectionStatus { MCPConnectionStatus(rawValue: statusRaw) ?? .disconnected }

    /// Empty means every tool the server reports is permitted for this server.
    var allowedToolNames: Set<String> {
        get { Set((allowedToolNamesRaw ?? "").split(separator: "|").map(String.init)) }
        set { allowedToolNamesRaw = newValue.isEmpty ? nil : newValue.sorted().joined(separator: "|") }
    }

    var discoveredTools: [MCPTool] {
        get { (try? discoveredToolsRaw.flatMap { try JSONDecoder().decode([MCPTool].self, from: $0) }) ?? [] }
        set { discoveredToolsRaw = try? JSONEncoder().encode(newValue) }
    }
}

enum MCPTransport: String, Codable, CaseIterable {
    case streamableHTTP = "streamable_http"
    case legacySSE = "legacy_sse"
    case stdio
}

enum MCPConnectionStatus: String, Codable {
    case disconnected, connecting, connected, error, unsupported
}

struct MCPTool: Codable {
    let name: String
    let description: String?
    let inputSchema: JSONSchema

    private enum CodingKeys: String, CodingKey {
        case name, description, inputSchema
    }

    private struct GitHubInputSchema: Decodable {
        let json: JSONSchema
    }

    init(name: String, description: String?, inputSchema: JSONSchema) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        description = try container.decodeIfPresent(String.self, forKey: .description)

        if let directSchema = try? container.decode(JSONSchema.self, forKey: .inputSchema) {
            inputSchema = directSchema
        } else {
            inputSchema = try container.decode(GitHubInputSchema.self, forKey: .inputSchema).json
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(description, forKey: .description)
        try container.encode(inputSchema, forKey: .inputSchema)
    }
}
