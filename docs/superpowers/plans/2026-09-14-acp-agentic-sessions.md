# ACP Agentic Sessions Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make remote WebSocket ACP delegation consume authoritative streamed output, obtain permission decisions, and propagate cancellation through the existing ACP delegate tool.

**Architecture:** Keep `ToolDefinitions` and `FunctionCallRouter` as the existing seams. Add typed ACP wire events and a per-invocation `ACPExecutionSession` that drives a transport from initialization through the matching `running → idle` transition. Chat supplies live status and an approval continuation; headless callers cancel permission requests.

**Tech Stack:** Swift 5.9, Swift Concurrency, URLSession WebSocket, SwiftData, SwiftUI, XCTest.

**Spec:** `docs/superpowers/specs/2026-09-14-acp-agentic-sessions-design.md`

## Global Constraints

- Support `wss` WebSocket ACP protocol version 1 only; do not add stdio, HTTP ACP, MCP delegation, Palvia-tool delegation, or persisted/resumed ACP sessions.
- Preserve `acp_<agent>_<id>_delegate(task:)` and existing `ToolDefinitions` / `FunctionCallRouter` registration.
- `session/prompt` acknowledges acceptance only; final result is streamed assistant output after the session’s foreground state changes from `running` to `idle`.
- `session/cancel` is a JSON-RPC notification. Pending `session/request_permission` requests receive ACP’s `cancelled` outcome on cancellation or in headless execution.

---

### Task 1: Model ACP v1 events and responses

**Files:**
- Modify: `Palvia/Services/ACP/ACPTypes.swift`
- Modify: `Palvia/Services/ACP/ACPWebSocketTransport.swift`
- Test: `PalviaTests/ACPWebSocketTransportTests.swift`

**Interfaces:**
- Produces `ACPSessionUpdate`, `ACPPermissionRequest`, `ACPPermissionOutcome`, and `ACPEvent` cases carrying session IDs and structured text/state.
- Extends `ACPTransport` with `respondToPermission(requestID:outcome:)` and makes `cancel(sessionID:)` notification-based.

- [ ] **Step 1: Write failing decoding and wire-response tests**

```swift
func testAgentMessageChunkAndIdleStateBecomeStructuredEvents() async throws {
    let transport = ACPWebSocketTransport.testable()
    await transport.receiveTestMessage(#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"done"}}}}"#)
    await transport.receiveTestMessage(#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"state_update","state":"idle"}}}"#)
    XCTAssertEqual(await transport.nextEvent(), .messageChunk(sessionID: "s1", text: "done"))
    XCTAssertEqual(await transport.nextEvent(), .state(sessionID: "s1", state: .idle))
}

func testPermissionRequestGetsSelectedOutcomeResponse() async throws {
    // Inject inbound session/request_permission with id 9, respond allow-once,
    // and assert the outgoing JSON-RPC response is {id:9,result:{outcome:{outcome:"selected",optionId:"allow-once"}}}.
}
```

- [ ] **Step 2: Run the focused test and verify it fails because typed updates and permission responses do not exist**

Run: `xcodebuild -project Palvia.xcodeproj -scheme Palvia -destination 'platform=iOS Simulator,name=iPhone 16' -only-testing:PalviaTests/ACPWebSocketTransportTests test`

- [ ] **Step 3: Implement the smallest typed wire layer**

Decode only `agent_message_chunk`, `tool_call`, `tool_call_update`, and `state_update`; preserve unknown updates as display-only progress. Route inbound agent requests before matching pending outbound response IDs. Send JSON-RPC response envelopes for permission outcomes, emit `session/cancel` without an ID, and require `wss` in production initialization.

- [ ] **Step 4: Run focused tests and verify they pass**

Run the Step 2 command. Expected: all ACP transport tests pass.

- [ ] **Step 5: Commit**

Skip if the workspace is still not a Git repository; otherwise commit with `feat: model ACP session events`.

### Task 2: Add a cancellable ACP execution coordinator

**Files:**
- Create: `Palvia/Services/ACP/ACPExecutionSession.swift`
- Modify: `Palvia/Services/ACP/ACPTypes.swift`
- Test: `PalviaTests/ACPExecutionSessionTests.swift`

**Interfaces:**
- Consumes `any ACPTransport`, event callback, and async permission callback.
- Produces `func run(task: String) async throws -> String`.

- [ ] **Step 1: Write failing coordinator tests using a controllable `ACPTransport` test peer**

```swift
func testRunReturnsStreamedOutputAfterRunningThenIdle() async throws {
    let peer = ScriptedACPTransport(events: [
        .state(sessionID: "s1", state: .running),
        .messageChunk(sessionID: "s1", text: "delegated output"),
        .state(sessionID: "s1", state: .idle)
    ])
    let result = try await ACPExecutionSession(transport: peer).run(task: "Investigate")
    XCTAssertEqual(result, "delegated output")
}

func testRunRepliesToPermissionBeforeCompleting() async throws { /* assert selected option ID */ }
func testCancellingRunSendsCancelAndCancelsPendingPermission() async throws { /* assert notification + outcome */ }
func testConnectionFailureEscapesRun() async throws { /* assert original error */ }
```

- [ ] **Step 2: Run and verify RED**

Run: `xcodebuild -project Palvia.xcodeproj -scheme Palvia -destination 'platform=iOS Simulator,name=iPhone 16' -only-testing:PalviaTests/ACPExecutionSessionTests test`

- [ ] **Step 3: Implement `ACPExecutionSession`**

Subscribe before `connect`, create the session, await prompt acceptance, project only its session events, append assistant chunks, and complete only after `running` then `idle`. Wrap the run in `withTaskCancellationHandler`; after session creation send cancel, answer pending permission requests with `.cancelled`, and always disconnect. Forward tool/progress events and await the injected approval callback for permission choices.

