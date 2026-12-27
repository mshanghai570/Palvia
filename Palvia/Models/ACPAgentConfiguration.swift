import Foundation
import SwiftData

/// A non-secret description of an external ACP agent. On iOS this points to a
/// remote ACP WebSocket endpoint or trusted companion, never a local process.
@Model
final class ACPAgentConfiguration {
    var id: UUID = UUID()
    var name: String = ""
    var endpoint: String = ""
    var transportRaw: String = ACPTransportKind.webSocket.rawValue
    var isEnabled: Bool = true
    var statusRaw: String = ACPAgentStatus.disconnected.rawValue
    var capabilitiesRaw: Data?
    /// The agent-side working directory for sessions this agent opens. ACP
    /// resolves it on the **agent's** host, so it is never a local path.
    /// Empty means "not configured", and no session may be opened until the
    /// user supplies an absolute path; there is no invented default.
    var workingDirectory: String = ""
    var credentialReference: String?
    /// Explicitly selected native MCP server IDs which this external ACP agent
    /// may receive as HTTP MCP declarations for a delegated session.
    var forwardedMCPServerIDsRaw: String?
    /// Legacy per-tool allowlist. It is not used for ACP forwarding because ACP
    /// connects an entire server rather than an individually filtered tool.
    var allowedMCPToolNamesRaw: String?
    var allowedPalviaToolNamesRaw: String?
    var lastError: String?
    var createdAt: Date = Date()
    var updatedAt: Date = Date()

    init(
        name: String,
        endpoint: String,
        transport: ACPTransportKind = .webSocket,
        workingDirectory: String = ""
    ) {
        self.id = UUID(); self.name = name; self.endpoint = endpoint; self.transportRaw = transport.rawValue
        self.workingDirectory = workingDirectory
        self.credentialReference = "acp.\(id.uuidString)"
    }

    /// Whether this agent has a workspace root an ACP session can actually use.
    var hasValidWorkingDirectory: Bool { ACPWorkspace.isValid(workingDirectory) }

    var transport: ACPTransportKind { ACPTransportKind(rawValue: transportRaw) ?? .webSocket }
    var status: ACPAgentStatus { ACPAgentStatus(rawValue: statusRaw) ?? .disconnected }
    var capabilities: ACPAgentCapabilities { (try? capabilitiesRaw.flatMap { try JSONDecoder().decode(ACPAgentCapabilities.self, from: $0) }) ?? .init() }
    var forwardedMCPServerIDs: Set<UUID> {
        get {
            Set((forwardedMCPServerIDsRaw ?? "").split(separator: "|").compactMap { UUID(uuidString: String($0)) })
        }
        set {
            forwardedMCPServerIDsRaw = newValue.isEmpty ? nil : newValue.map(\.uuidString).sorted().joined(separator: "|")
        }
    }
    var allowedMCPToolNames: Set<String> { Set((allowedMCPToolNamesRaw ?? "").split(separator: "|").map(String.init)) }
    var allowedPalviaToolNames: Set<String> { Set((allowedPalviaToolNamesRaw ?? "").split(separator: "|").map(String.init)) }
}

enum ACPTransportKind: String, Codable, CaseIterable { case webSocket = "websocket", streamableHTTP = "streamable_http", stdio }
enum ACPAgentStatus: String, Codable { case disconnected, connecting, connected, error, unsupported }

struct ACPExternalSession: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let agentID: UUID
    var status: String
}
