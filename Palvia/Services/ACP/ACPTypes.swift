import Foundation

enum ACPForegroundState: String, Sendable, Equatable {
    case running
    case idle
    case unknown
}

enum ACPSessionUpdate: Sendable, Equatable {
    case agentMessageChunk(String)
    case agentThoughtChunk(String)
    case toolCall(String)
    case toolCallUpdate(String)
    case plan(String)
    case usage(String)
    case mode(String)
    case config(String)
    case sessionInfo(String)
    case state(ACPForegroundState)
    case progress(String)
}

struct ACPPermissionOption: Sendable, Equatable {
    let id: String
    let name: String
    let kind: String

    init(id: String, name: String, kind: String = "other") {
        self.id = id
        self.name = name
        self.kind = kind
    }
}

struct ACPPermissionRequest: Sendable, Equatable {
    let id: String
    let sessionID: String
    let summary: String
    let options: [ACPPermissionOption]
}

enum ACPPermissionOutcome: Sendable, Equatable {
    case selected(String)
    case cancelled
}

/// Capability and implementation information negotiated during `initialize`.
/// Optional ACP features are represented explicitly so callers can gate methods
/// instead of guessing from the presence of unrelated fields.
struct ACPAgentCapabilities: Codable, Equatable, Sendable {
    var supportsSessionResume: Bool
    var supportsLoadSession: Bool
    var supportsSessionList: Bool
    var supportsSessionDelete: Bool
    var supportsSessionClose: Bool
    var supportsAdditionalDirectories: Bool
    var supportsCancellation: Bool
    var supportsImagePrompt: Bool
    var supportsAudioPrompt: Bool
    var supportsEmbeddedContextPrompt: Bool
    var supportsMCPHTTP: Bool
    var supportsMCPSSE: Bool
    var supportsLogout: Bool
    var agentName: String?
    var agentVersion: String?
    var authMethods: [ACPAuthenticationMethod]

    init(
        supportsSessionResume: Bool = false,
        supportsLoadSession: Bool = false,
        supportsSessionList: Bool = false,
        supportsSessionDelete: Bool = false,
        supportsSessionClose: Bool = false,
        supportsAdditionalDirectories: Bool = false,
        supportsCancellation: Bool = true,
        supportsImagePrompt: Bool = false,
        supportsAudioPrompt: Bool = false,
        supportsEmbeddedContextPrompt: Bool = false,
        supportsMCPHTTP: Bool = false,
        supportsMCPSSE: Bool = false,
        supportsLogout: Bool = false,
        agentName: String? = nil,
        agentVersion: String? = nil,
        authMethods: [ACPAuthenticationMethod] = []
    ) {
        self.supportsSessionResume = supportsSessionResume
        self.supportsLoadSession = supportsLoadSession
        self.supportsSessionList = supportsSessionList
        self.supportsSessionDelete = supportsSessionDelete
        self.supportsSessionClose = supportsSessionClose
        self.supportsAdditionalDirectories = supportsAdditionalDirectories
        self.supportsCancellation = supportsCancellation
        self.supportsImagePrompt = supportsImagePrompt
        self.supportsAudioPrompt = supportsAudioPrompt
        self.supportsEmbeddedContextPrompt = supportsEmbeddedContextPrompt
        self.supportsMCPHTTP = supportsMCPHTTP
        self.supportsMCPSSE = supportsMCPSSE
        self.supportsLogout = supportsLogout
        self.agentName = agentName
        self.agentVersion = agentVersion
        self.authMethods = authMethods
    }