- [ ] **Step 4: Run focused tests and verify GREEN**

Run the Step 2 command. Expected: completion, permission, cancellation, and error cases pass.

- [ ] **Step 5: Commit**

Skip if no Git repository; otherwise commit with `feat: coordinate ACP delegated sessions`.

### Task 3: Connect ACP sessions to the existing tool runtime

**Files:**
- Modify: `Palvia/Services/ACP/ACPService.swift`
- Modify: `Palvia/Services/FunctionCall/FunctionCallRouter.swift`
- Test: `PalviaTests/ACPServiceTests.swift`

**Interfaces:**
- `ACPService.invoke` accepts optional ACP event and approval callbacks while retaining alias/task arguments.
- `FunctionCallRouter` exposes `acpEventCallback` and `acpPermissionCallback` properties.

- [ ] **Step 1: Write failing integration tests**

```swift
func testInvokeReturnsCompletedStreamedTextNotPromptAcknowledgement() async throws {
    let service = ACPService(modelContext: context, transportFactory: { _, _ in scriptedPeer })
    let result = try await service.invoke(alias: alias, arguments: ["task": "Fix it"], for: agent)
    XCTAssertEqual(result.text, "completed delegated answer")
}

func testHeadlessInvocationCancelsPermissionRequest() async throws { /* assert cancelled outcome */ }
```

- [ ] **Step 2: Run and verify RED**

Run: `xcodebuild -project Palvia.xcodeproj -scheme Palvia -destination 'platform=iOS Simulator,name=iPhone 16' -only-testing:PalviaTests/ACPServiceTests test`

- [ ] **Step 3: Implement factory injection and callback forwarding**

Add a default WebSocket transport factory for production and an injectable factory for tests. Replace direct connect/new/prompt calls with `ACPExecutionSession.run`; keep status persistence and `ToolCallResult` behavior. `FunctionCallRouter` passes callbacks only for ACP aliases, leaving all other tool paths untouched.

- [ ] **Step 4: Run focused tests and verify GREEN**

Run the Step 2 command. Expected: the normal delegate alias returns streamed text and headless permission requests are cancelled.

- [ ] **Step 5: Commit**

Skip if no Git repository; otherwise commit with `feat: route ACP streams through tool execution`.

### Task 4: Surface foreground progress and permission decisions in chat

**Files:**
- Modify: `Palvia/ViewModels/ChatViewModel.swift`
- Modify: `Palvia/Views/Chat/ChatView.swift`
- Modify: `Palvia/Views/Chat/ChatView.swift` status rendering near `tool:generate_video`
- Test: `PalviaTests/ChatViewModelACPTests.swift`

**Interfaces:**
- `ChatViewModel` publishes an ACP status string and an identifiable pending permission request.
- `resolveACPPermission(optionID:)` and `cancelACPPermission()` resume the awaiting callback exactly once.

- [ ] **Step 1: Write failing ViewModel tests**

```swift
func testPermissionResolutionResumesPendingACPDecision() async throws {
    let vm = makeViewModel()
    let decision = Task { await vm.requestACPPermission(.fixture) }
    await eventually { vm.pendingACPPermission != nil }
    vm.resolveACPPermission(optionID: "allow-once")
    XCTAssertEqual(await decision.value, .selected("allow-once"))
}

func testCancellingPendingPermissionReturnsCancelled() async throws { /* assert .cancelled */ }
```

- [ ] **Step 2: Run and verify RED**

Run: `xcodebuild -project Palvia.xcodeproj -scheme Palvia -destination 'platform=iOS Simulator,name=iPhone 16' -only-testing:PalviaTests/ChatViewModelACPTests test`

- [ ] **Step 3: Implement the smallest foreground UI**

Attach router callbacks where chat currently attaches video progress. Store a short ACP status in the existing silent-status model. Add a `ChatView` alert bound to the pending request; render one button per remote option plus Cancel. Resolve the continuation on every button, cancellation, and view disappearance. Do not expose remote commands or tool contents beyond the supplied ACP permission summary.

- [ ] **Step 4: Run focused tests and verify GREEN**

Run the Step 2 command. Expected: exactly-once allow/cancel resolution passes.

- [ ] **Step 5: Commit**

Skip if no Git repository; otherwise commit with `feat: surface ACP progress and approvals`.

### Task 5: Run regression verification

**Files:**
- Test: `PalviaTests/ACPFoundationTests.swift`
- Test: `PalviaTests/MCPFoundationTests.swift`

- [ ] **Step 1: Run ACP-focused tests**

Run: `xcodebuild -project Palvia.xcodeproj -scheme Palvia -destination 'platform=iOS Simulator,name=iPhone 16' -only-testing:PalviaTests/ACPWebSocketTransportTests -only-testing:PalviaTests/ACPExecutionSessionTests -only-testing:PalviaTests/ACPServiceTests -only-testing:PalviaTests/ChatViewModelACPTests -only-testing:PalviaTests/ACPFoundationTests test`

Expected: all focused ACP tests pass.

- [ ] **Step 2: Build the application target**

Run: `xcodebuild -project Palvia.xcodeproj -scheme Palvia -configuration Debug -destination 'generic/platform=iOS' -derivedDataPath /private/tmp/palvia-acp-build CODE_SIGNING_ALLOWED=NO build`

Expected: `BUILD SUCCEEDED`.

- [ ] **Step 3: Run the existing MCP/ACP foundation tests**

Run: `xcodebuild -project Palvia.xcodeproj -scheme Palvia -destination 'platform=iOS Simulator,name=iPhone 16' -only-testing:PalviaTests/MCPFoundationTests -only-testing:PalviaTests/ACPFoundationTests test`

Expected: existing external-capability policy tests remain green.
