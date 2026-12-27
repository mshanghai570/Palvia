import Foundation

/// Coordinates one remote ACP delegated turn. The prompt response's
/// `stopReason` is converted by the transport into an ordered `.completed`
/// event after all preceding session updates.
final class ACPExecutionSession: @unchecked Sendable {
    typealias EventHandler = @Sendable (ACPEvent) async -> Void
    typealias PermissionHandler = @Sendable (ACPPermissionRequest) async -> ACPPermissionOutcome

    private let transport: any ACPTransport
    private let workingDirectory: String
    private let mcpServerSources: [ACPMCPServerSource]
    private let mcpCredentialLoader: @Sendable (String?) async throws -> String?
    private let eventHandler: EventHandler
    private let permissionHandler: PermissionHandler

    init(
        transport: any ACPTransport,
        workingDirectory: String,
        mcpServerSources: [ACPMCPServerSource] = [],
        mcpCredentialLoader: @escaping @Sendable (String?) async throws -> String? = { reference in
            try KeychainMCPSecretStore.load(reference: reference)
        },
        eventHandler: @escaping EventHandler = { _ in },
        permissionHandler: @escaping PermissionHandler = { _ in .cancelled }
    ) {
        self.transport = transport
        self.workingDirectory = workingDirectory
        self.mcpServerSources = mcpServerSources
        self.mcpCredentialLoader = mcpCredentialLoader
        self.eventHandler = eventHandler
        self.permissionHandler = permissionHandler
    }

    func run(task: String) async throws -> String {
        // Reject an unusable root before opening a socket, so a misconfigured
        // agent fails with a configuration error instead of a transport error.
        let root = try ACPWorkspace.validatedRoot(workingDirectory)
        let state = ACPExecutionState(
            transport: transport,
            eventHandler: eventHandler,
            permissionHandler: permissionHandler
        )
        // Subscribe before opening the socket so an eager peer cannot lose its
        // first lifecycle notification.
        let eventStream = await transport.events()
        let eventTask = Task {
            for await event in eventStream {
                await state.consume(event)
            }
            await state.eventStreamEnded()
        }

        do {
            let output = try await withTaskCancellationHandler(operation: {
                let capabilities = try await transport.connect()
                let mcpServers = try await resolvedMCPServers(for: capabilities)
                let sessionID = try await transport.createSession(workingDirectory: root, mcpServers: mcpServers)
                await state.setSessionID(sessionID)
                _ = try await transport.sendPrompt(sessionID: sessionID, prompt: task)
                return try await state.waitForCompletion()
            }, onCancel: {
                Task { await state.cancel() }
            })
            eventTask.cancel()
            await transport.disconnect()
            return output
        } catch {
            await state.fail(error)
            eventTask.cancel()
            await transport.disconnect()
            throw error
        }
    }

    private func resolvedMCPServers(for capabilities: ACPAgentCapabilities) async throws -> [ACPMCPServer] {
        guard !mcpServerSources.isEmpty else { return [] }
        guard capabilities.supportsMCPHTTP else {
            throw ACPClientError.unsupportedCapability("mcpCapabilities.http")
        }

        var servers: [ACPMCPServer] = []
        for source in mcpServerSources {
            let token = try await mcpCredentialLoader(source.credentialReference)
            let headers = token.flatMap { $0.isEmpty ? nil : $0 }.map {
                [ACPMCPServer.Header(name: "Authorization", value: "Bearer \($0)")]
            } ?? []
            servers.append(ACPMCPServer(name: source.name, url: source.url, headers: headers))
        }
        return servers
    }
}

private actor ACPExecutionState {
    private let transport: any ACPTransport
    private let eventHandler: ACPExecutionSession.EventHandler
    private let permissionHandler: ACPExecutionSession.PermissionHandler

    private var sessionID: String?
    private var output = ""
    private var pendingPermissions: [String: ACPPermissionRequest] = [:]
    private var terminalResult: Result<String, Error>?
    private var completion: CheckedContinuation<String, Error>?

    init(
        transport: any ACPTransport,
        eventHandler: @escaping ACPExecutionSession.EventHandler,
        permissionHandler: @escaping ACPExecutionSession.PermissionHandler
    ) {
        self.transport = transport
        self.eventHandler = eventHandler
        self.permissionHandler = permissionHandler
    }

    func setSessionID(_ sessionID: String) {
        self.sessionID = sessionID
    }

    func waitForCompletion() async throws -> String {
        if let terminalResult {
            return try terminalResult.get()
        }
        return try await withCheckedThrowingContinuation { completion = $0 }
    }

    func consume(_ event: ACPEvent) async {
        guard terminalResult == nil else { return }

        switch event {
        case .messageChunk(let eventSessionID, let text) where eventSessionID == sessionID:
            output += text
            await eventHandler(event)
        case .state(let eventSessionID, _) where eventSessionID == sessionID:
            // State notifications are advisory UI updates. Stable ACP defines
            // the end of a prompt turn with the matching session/prompt
            // response's stopReason, not with an idle state notification.
            await eventHandler(event)
        case .permissionRequest(let request) where request.sessionID == sessionID:
            await handlePermissionRequest(request)
        case .progress, .toolActivity, .thoughtChunk, .plan, .usage, .mode, .config, .sessionInfo:
            await eventHandler(event)
        case .failed(let message):
            finish(.failure(ACPClientError.server(message)))
        case .completed(let stopReason):
            if stopReason == "cancelled" {
                finish(.failure(CancellationError()))
            } else {
                finish(.success(output))
                await eventHandler(event)
            }
        case .cancelled:
            finish(.failure(CancellationError()))
        case .connected, .sessionCreated:
            break
        default:
            break
        }
    }

    func eventStreamEnded() {
        guard terminalResult == nil else { return }
        finish(.failure(ACPClientError.disconnected))
    }

    func fail(_ error: Error) {
        guard terminalResult == nil else { return }
        finish(.failure(error))
    }

    func cancel() async {
        guard terminalResult == nil else { return }

        let pending = Array(pendingPermissions.values)
        pendingPermissions.removeAll()
        if let sessionID {
            try? await transport.cancel(sessionID: sessionID)
        }
        for request in pending {
            try? await transport.respondToPermission(requestID: request.id, outcome: .cancelled)
        }
        finish(.failure(CancellationError()))
    }

    private func handlePermissionRequest(_ request: ACPPermissionRequest) async {
        pendingPermissions[request.id] = request
        await eventHandler(.permissionRequest(request))
        let outcome = await permissionHandler(request)
        guard pendingPermissions.removeValue(forKey: request.id) != nil else { return }

        do {
            try await transport.respondToPermission(requestID: request.id, outcome: outcome)
        } catch {
            finish(.failure(error))
        }
    }

    private func finish(_ result: Result<String, Error>) {
        guard terminalResult == nil else { return }
        terminalResult = result
        completion?.resume(with: result)
        completion = nil
    }
}
