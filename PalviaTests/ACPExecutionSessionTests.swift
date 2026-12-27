import XCTest
@testable import Palvia

final class ACPExecutionSessionTests: XCTestCase {
    func testRunCompletesFromNormativePromptStopReasonWithoutNonStandardStateEvent() async throws {
        let peer = ScriptedACPTransport(
            eventsAfterPrompt: [.messageChunk(sessionID: "s1", text: "final answer")],
            promptStopReason: "end_turn"
        )

        let result = try await ACPExecutionSession(
            transport: peer,
            workingDirectory: "/agent-side/project"
        ).run(task: "Investigate")

        XCTAssertEqual(result, "final answer")
    }

    func testRunRootsTheSessionAtTheConfiguredAgentSideDirectory() async throws {
        let peer = ScriptedACPTransport()

        _ = try await ACPExecutionSession(
            transport: peer,
            workingDirectory: "/agent-side/project"
        ).run(task: "Investigate")

        let roots = await peer.createdWorkingDirectories
        XCTAssertEqual(roots, ["/agent-side/project"])
    }

    func testRunNormalizesSurroundingWhitespaceInTheWorkingDirectory() async throws {
        let peer = ScriptedACPTransport()

        _ = try await ACPExecutionSession(
            transport: peer,
            workingDirectory: "  /agent-side/project  "
        ).run(task: "Investigate")

        let roots = await peer.createdWorkingDirectories
        XCTAssertEqual(roots, ["/agent-side/project"])
    }

    func testRunRejectsAnUnusableWorkingDirectoryBeforeTouchingTheTransport() async throws {
        for badRoot in ["", "   ", "relative/project", "~/project", "C:\\\\project"] {
            let peer = ScriptedACPTransport()

            do {
                _ = try await ACPExecutionSession(
                    transport: peer,
                    workingDirectory: badRoot
                ).run(task: "Investigate")
                XCTFail("Expected \"\(badRoot)\" to be rejected")
            } catch {
                XCTAssertTrue(error is ACPClientError, "\"\(badRoot)\" should fail as an ACPClientError")
            }

            // Nothing may reach the agent when the root is unusable.
            let roots = await peer.createdWorkingDirectories
            let prompts = await peer.prompts
            XCTAssertTrue(roots.isEmpty, "\"\(badRoot)\" must not open a session")
            XCTAssertTrue(prompts.isEmpty, "\"\(badRoot)\" must not send a prompt")
        }
    }

    func testRunReturnsStreamedOutputAfterRunningThenIdle() async throws {
        let peer = ScriptedACPTransport(eventsAfterPrompt: [
            .state(sessionID: "s1", state: .running),
            .messageChunk(sessionID: "s1", text: "delegated output"),
            .state(sessionID: "s1", state: .idle)
        ])

        let result = try await ACPExecutionSession(
            transport: peer,
            workingDirectory: "/agent-side/project"
        ).run(task: "Investigate")

        XCTAssertEqual(result, "delegated output")
        let prompts = await peer.prompts
        XCTAssertEqual(prompts.count, 1)
        XCTAssertEqual(prompts.first?.0, "s1")
        XCTAssertEqual(prompts.first?.1, "Investigate")
    }

    func testRunRepliesToPermissionBeforeCompleting() async throws {
        let request = ACPPermissionRequest(
            id: "permission-1",
            sessionID: "s1",
            summary: "Write a file?",
            options: [ACPPermissionOption(id: "allow-once", name: "Allow once")]
        )
        let peer = ScriptedACPTransport(eventsAfterPrompt: [
            .state(sessionID: "s1", state: .running),
            .permissionRequest(request),
            .messageChunk(sessionID: "s1", text: "finished"),
            .state(sessionID: "s1", state: .idle)
        ])

        let result = try await ACPExecutionSession(
            transport: peer,
            workingDirectory: "/agent-side/project",
            permissionHandler: { permission in
                XCTAssertEqual(permission, request)
                return .selected("allow-once")
            }
        ).run(task: "Do it")

        XCTAssertEqual(result, "finished")
        let permissionOutcomes = await peer.permissionOutcomes
        XCTAssertEqual(permissionOutcomes.count, 1)
        XCTAssertEqual(permissionOutcomes.first?.0, "permission-1")
        XCTAssertEqual(permissionOutcomes.first?.1, .selected("allow-once"))
    }

