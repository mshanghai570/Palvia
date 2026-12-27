import Foundation

/// ACP JSON-RPC over the configured WebSocket endpoint. WebSocket is a
/// Palvia-supported remote/custom transport; ACP's stable wire lifecycle is
/// preserved, while the standardized remote transport RFD remains draft.
actor ACPWebSocketTransport: ACPTransport {
    private let endpoint: URL
    private let token: String?
    private let session: URLSession
    private let outgoingMessageObserver: (@Sendable (String) async -> Void)?
    private var socket: URLSessionWebSocketTask?
    private var requestID = 0
    private var pending: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var inboundPermissionRequestIDs: [String: JSONRPCID] = [:]
    private var eventContinuation: AsyncStream<ACPEvent>.Continuation?
    private var negotiatedCapabilities: ACPAgentCapabilities?

    init(
        endpoint: URL,
        token: String?,
        session: URLSession = .shared,
        outgoingMessageObserver: (@Sendable (String) async -> Void)? = nil
    ) {
        self.endpoint = endpoint
        self.token = token
        self.session = session
        self.outgoingMessageObserver = outgoingMessageObserver
    }

    static func testable(outgoingMessageObserver: (@Sendable (String) async -> Void)? = nil) -> ACPWebSocketTransport {
        ACPWebSocketTransport(
            endpoint: URL(string: "wss://test.invalid/acp")!,
            token: nil,
            outgoingMessageObserver: outgoingMessageObserver
        )
    }

    func events() async -> AsyncStream<ACPEvent> {
        let pair = AsyncStream<ACPEvent>.makeStream()
        eventContinuation = pair.continuation
        return pair.stream
    }

    func connect() async throws -> ACPAgentCapabilities {
        guard endpoint.scheme == "wss" else { throw ACPClientError.invalidEndpoint }
        var urlRequest = URLRequest(url: endpoint)
        if let token, !token.isEmpty {
            urlRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let socket = session.webSocketTask(with: urlRequest)
        self.socket = socket
        socket.resume()
        receiveNext()

        let result = try await request(method: "initialize", params: [
            "protocolVersion": 1,
            "clientInfo": ["name": "Palvia", "version": "1.0"],
            "clientCapabilities": [:]
        ])
        guard let selectedVersion = result.int(at: ["protocolVersion"]) ?? result.int(at: ["protocol_version"]) else {
            throw ACPClientError.malformedMessage
        }
        guard selectedVersion == 1 else {
            throw ACPClientError.unsupportedProtocolVersion(selectedVersion)
        }

        let capabilities = ACPAgentCapabilities(
            supportsSessionResume: result.hasObject(at: ["agentCapabilities", "sessionCapabilities", "resume"]),
            supportsLoadSession: result.bool(at: ["agentCapabilities", "loadSession"]),
            supportsSessionList: result.hasObject(at: ["agentCapabilities", "sessionCapabilities", "list"]),
            supportsSessionDelete: result.hasObject(at: ["agentCapabilities", "sessionCapabilities", "delete"]),
            supportsSessionClose: result.hasObject(at: ["agentCapabilities", "sessionCapabilities", "close"]),
            supportsAdditionalDirectories: result.hasObject(at: ["agentCapabilities", "sessionCapabilities", "additionalDirectories"]),
            supportsCancellation: true,
            supportsImagePrompt: result.bool(at: ["agentCapabilities", "promptCapabilities", "image"]),
            supportsAudioPrompt: result.bool(at: ["agentCapabilities", "promptCapabilities", "audio"]),
            supportsEmbeddedContextPrompt: result.bool(at: ["agentCapabilities", "promptCapabilities", "embeddedContext"]),
            supportsMCPHTTP: result.bool(at: ["agentCapabilities", "mcpCapabilities", "http"]),
            supportsMCPSSE: result.bool(at: ["agentCapabilities", "mcpCapabilities", "sse"]),
            supportsLogout: result.hasObject(at: ["agentCapabilities", "auth", "logout"]),
            agentName: (result["agentInfo"] as? [String: Any])?["name"] as? String,
            agentVersion: (result["agentInfo"] as? [String: Any])?["version"] as? String,
            authMethods: result.authenticationMethods()
        )
        negotiatedCapabilities = capabilities
        eventContinuation?.yield(.connected(capabilities))
        return capabilities
    }

    func createSession(workingDirectory: String, mcpServers: [ACPMCPServer]) async throws -> String {
        let root = try ACPWorkspace.validatedRoot(workingDirectory)
        let result = try await request(method: "session/new", params: [
            "cwd": root,
            "mcpServers": try mcpServerPayload(mcpServers)
        ])
        guard let id = result["sessionId"] as? String else { throw ACPClientError.malformedMessage }
        eventContinuation?.yield(.sessionCreated(id))
        return id
    }

    private func mcpServerPayload(_ servers: [ACPMCPServer]) throws -> [[String: Any]] {
        try servers.map { server in
            let data = try JSONEncoder().encode(server)
            guard let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw ACPClientError.malformedMessage
            }
            return payload
        }
    }

    func loadSession(sessionID: String, cwd: String, additionalDirectories: [String] = []) async throws {
        let roots = try requireAbsoluteWorkspace(cwd: cwd, additionalDirectories: additionalDirectories)
        try requireCapability(negotiatedCapabilities?.supportsLoadSession == true, name: "loadSession")
        _ = try await request(method: "session/load", params: sessionParameters(sessionID: sessionID, roots: roots))
    }

    func resumeSession(sessionID: String, cwd: String, additionalDirectories: [String] = []) async throws {
        let roots = try requireAbsoluteWorkspace(cwd: cwd, additionalDirectories: additionalDirectories)
        try requireCapability(negotiatedCapabilities?.supportsSessionResume == true, name: "sessionCapabilities.resume")
        _ = try await request(method: "session/resume", params: sessionParameters(sessionID: sessionID, roots: roots))
    }

    func listSessions(cwd: String? = nil, cursor: String? = nil) async throws -> ACPSessionListResult {
        try requireCapability(negotiatedCapabilities?.supportsSessionList == true, name: "sessionCapabilities.list")
        var params: [String: Any] = [:]
        // A filter is optional, but when supplied it must be a real absolute root.
        if let cwd { params["cwd"] = try ACPWorkspace.validatedRoot(cwd) }
        if let cursor { params["cursor"] = cursor }
        let result = try await request(method: "session/list", params: params)
        return ACPSessionListResult(
            sessions: result["sessions"] as? [[String: Any]] ?? [],
            nextCursor: result["nextCursor"] as? String
        )
    }

    func deleteSession(sessionID: String) async throws {
        try requireCapability(negotiatedCapabilities?.supportsSessionDelete == true, name: "sessionCapabilities.delete")
        _ = try await request(method: "session/delete", params: ["sessionId": sessionID])
    }

    func closeSession(sessionID: String) async throws {
        try requireCapability(negotiatedCapabilities?.supportsSessionClose == true, name: "sessionCapabilities.close")
        _ = try await request(method: "session/close", params: ["sessionId": sessionID])
    }

    func logout() async throws {
        try requireCapability(negotiatedCapabilities?.supportsLogout == true, name: "auth.logout")
        _ = try await request(method: "logout", params: [:])
    }

    private func sessionParameters(sessionID: String, roots: ACPWorkspace.Roots) -> [String: Any] {
        var params: [String: Any] = [
            "sessionId": sessionID,
            "cwd": roots.cwd,
            "mcpServers": []
        ]
        if !roots.additionalDirectories.isEmpty {
            params["additionalDirectories"] = roots.additionalDirectories
        }
        return params
    }

    /// Validates every workspace root and enforces the capability that gates
    /// `additionalDirectories` on supported lifecycle requests.
    private func requireAbsoluteWorkspace(cwd: String, additionalDirectories: [String]) throws -> ACPWorkspace.Roots {
        let roots = try ACPWorkspace.validatedRoots(cwd: cwd, additionalDirectories: additionalDirectories)
        if !roots.additionalDirectories.isEmpty {
            try requireCapability(negotiatedCapabilities?.supportsAdditionalDirectories == true, name: "sessionCapabilities.additionalDirectories")
        }
        return roots
    }

    private func requireCapability(_ supported: Bool, name: String) throws {
        guard supported else { throw ACPClientError.unsupportedCapability(name) }
    }

    func sendPrompt(sessionID: String, prompt: String) async throws -> String {
        let result = try await request(method: "session/prompt", params: [
            "sessionId": sessionID,
            "prompt": [["type": "text", "text": prompt]]
        ])
        guard let stopReason = result["stopReason"] as? String else {
            throw ACPClientError.malformedMessage
        }
        return stopReason
    }

    func cancel(sessionID: String) async throws {
        try await sendNotification(method: "session/cancel", params: ["sessionId": sessionID])
        eventContinuation?.yield(.cancelled)
    }

    func respondToPermission(requestID: String, outcome: ACPPermissionOutcome) async throws {
        guard let id = inboundPermissionRequestIDs.removeValue(forKey: requestID) else {
            throw ACPClientError.malformedMessage
        }
        let outcomePayload: [String: Any]
        switch outcome {
        case .selected(let optionID):
            outcomePayload = ["outcome": "selected", "optionId": optionID]
        case .cancelled:
            outcomePayload = ["outcome": "cancelled"]
        }
        try await send(["jsonrpc": "2.0", "id": id.value, "result": ["outcome": outcomePayload]])
    }

    func receiveTestMessage(_ rawMessage: String) {
        handleData(Data(rawMessage.utf8))
    }

    func disconnect() async {
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        pending.values.forEach { $0.resume(throwing: ACPClientError.disconnected) }
        pending.removeAll()
        eventContinuation?.finish()
    }

    private func request(method: String, params: [String: Any]) async throws -> [String: Any] {
        requestID += 1
        let id = requestID
        let payload: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            Task { await self.sendPendingRequest(payload, id: id) }
        }
    }

    private func sendPendingRequest(_ payload: [String: Any], id: Int) async {
        do {
            try await send(payload)
        } catch {
            pending.removeValue(forKey: id)?.resume(throwing: error)
        }
    }

    private func sendNotification(method: String, params: [String: Any]) async throws {
        try await send(["jsonrpc": "2.0", "method": method, "params": params])
    }

    private func send(_ payload: [String: Any]) async throws {
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let message = String(decoding: data, as: UTF8.self)
        if let outgoingMessageObserver {
            await outgoingMessageObserver(message)
            return
        }
        guard let socket else { throw ACPClientError.disconnected }
        try await socket.send(.string(message))
    }

    private func receiveNext() {
        guard let socket else { return }
        Task {
            do {
                let message = try await socket.receive()
                await self.handle(message)
                await self.receiveNext()
            } catch {
                await self.fail(error)
            }
        }
    }

    private func handle(_ message: URLSessionWebSocketTask.Message) {
        let data: Data
        switch message {
        case .string(let string): data = Data(string.utf8)
        case .data(let value): data = value
        @unknown default: return
        }
        handleData(data)
    }

    private func handleData(_ data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            eventContinuation?.yield(.failed(ACPClientError.malformedMessage.localizedDescription))
            return
        }
        if let method = object["method"] as? String {
            handleIncomingMethod(method, object: object)
            return
        }
        if let id = object["id"] as? Int, let continuation = pending.removeValue(forKey: id) {
            if let error = object["error"] as? [String: Any] {
                continuation.resume(throwing: ACPClientError.server(error["message"] as? String ?? "Unknown error"))
            } else {
                let result = object["result"] as? [String: Any] ?? [:]
                if let stopReason = result["stopReason"] as? String {
                    eventContinuation?.yield(.completed(stopReason))
                }
                continuation.resume(returning: result)
            }
        }
    }

    private func handleIncomingMethod(_ method: String, object: [String: Any]) {
        let params = object["params"] as? [String: Any] ?? [:]
        if method == "session/update" {
            handleSessionUpdate(params)
        } else if method == "session/request_permission", let jsonRPCID = JSONRPCID(object["id"]) {
            let requestID = jsonRPCID.description
            inboundPermissionRequestIDs[requestID] = jsonRPCID
            let options = (params["options"] as? [[String: Any]] ?? []).compactMap { option -> ACPPermissionOption? in
                guard let id = option["optionId"] as? String else { return nil }
                return ACPPermissionOption(
                    id: id,
                    name: option["name"] as? String ?? id,
                    kind: option["kind"] as? String ?? "other"
                )
            }
            let request = ACPPermissionRequest(
                id: requestID,
                sessionID: params["sessionId"] as? String ?? "",
                summary: permissionSummary(params),
                options: options
            )
            eventContinuation?.yield(.permissionRequest(request))
        } else if method.contains("tool") {
            eventContinuation?.yield(.toolActivity(params.firstStringValue ?? "Tool activity"))
        }
    }

    private func permissionSummary(_ params: [String: Any]) -> String {
        guard let toolCall = params["toolCall"] as? [String: Any] else {
            return params["title"] as? String ?? "External agent requests permission"
        }
        let title = toolCall["title"] as? String
        let kind = toolCall["kind"] as? String
        let action: String
        switch (title, kind) {
        case let (.some(title), .some(kind)): action = "\(title) (\(kind))"
        case let (.some(title), .none): action = title
        case let (.none, .some(kind)): action = kind
        case (.none, .none): action = "External agent requests permission"
        }
        let input = toolCall["rawInput"] ?? toolCall["input"]
        guard let input else { return action }
        return "\(action): \(permissionInputDescription(input))"
    }

    private func permissionInputDescription(_ input: Any) -> String {
        if let string = input as? String { return string }
        guard JSONSerialization.isValidJSONObject(input),
              let data = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return String(describing: input)
        }
        return text
    }

    private func handleSessionUpdate(_ params: [String: Any]) {
        guard let sessionID = params["sessionId"] as? String,
              let update = params["update"] as? [String: Any],
              let kind = update["sessionUpdate"] as? String else {
            eventContinuation?.yield(.progress(params.firstStringValue ?? "Agent update"))
            return
        }
        switch kind {
        case "agent_message_chunk":
            let content = update["content"] as? [String: Any]
            let text = content?["text"] as? String ?? update.firstStringValue ?? ""
            eventContinuation?.yield(.messageChunk(sessionID: sessionID, text: text))
        case "agent_thought_chunk":
            let content = update["content"] as? [String: Any]
            let text = content?["text"] as? String ?? update.firstStringValue ?? ""
            eventContinuation?.yield(.thoughtChunk(sessionID: sessionID, text: text))
        case "tool_call", "tool_call_update":
            eventContinuation?.yield(.toolActivity(update.firstStringValue ?? "Tool activity"))
        case "plan":
            eventContinuation?.yield(.plan(sessionID: sessionID, summary: update.firstStringValue ?? "Agent plan updated"))
        case "usage_update":
            eventContinuation?.yield(.usage(sessionID: sessionID, summary: update.firstStringValue ?? "Session usage updated"))
        case "current_mode_update":
            eventContinuation?.yield(.mode(sessionID: sessionID, modeID: update["modeId"] as? String ?? ""))
        case "config_option_update":
            eventContinuation?.yield(.config(sessionID: sessionID, summary: update.firstStringValue ?? "Session configuration updated"))
        case "session_info_update":
            eventContinuation?.yield(.sessionInfo(sessionID: sessionID, summary: update.firstStringValue ?? "Session information updated"))
        case "state_update":
            let rawState = update["state"] as? String
            let state = ACPForegroundState(rawValue: rawState ?? "") ?? .unknown
            eventContinuation?.yield(.state(sessionID: sessionID, state: state))
        default:
            eventContinuation?.yield(.progress(update.firstStringValue ?? "Agent update"))
        }
    }

    private func fail(_ error: Error) {
        eventContinuation?.yield(.failed(error.localizedDescription))
        pending.values.forEach { $0.resume(throwing: error) }
        pending.removeAll()
        socket = nil
    }
}

