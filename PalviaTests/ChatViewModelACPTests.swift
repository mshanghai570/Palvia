import XCTest
import SwiftData
@testable import Palvia

@MainActor
final class ChatViewModelACPTests: XCTestCase {
    private var container: ModelContainer!
    private var context: ModelContext!
    private var session: Session!
    private var viewModel: ChatViewModel!

    override func setUp() {
        super.setUp()
        let schema = Schema([
            Agent.self, AgentConfig.self, Session.self, Message.self, LLMProvider.self,
            CodeSnippet.self, CronJob.self, Skill.self, InstalledSkill.self,
            SessionEmbedding.self, ACPAgentConfiguration.self
        ])
        container = try! ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        context = ModelContext(container)
        let agent = Agent(name: "Lead")
        session = Session(title: "Chat")
        session.agent = agent
        context.insert(agent)
        context.insert(session)
        try! context.save()
        viewModel = ChatViewModel(session: session, modelContext: context)
    }

    override func tearDown() {
        viewModel?.cancelACPPermission()
        viewModel = nil
        session = nil
        context = nil
        container = nil
        super.tearDown()
    }

    func testPermissionResolutionResumesPendingACPDecisionExactlyOnce() async {
        let request = permissionRequest()
        let decision = Task { await self.viewModel.requestACPPermission(request) }

        await waitForPendingPermission()
        XCTAssertEqual(viewModel.pendingACPPermission?.request, request)

        viewModel.resolveACPPermission(optionID: "allow-once")
        viewModel.resolveACPPermission(optionID: "allow-always")

        let decisionValue = await decision.value
        XCTAssertEqual(decisionValue, .selected("allow-once"))
        XCTAssertNil(viewModel.pendingACPPermission)
    }

    func testCancellingPendingPermissionReturnsCancelled() async {
        let decision = Task { await self.viewModel.requestACPPermission(self.permissionRequest()) }

        await waitForPendingPermission()
        viewModel.cancelACPPermission()

        let decisionValue = await decision.value
        XCTAssertEqual(decisionValue, .cancelled)
        XCTAssertNil(viewModel.pendingACPPermission)
    }

    func testACPEventUpdatesSilentStatus() {
        viewModel.handleACPEvent(.progress("Preparing delegated work"))
        XCTAssertEqual(viewModel.silentStatus, "acp:Preparing delegated work")

        viewModel.handleACPEvent(.toolActivity("Searching files"))
        XCTAssertEqual(viewModel.silentStatus, "acp:Searching files")
    }

    private func permissionRequest() -> ACPPermissionRequest {
        ACPPermissionRequest(
            id: "request-1",
            sessionID: "session-1",
            summary: "Allow the remote agent to write a file?",
            options: [
                ACPPermissionOption(id: "allow-once", name: "Allow once"),
                ACPPermissionOption(id: "allow-always", name: "Always allow")
            ]
        )
    }

    private func waitForPendingPermission() async {
        for _ in 0..<100 {
            if viewModel.pendingACPPermission != nil { return }
            await Task.yield()
        }
        XCTFail("Timed out waiting for an ACP permission request")
    }
}