    private enum CodingKeys: String, CodingKey {
        case supportsSessionResume, supportsLoadSession, supportsSessionList
        case supportsSessionDelete, supportsSessionClose, supportsAdditionalDirectories
        case supportsCancellation, supportsImagePrompt, supportsAudioPrompt
        case supportsEmbeddedContextPrompt, supportsMCPHTTP, supportsMCPSSE
        case supportsLogout, agentName, agentVersion, authMethods
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            supportsSessionResume: try values.decodeIfPresent(Bool.self, forKey: .supportsSessionResume) ?? false,
            supportsLoadSession: try values.decodeIfPresent(Bool.self, forKey: .supportsLoadSession) ?? false,
            supportsSessionList: try values.decodeIfPresent(Bool.self, forKey: .supportsSessionList) ?? false,
            supportsSessionDelete: try values.decodeIfPresent(Bool.self, forKey: .supportsSessionDelete) ?? false,
            supportsSessionClose: try values.decodeIfPresent(Bool.self, forKey: .supportsSessionClose) ?? false,
            supportsAdditionalDirectories: try values.decodeIfPresent(Bool.self, forKey: .supportsAdditionalDirectories) ?? false,
            supportsCancellation: try values.decodeIfPresent(Bool.self, forKey: .supportsCancellation) ?? true,
            supportsImagePrompt: try values.decodeIfPresent(Bool.self, forKey: .supportsImagePrompt) ?? false,
            supportsAudioPrompt: try values.decodeIfPresent(Bool.self, forKey: .supportsAudioPrompt) ?? false,
            supportsEmbeddedContextPrompt: try values.decodeIfPresent(Bool.self, forKey: .supportsEmbeddedContextPrompt) ?? false,
            supportsMCPHTTP: try values.decodeIfPresent(Bool.self, forKey: .supportsMCPHTTP) ?? false,
            supportsMCPSSE: try values.decodeIfPresent(Bool.self, forKey: .supportsMCPSSE) ?? false,
            supportsLogout: try values.decodeIfPresent(Bool.self, forKey: .supportsLogout) ?? false,
            agentName: try values.decodeIfPresent(String.self, forKey: .agentName),
            agentVersion: try values.decodeIfPresent(String.self, forKey: .agentVersion),
            authMethods: try values.decodeIfPresent([ACPAuthenticationMethod].self, forKey: .authMethods) ?? []
        )
    }
}

/// An HTTP MCP server declaration supplied to an ACP agent for one session.
/// Header values are session-scoped secrets and must never be persisted or logged.
struct ACPMCPServer: Codable, Equatable, Sendable {
    struct Header: Codable, Equatable, Sendable {
        let name: String
        let value: String
    }

    let type: String
    let name: String
    let url: String
    let headers: [Header]

    init(name: String, url: String, headers: [Header]) {
        self.type = "http"
        self.name = name
        self.url = url
        self.headers = headers
    }
}

/// A non-secret MCP server selection resolved from Palvia's persisted settings.
/// The credential reference is resolved only after ACP HTTP capability negotiation.
struct ACPMCPServerSource: Sendable, Equatable {
    let name: String
    let url: String
    let credentialReference: String?
}

struct ACPAuthenticationMethod: Codable, Equatable, Sendable {
    let id: String
    let name: String
    let description: String?
    let type: String?
}

struct ACPSessionListResult: @unchecked Sendable {
    let sessions: [[String: Any]]
    let nextCursor: String?
}

/// Validation for ACP session workspace roots.
///
/// ACP requires every session root (`cwd` and each `additionalDirectories`
/// entry) to be an absolute path. The path is resolved on the **agent's** host,
/// not on this device, so Palvia validates shape only — it never touches the
/// agent's filesystem, and it never rewrites the path beyond trimming noise.
///
/// There is deliberately no default working directory: a plausible-looking
/// value such as `/workspace` is a real path on nobody's machine, and silently
/// inventing one produced sessions the agent could not honour.
enum ACPWorkspace {
    struct Roots: Equatable, Sendable {
        let cwd: String
        let additionalDirectories: [String]
    }

    static func isValid(_ raw: String) -> Bool {
        (try? validatedRoot(raw)) != nil
    }

    /// Trims surrounding whitespace and requires an absolute POSIX path.
    static func validatedRoot(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ACPClientError.workspaceNotConfigured }
        guard trimmed.hasPrefix("/") else { throw ACPClientError.invalidWorkspace(raw) }
        // Control characters cannot appear in a server-side path and are a sign
        // the value was pasted from somewhere that mangled it.
        guard !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            throw ACPClientError.invalidWorkspace(raw)
        }
        return trimmed
    }

    static func validatedRoots(cwd: String, additionalDirectories: [String]) throws -> Roots {
        let root = try validatedRoot(cwd)
        let extras = try additionalDirectories.map(validatedRoot)
        return Roots(cwd: root, additionalDirectories: extras)
    }
}