private enum JSONRPCID: Sendable {
    case number(Int)
    case string(String)

    init?(_ value: Any?) {
        if let number = value as? Int { self = .number(number) }
        else if let string = value as? String { self = .string(string) }
        else { return nil }
    }

    var value: Any {
        switch self {
        case .number(let number): return number
        case .string(let string): return string
        }
    }

    var description: String {
        switch self {
        case .number(let number): return String(number)
        case .string(let string): return string
        }
    }
}

private extension Dictionary where Key == String, Value == Any {
    func bool(at path: [String], fallback: Bool = false) -> Bool {
        var value: Any = self
        for key in path {
            guard let dict = value as? [String: Any], let next = dict[key] else { return fallback }
            value = next
        }
        return value as? Bool ?? fallback
    }

    func int(at path: [String]) -> Int? {
        var value: Any = self
        for key in path {
            guard let dict = value as? [String: Any], let next = dict[key] else { return nil }
            value = next
        }
        if let number = value as? Int { return number }
        if let number = value as? NSNumber { return number.intValue }
        return nil
    }

    func hasObject(at path: [String]) -> Bool {
        var value: Any = self
        for key in path {
            guard let dict = value as? [String: Any], let next = dict[key] else { return false }
            value = next
        }
        return value is [String: Any]
    }

    func authenticationMethods() -> [ACPAuthenticationMethod] {
        guard let methods = self["authMethods"] as? [[String: Any]] else { return [] }
        return methods.compactMap { method in
            guard let id = method["id"] as? String,
                  let name = method["name"] as? String else { return nil }
            return ACPAuthenticationMethod(
                id: id,
                name: name,
                description: method["description"] as? String,
                type: method["type"] as? String
            )
        }
    }

    var firstStringValue: String? {
        for value in values {
            if let text = value as? String { return text }
            if let dict = value as? [String: Any], let nested = dict.firstStringValue {
                return nested
            }
        }
        return nil
    }
}