    func testCancellingRunSendsCancelAndCancelsPendingPermission() async throws {
        let request = ACPPermissionRequest(
            id: "permission-1",
            sessionID: "s1",
            summary: "Write a file?",
            options: [ACPPermissionOption(id: "allow", name: "Allow")]
        )
        let permissionStarted = AsyncGate()
        let peer = ScriptedACPTransport(eventsAfterPrompt: [
            .state(sessionID: "s1", state: .running),
            .permissionRequest(request)
        ])
        let execution = ACPExecutionSession(
            transport: peer,
            workingDirectory: "/agent-side/project",
            permissionHandler: { _ in
                await permissionStarted.open()
                try? await Task.sleep(for: .seconds(60))
                return .selected("allow")
            }
        )

        let task = Task { try await execution.run(task: "Do it") }
        await permissionStarted.wait()
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected.
        }
        let cancelledSessions = await peer.cancelledSessions
        let permissionOutcomes = await peer.permissionOutcomes
        XCTAssertEqual(cancelledSessions, ["s1"])
        XCTAssertEqual(permissionOutcomes.count, 1)
        XCTAssertEqual(permissionOutcomes.first?.0, "permission-1")
        XCTAssertEqual(permissionOutcomes.first?.1, .cancelled)
    }

    func testConnectionFailureEscapesRun() async throws {
        let peer = ScriptedACPTransport(connectError: ACPClientError.disconnected)

        do {
            _ = try await ACPExecutionSession(
                transport: peer,
                workingDirectory: "/agent-side/project"
            ).run(task: "Investigate")
            XCTFail("Expected connection failure")
        } catch let error as ACPClientError {
            XCTAssertEqual(error.errorDescription, ACPClientError.disconnected.errorDescription)
        }
    }
}

private actor ScriptedACPTransport: ACPTransport {
    private let eventsAfterPrompt: [ACPEvent]
    private let promptStopReason: String
    private let connectError: Error?
    private var continuation: AsyncStream<ACPEvent>.Continuation?
    private(set) var createdWorkingDirectories: [String] = []
    private(set) var prompts: [(String, String)] = []
    private(set) var cancelledSessions: [String] = []
    private(set) var permissionOutcomes: [(String, ACPPermissionOutcome)] = []

    init(eventsAfterPrompt: [ACPEvent] = [], connectError: Error? = nil, promptStopReason: String = "end_turn") {
        self.eventsAfterPrompt = eventsAfterPrompt
        self.connectError = connectError
        self.promptStopReason = promptStopReason
    }

    func events() async -> AsyncStream<ACPEvent> {
        let pair = AsyncStream<ACPEvent>.makeStream()
        continuation = pair.continuation
        return pair.stream
    }

    func connect() async throws -> ACPAgentCapabilities {
        if let connectError { throw connectError }
        return ACPAgentCapabilities()
    }

    func createSession(workingDirectory: String, mcpServers: [ACPMCPServer]) async throws -> String {
        createdWorkingDirectories.append(workingDirectory)
        return "s1"
    }

    func sendPrompt(sessionID: String, prompt: String) async throws -> String {
        prompts.append((sessionID, prompt))
        for event in eventsAfterPrompt { continuation?.yield(event) }
        continuation?.yield(.completed(promptStopReason))
        return promptStopReason
    }

    func cancel(sessionID: String) async throws { cancelledSessions.append(sessionID) }

    func respondToPermission(requestID: String, outcome: ACPPermissionOutcome) async throws {
        permissionOutcomes.append((requestID, outcome))
    }

    func disconnect() async { continuation?.finish() }
}

private actor AsyncGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        opened = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }

    func wait() async {
        guard !opened else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}