enum ACPEvent: Sendable, Equatable {
    case connected(ACPAgentCapabilities)
    case sessionCreated(String)
    case progress(String)
    case thoughtChunk(sessionID: String, text: String)
    case plan(sessionID: String, summary: String)
    case usage(sessionID: String, summary: String)
    case mode(sessionID: String, modeID: String)
    case config(sessionID: String, summary: String)
    case sessionInfo(sessionID: String, summary: String)
    case toolActivity(String)
    case messageChunk(sessionID: String, text: String)
    case state(sessionID: String, state: ACPForegroundState)
    case permissionRequest(ACPPermissionRequest)
    case completed(String)
    case cancelled
    case failed(String)
}

protocol ACPTransport: Sendable {
    func connect() async throws -> ACPAgentCapabilities
    /// Opens a session rooted at `workingDirectory`, which the agent resolves
    /// on its own host. Must be an absolute path; see `ACPWorkspace`.
    func createSession(workingDirectory: String, mcpServers: [ACPMCPServer]) async throws -> String
    /// Returns the ACP `StopReason` from the session/prompt response.
    func sendPrompt(sessionID: String, prompt: String) async throws -> String
    func cancel(sessionID: String) async throws
    func respondToPermission(requestID: String, outcome: ACPPermissionOutcome) async throws
    func events() async -> AsyncStream<ACPEvent>
    func disconnect() async
}

extension ACPTransport {
    func respondToPermission(requestID: String, outcome: ACPPermissionOutcome) async throws {
        throw ACPClientError.unsupportedPermissionResponse
    }

    func loadSession(sessionID: String, cwd: String, additionalDirectories: [String] = []) async throws {
        throw ACPClientError.unsupportedCapability("loadSession")
    }

    func resumeSession(sessionID: String, cwd: String, additionalDirectories: [String] = []) async throws {
        throw ACPClientError.unsupportedCapability("sessionCapabilities.resume")
    }

    func listSessions(cwd: String? = nil, cursor: String? = nil) async throws -> ACPSessionListResult {
        throw ACPClientError.unsupportedCapability("sessionCapabilities.list")
    }

    func deleteSession(sessionID: String) async throws {
        throw ACPClientError.unsupportedCapability("sessionCapabilities.delete")
    }

    func closeSession(sessionID: String) async throws {
        throw ACPClientError.unsupportedCapability("sessionCapabilities.close")
    }

    func logout() async throws {
        throw ACPClientError.unsupportedCapability("auth.logout")
    }
}

enum ACPClientError: LocalizedError {
    case invalidEndpoint
    case unsupportedTransport
    case unsupportedProtocolVersion(Int)
    case unsupportedCapability(String)
    case workspaceNotConfigured
    case invalidWorkspace(String)
    case unsupportedPermissionResponse
    case disconnected
    case malformedMessage
    case server(String)

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint: return "The ACP agent endpoint is invalid."
        case .unsupportedTransport: return "This ACP transport is not supported on iOS."
        case .unsupportedProtocolVersion(let version): return "The ACP agent selected unsupported ACP protocol version \(version)."
        case .unsupportedCapability(let capability): return "The ACP agent does not advertise the \(capability) capability."
        case .workspaceNotConfigured: return "Set an absolute working directory for this ACP agent before delegating; ACP resolves it on the agent's own host."
        case .invalidWorkspace(let path): return "\(path.isEmpty ? "The working directory" : "\"\(path)\"") must be an absolute agent-side path beginning with \"/\"."
        case .unsupportedPermissionResponse: return "This ACP transport cannot respond to permission requests."
        case .disconnected: return "The ACP agent disconnected."
        case .malformedMessage: return "The ACP agent sent an invalid message."
        case .server(let message): return "ACP agent error: \(message)"
        }
    }
}
