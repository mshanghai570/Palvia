# Palvia MCP/ACP Handoff

## Current objective

Keep MCP and ACP as separate external-capability layers behind Palvia's existing tool and sub-agent boundaries.

Two workstreams are landed and compiling:

1. **MCP → JavaScript bridge (done).** Native MCP is exposed to snippets through the existing `AppleEcosystemBridge` as `mcp.list()` / `mcp.call(alias, args)`. No second MCP client was written.
2. **ACP protocol correctness (done).** The ACP client now matches the stable v1 wire protocol instead of an invented shape: real capability nesting, normative `stopReason` completion, and capability-gated optional lifecycle operations.

The next real work is not more protocol correction — it is deciding whether product wants persistent ACP sessions, and giving `session/new` a real agent-side `cwd`.

## Architecture established

The normal agent-tool construction point is `ToolDefinitions.tools(for:)`; the single execution gate is `FunctionCallRouter.execute`. MCP routes through `MCPService`/`MCPClient`. ACP routes through `ACPService`/`ACPExecutionSession`/`ACPTransport`. No duplicate protocol implementation or chat execution loop should be introduced.

### MCP and JavaScript bridge

- `Models/MCPServer.swift` stores non-secret remote MCP configuration, discovery metadata, server state, tool allowlists, and a Keychain credential reference.
- `Services/MCP/MCPClient.swift` is the real Streamable HTTP JSON-RPC MCP client. It initializes sessions, sends `notifications/initialized`, lists tools, calls tools, carries `Mcp-Session-Id`, accepts both JSON and SSE response envelopes, and keeps credentials native-only.
- `Services/MCP/MCPService.swift` performs discovery, alias resolution, server/tool/agent authorization, and invocation.
- `Services/CodeExecution/AppleEcosystemBridge.swift` exposes `mcp.list()` and `mcp.call(alias, args)` as a thin JavaScript facade. It receives an authorized inventory and invoker closure from `CodeExecutionTools`; it does not implement MCP.
- `CodeExecutionTools` snapshots the authorized MCP tool definitions for an execution and invokes the existing `MCPService`. Nested `snippets.invoke` executions inherit the bridge context.
- MCP server credentials, endpoints, sessions, and client state never enter JavaScript.
- `Agent.mcpToolPermissionsRaw` and the existing server/tool enablement checks remain authoritative. No new permission category was added.

### iOS MCP transport decision

iOS cannot spawn an arbitrary configured `codex`, `node`, or other stdio process from the app sandbox. Palvia therefore supports remote HTTPS Streamable HTTP MCP today; stdio and legacy SSE remain represented but unsupported rather than faked. This is a deliberate product/platform boundary, not an MCP protocol claim.

## ACP protocol audit and implementation

Authoritative sources checked on 2026-09-14:

- ACP overview: https://agentclientprotocol.com/protocol/v1/overview
- Initialization/capabilities: https://agentclientprotocol.com/protocol/v1/initialization
- Transports: https://agentclientprotocol.com/protocol/v1/transports
- Session setup/lifecycle: https://agentclientprotocol.com/protocol/v1/session-setup
- Prompt turns: https://agentclientprotocol.com/protocol/v1/prompt-turn
- Tool calls/permissions: https://agentclientprotocol.com/protocol/v1/tool-calls
- Content: https://agentclientprotocol.com/protocol/v1/content
- Session config options: https://agentclientprotocol.com/protocol/v1/session-config-options
- Session list/delete: https://agentclientprotocol.com/protocol/v1/session-list and `/session-delete`
- Authentication: https://agentclientprotocol.com/protocol/v1/authentication
- Official v1 metadata/schema: https://raw.githubusercontent.com/agentclientprotocol/agent-client-protocol/main/schema/v1/meta.json and `/schema.json`
- Official updates/RFD status: https://agentclientprotocol.com/updates and https://agentclientprotocol.com/rfds/updates

### What ACP actually supports

- **Transports:** stable ACP v1 defines stdio and permits custom transports. Streamable HTTP is a draft remote-transport proposal; its WebSocket upgrade is also draft. ACP's stable docs do not make Palvia's WebSocket endpoint an inherent ACP requirement. Palvia's remote WebSocket-only choice is deliberate for iOS/companion deployment.
- **Baseline lifecycle:** `initialize`, `session/new`, `session/prompt`, `session/cancel`, and `session/update` are baseline. Optional stable lifecycle includes `session/load` (`loadSession`), `session/resume`, `session/list`, `session/delete`, `session/close`, and `additionalDirectories`, each gated by the corresponding negotiated capability.
- **Negotiation:** clients send protocol version, `clientInfo`, and `clientCapabilities`; agents return the selected version, `agentInfo`, `agentCapabilities`, and `authMethods`. Agent prompt capabilities include image/audio/resource/embedded-context support. Agent MCP capabilities separately advertise HTTP/SSE MCP transport support. Session config options supersede older session modes and can select models, modes, reasoning levels, and other values.
- **MCP:** clients MAY include MCP server declarations in `session/new`, `session/load`, and `session/resume`. Stdio is required for agents; HTTP and deprecated SSE are optional and capability-gated. Palvia sends an empty MCP list intentionally because external agents must not inherit Palvia's MCP credentials or tools without a separate product policy.
- **Events:** standard `session/update` includes agent message chunks, agent thought chunks, tool calls and updates, plans, usage updates, current-mode updates, config-option updates, session-info updates, and content/tool locations. Message IDs are optional in v1 and useful for grouping chunks. Palvia now preserves the standard event categories as structured events and forwards them to the existing foreground status callback.
- **Permissions:** `session/request_permission` is an agent-to-client JSON-RPC request. The client must return a selected option or `cancelled`; option kinds include allow/reject once/always. ACP also now stabilizes `elicitation/create` for form and URL modes, but Palvia has no safe general elicitation UI yet and therefore does not advertise or implement it.
- **Cancellation:** `session/cancel` is the prompt-turn cancellation mechanism and pending permission requests must receive `cancelled`. Stable protocol-level `$/cancel_request` can cancel an outstanding JSON-RPC request by ID; Palvia currently uses method-specific session cancellation because the transport contract does not yet expose generic request IDs.
- **Persistence/resumption:** sessions belong to the agent and can outlive a connection. `session/load` replays history; `session/resume` reconnects without replay and is capability-gated. v1 does not guarantee event replay/resumability after disconnect; reconnect/retry is implementation responsibility. Palvia's one-shot delegation currently does not persist or expose external sessions, deliberately avoiding unsafe reconnect semantics.

### Protocol corrections made

- `ACPWebSocketTransport` now parses the actual ACP capability nesting (`promptCapabilities`, `mcpCapabilities`, `sessionCapabilities`, `auth.logout`, `loadSession`) instead of invented `sessionResume`, `sessionCancel`, `permissionRequests`, and `toolUpdates` fields. The two bogus `supportsPermissionRequests` / `supportsToolUpdates` flags were deleted outright, since ACP defines neither as a negotiable agent capability.
- It validates the selected ACP protocol version and preserves agent identity/auth-method metadata.
- It returns the normative `session/prompt.result.stopReason` to the execution session. `ACPExecutionSession` uses that response as the authoritative turn completion signal; `state_update` remains only a compatibility/advisory event and is no longer required for completion.
- It decodes standard update variants for thoughts, plans, usage, modes, config options, and session info, in addition to messages/tools.
- It exposes transport operations for `session/load`, `session/resume`, `session/list`, `session/delete`, `session/close`, and `logout` **gated on the capability the agent actually advertised** in `initialize`. ACP requires the client to verify the corresponding capability before calling each of these; the transport now throws `ACPClientError.unsupportedCapability(...)` naming the missing capability instead of sending an unsupported request. `ACPTransport` keeps default implementations that throw, so a transport without the feature fails closed.
- `session/load` and `session/resume` now require an absolute `cwd`, and only forward `additionalDirectories` when the agent advertises `sessionCapabilities.additionalDirectories`. ACP requires absolute paths for every workspace root.
- `session/list` returns `ACPSessionListResult` with the opaque `nextCursor` rather than dropping it, and accepts a `cursor` for pagination. Clients must treat cursors as opaque and a missing `nextCursor` as the end of results.
- Permission option `kind` is retained for correct UI treatment.
- Palvia advertises **no** client capabilities in `initialize` (`fs`, `terminal`, `elicitation`, boolean session config options are all absent), which ACP defines as "unsupported". Agents must therefore not call `fs/*`, `terminal/*`, or `elicitation/create` against Palvia, and this matches Palvia's deliberate refusal to expose its filesystem or shell to external agents.

## Files changed in this session

MCP/JS bridge:

- `Palvia/Services/CodeExecution/AppleEcosystemBridge.swift` — `mcp.list()` / `mcp.call(alias, args)` in the JS preamble; authorized-inventory provider and native invoker closure on the execution context.
- `Palvia/Services/FunctionCall/CodeExecutionTools.swift` — supplies the MCP inventory and invoker from the existing `MCPService`; nested `snippets.invoke` inherits them.
- `Palvia/Services/Prompt/PromptBuilder.swift` — documents the JS MCP API to the model.
- `PalviaTests/SnippetCallBridgeTests.swift`, `PalviaTests/MCPFoundationTests.swift` — bridge contract, authorization, credentials-never-in-JS, nested inheritance, and JSON/SSE discovery response-format regression coverage.

ACP protocol correctness:

- `Palvia/Services/ACP/ACPTypes.swift` — real capability model; deleted fictitious `supportsPermissionRequests` / `supportsToolUpdates`; added `ACPSessionListResult` and `ACPClientError.unsupportedCapability`; default `ACPTransport` implementations that fail closed.
- `Palvia/Services/ACP/ACPWebSocketTransport.swift` — correct capability parsing, protocol-version validation, `stopReason` completion event ordering, standard `session/update` variants, capability-gated lifecycle methods, absolute-path validation, `cursor` / `nextCursor` pagination.
- `Palvia/Services/ACP/ACPExecutionSession.swift` — completion driven only by the ordered `.completed(stopReason)` event; permission and cancellation handling.
- `PalviaTests/ACPWebSocketTransportTests.swift`, `PalviaTests/ACPExecutionSessionTests.swift`, `PalviaTests/ACPServiceTests.swift`, `PalviaTests/ACPFoundationTests.swift`, `PalviaTests/ChatViewModelACPTests.swift` — updated test doubles and assertions.
- `PalviaTests/LLMProviderTests.swift` — one-line fix for a pre-existing compile error that blocked the whole test target.

ACP working directory:

- `Palvia/Models/ACPAgentConfiguration.swift` — new defaulted `workingDirectory` stored property, `init` parameter, and `hasValidWorkingDirectory`.
- `Palvia/Views/Settings/ACPAgentsView.swift` — working-directory field with inline validation; Save blocked on an invalid path; list row flags a missing root.
- `Palvia/Services/ACP/ACPService.swift` — validates the configured root before opening a transport and omits agents without a usable root from the tool inventory.

ACP files that changed again for the working directory: `ACPTypes.swift` (`ACPWorkspace`, `workspaceNotConfigured`, `invalidWorkspace`, `createSession(workingDirectory:)`), `ACPWebSocketTransport.swift`, `ACPExecutionSession.swift`, `ACPFoundationTests.swift`, `ACPServiceTests.swift`, `ACPExecutionSessionTests.swift`.

## Known gaps and unused surface

These are deliberate stopping points, not oversights — but they are the first things a new session should look at:

- **The gated lifecycle methods are unreachable from the app.** `ACPService` only calls `connect` → `createSession` → `sendPrompt` → `disconnect`. `session/load`, `resume`, `list`, `delete`, `close`, and `logout` are transport-level API with no caller, intentionally, until a persistent-session coordinator exists.
- **`agent.capabilities` is persisted but not used for pre-flight gating.** `ACPService.discover` stores the decoded capabilities and the UI reads them, yet every delegation reconnects and re-negotiates inside `ACPExecutionSession.run`. Nothing consults the stored snapshot before starting a turn.
- **`ACPSessionUpdate` is dead code.** The enum in `ACPTypes.swift` is declared and never referenced; `ACPEvent` carries the real stream. It survives from the original design doc and should be deleted or wired up.
- **`ACPAgentConfiguration.allowedMCPToolNamesRaw` / `allowedPalviaToolNamesRaw` are unused surface.** Nothing consumes them, and per the boundaries above nothing should yet — they imply a forwarding capability Palvia deliberately does not have.
- **`ACPSessionListResult` is `@unchecked Sendable` over `[[String: Any]]`.** Fine while nothing crosses an isolation boundary, but it should become a real `Codable` session-info type before a coordinator passes it around.
- **`state_update` is treated as advisory only.** Palvia reads it for foreground status, but completion comes from `stopReason`. If an agent emits `idle` and never answers `session/prompt`, the turn hangs until cancellation — worth a defensive timeout.

## Working directory (resolved)

The ACP session workspace is now a validated per-agent configuration value. There is no default.

- `ACPAgentConfiguration.workingDirectory: String = ""` is a stored, defaulted property (the default is required so SwiftData lightweight migration cannot fail — see `scripts/lint_swiftdata_migration.sh`, which passes).
- `ACPWorkspace` (in `ACPTypes.swift`) is the single validator. It trims surrounding whitespace, rejects empty/whitespace-only values (`workspaceNotConfigured`), rejects anything not beginning with `/`, and rejects control characters (`invalidWorkspace`). It deliberately does not resolve `..` or otherwise touch the agent's filesystem.
- `ACPTransport.createSession()` became `createSession(workingDirectory:)`; `ACPExecutionSession` takes a `workingDirectory` and validates it *before* opening a socket, so a misconfiguration surfaces as a configuration error rather than a transport failure.
- `ACPService.invoke` validates the configured root before creating a transport, and `toolDefinitions(for:)` no longer offers the model a tool for an agent whose workspace is unusable — previously the model could be handed a tool that always failed.
- `ACPAgentsView` gained a working-directory field with inline validation: Save is disabled on an invalid path, and blank is allowed but flagged as required-before-delegating. The list row shows the directory, or an orange "No working directory set".
- Discovery (`initialize`) intentionally still works without a working directory, because `initialize` opens no session.

Why no default: the path is resolved on the **agent's** host. A plausible-looking value such as `/workspace` is a real path on nobody's machine, and inventing one produced sessions the agent could not honour. An agent is therefore inert until a human supplies a real root — which is the correct failure mode, and it is visible in Settings.

**Migration note:** existing ACP agents migrate with an empty `workingDirectory`, so they stop being offered as delegation tools until someone sets the path. That is intended fail-closed behaviour, but it is a user-visible change and worth a release note.

## Deliberate Palvia product boundaries (not ACP requirements)

- Remote WebSocket configuration only; no local stdio process launcher on iOS.
- One-shot ACP delegation through `acp_<agent>_<id>_delegate(task)` rather than a user-visible persistent ACP session.
- No automatic forwarding of Palvia MCP servers, Palvia tools, or credentials to external agents.
- Headless permission requests are cancelled; foreground requests use the existing explicit UI callback.
- No terminal/filesystem client capability advertisement, because Palvia has not chosen to expose arbitrary external-agent file writes or shell execution through ACP.
- No elicitation advertisement until a privacy-safe form/URL interaction UI exists.

## Tests and validation

ACP tests cover streamed message output, normative `stopReason` completion, permissions and cancellation, structured update decoding, capability parsing, and transport request wiring. All modified ACP sources and tests pass `swiftc -parse`.

Verified on 2026-09-15 with Xcode 26.3 and the `Palvia` scheme:

```sh
# App target compiles.
xcodebuild -project Palvia.xcodeproj -scheme Palvia \
  -destination 'platform=iOS Simulator,id=85D0BAF7-7988-4127-BA28-591A04DD8ADB' \
  -derivedDataPath build/acp-derived CODE_SIGNING_ALLOWED=NO build

# Whole test bundle builds (includes every ACP test file).
xcodebuild -project Palvia.xcodeproj -scheme Palvia \
  -destination 'platform=iOS Simulator,id=85D0BAF7-7988-4127-BA28-591A04DD8ADB' \
  -derivedDataPath build/acp-derived CODE_SIGNING_ALLOWED=NO build-for-testing
```

The app build and simulator test-bundle build report success. The latest verification used `build/mcp-final-derived` for the app and `build/mcp-final-tests` for the test bundle because the shared DerivedData cache is very slow on this machine.

**Simulator test execution is currently blocked by the environment, not by the code.** The previous simulator UUID no longer exists. Using the current iPhone 17 simulator (`087C951B-5BAC-4057-A65A-3277D10CB192`) reached launch but failed after 205 seconds with `NSMachErrorDomain -308` / `Mach error -308 (ipc/mig) server died`. The app and test bundle compile successfully; only runtime test execution remains blocked by CoreSimulator.

To keep verification honest without the simulator, the transport's protocol logic was exercised directly on macOS by compiling `ACPTypes.swift` and `ACPWebSocketTransport.swift` with a throwaway harness (no iOS types are involved, so this is a faithful check of these code paths):

```sh
cd /tmp/acpverify && xcrun swiftc -O -o acpverify main.swift \
  Palvia/Services/ACP/ACPTypes.swift Palvia/Services/ACP/ACPWebSocketTransport.swift && ./acpverify
```

That harness passed 48/48 checks. The coverage is: every capability-gated method refuses with an `unsupportedCapability` error before negotiation; relative workspace roots are rejected; every advertised capability parses from the real ACP `initialize` shape (including `false` values staying false and absent capabilities staying false); a negotiated capability unlocks its call; `cursor` is forwarded to `session/list` and `nextCursor` is surfaced; `additionalDirectories` is forwarded only when advertised; `session/new` carries the configured root trimmed but otherwise verbatim; and an undeclared capability stays refused after negotiation. Two checks are source-level guards that fail if `/workspace` or a default `cwd` is ever reintroduced into the transport.

The XCTest equivalents of these assertions still need to be added to `PalviaTests/` and run once the simulator can launch apps again.

One unrelated fix was needed to make the test target build at all: `PalviaTests/LLMProviderTests.swift` called `LLMProvider(endpoint:)` without the now-required `name:` argument. That was a pre-existing compile error in the test bundle, not an ACP defect.

## Immediate next steps

Ordered by what unblocks the most:

1. **Restore simulator test execution.** Reboot the machine, or `xcrun simctl erase 85D0BAF7-7988-4127-BA28-591A04DD8ADB`, then run the focused ACP tests. Until this works, nothing in `PalviaTests/` can be trusted, and the macOS harness is the only verification available.
2. **Port the macOS harness assertions into `PalviaTests/`** so capability gating, absolute-path rejection, workspace validation, and cursor propagation are covered in CI rather than by a throwaway script in `/tmp`. `PalviaTests/ACPServiceTests.swift` and `ACPExecutionSessionTests.swift` already carry the XCTest versions of the workspace assertions (written, compiling, not yet executed — see next step).
3. **Execute the ACP test classes** (`ACPFoundationTests`, `ACPWebSocketTransportTests`, `ACPExecutionSessionTests`, `ACPServiceTests`, `ChatViewModelACPTests`) once the simulator can launch apps. The new workspace tests are unverified at runtime; only their compilation and the native harness are confirmed.
4. **Delete `ACPSessionUpdate`** and decide the fate of the unused `ACPAgentConfiguration` allowlist fields.
5. **If product wants persistent ACP conversations**, add a durable external-session coordinator that consumes the now-gated load/resume/list/delete/close operations and handles reconnect loss explicitly. This is a product decision first, an engineering task second — v1 gives no reconnect guarantees.
6. **If product wants richer interoperability**, implement client filesystem/terminal and elicitation capabilities as separate reviewed features with explicit authorization and UI, then advertise them in `clientCapabilities`.
7. **Keep ACP MCP declaration forwarding separate** from Palvia's native MCP JS bridge; it needs a deliberate credential/proxy policy, not implicit inheritance.

## MCP discovery response-format fix (2026-09-18)

The screenshot error (`The data couldn’t be read because it isn’t in the correct format`) was caused by `MCPClient` advertising `text/event-stream` in `Accept` but always decoding the raw response as one JSON document. Streamable HTTP MCP servers are allowed to return either a JSON-RPC response or an SSE stream; GitHub's endpoint can use the latter. The raw `data:` framing therefore reached `JSONDecoder` and produced the generic Swift decoding error.

`MCPClient` now:

- Detects `Content-Type: text/event-stream` (and a `data:`-prefixed body as a fallback).
- Parses CRLF, LF, and CR SSE framing, ignores comments and unrelated notification events, and selects the JSON-RPC response matching the outstanding request ID.
- Continues to decode ordinary `application/json` responses unchanged.
- Converts unexpected JSON/schema payloads into a safe, user-readable `MCPClientError.decoding` message rather than leaking raw decoder text or response bodies.

Added JSON discovery, CRLF SSE discovery with an unrelated event, malformed response, and response-format diagnostic coverage to `PalviaTests/MCPFoundationTests.swift`. The existing `scripts/check_mcp_discovery.swift` fixture exercises both JSON and SSE paths and the complete JSON Schema round trip.The final app build now succeeds for generic iOS after moving the client diagnostic accessor outside the `do` scope in `MCPService` (artifact: `build/mcp-final-derived/Build/Products/Debug-iphoneos/Palvia.app`).
 The full simulator test bundle also builds successfully after changing async assertions to await into local values before passing them to XCTest. Source parsing passed and the authentication harness remains green; simulator test execution is still not run.

This does not change authentication: a genuine HTTP 401 remains an authentication failure, and no token or response body is included in the format error. The MCP server settings screen now shows a temporary `Last response` diagnostic such as `JSON (application/json)` or `SSE (text/event-stream)` after a discovery attempt; it is transport metadata only and never displays headers, credentials, or response bodies.

## IPA packaging/install diagnosis (2026-09-18)

The previous IPA was not installable because it was genuinely unsigned, not because the ZIP layout was wrong:

- Path: `build/Palvia-mcp-final-unsigned.ipa`
- Size: 7,834,271 bytes
- SHA-256: `04c57206295b8beb315335d0029738b26bf2cae6767592cefb80fc6decebe700`
- ZIP integrity: passed
- App code signature: absent (`code object is not signed at all`)
- Embedded provisioning profiles: none
- Bundle contains the app extensions, but they are unsigned as well.

A local Apple Development signing identity exists (`Apple Development: mshingara13@icloud.com (28W669PVLP)`), but there are no local provisioning profiles for `com.iclaw.app`, `com.iclaw.app.widgets`, or `com.iclaw.app.share`. A signed archive attempt therefore failed before compilation with Xcode's `No profiles ... found` errors. This environment cannot produce a device-installable IPA until those three profiles are available or Xcode is allowed to create/download them with the Apple Developer account.

To produce the installable artifact on a machine/account with access to the profiles, use Xcode signing or rerun the archive with provisioning updates enabled:

```sh
xcodebuild archive -project Palvia.xcodeproj -scheme Palvia \
  -destination 'generic/platform=iOS' \
  -archivePath build/Palvia-signed.xcarchive \
  CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=YES \
  CODE_SIGN_STYLE=Automatic CODE_SIGN_IDENTITY='Apple Development' \
  DEVELOPMENT_TEAM=28W669PVLP -allowProvisioningUpdates

xcodebuild -exportArchive -archivePath build/Palvia-signed.xcarchive \
  -exportPath build/Palvia-signed-export \
  -exportOptionsPlist /path/to/exportOptions.plist
```

The export options must match the intended distribution: `development` for a registered test device, `ad-hoc` for an ad-hoc profile, or `app-store` for TestFlight/App Store. Do not distribute the unsigned IPA; it can only be used as an intermediate payload for a separate signing tool.

## MCP authentication follow-up (2026-09-18)

User still receives HTTP 401 after entering a token. Two confirmed editor bugs were corrected:

- Discover Tools now persists current endpoint and token entries before loading the Keychain credential and connecting.
- Saving an empty token field preserves the stored secret; it previously deleted it when reopening and saving an existing server.

Token input disables autocorrection and capitalization. Surrounding whitespace is trimmed. HTTP 401 diagnostics distinguish whether the client supplied a Bearer token and never include the token or HTTP response body. Notification responses now use the same HTTP status handling as requests.

`scripts/check_mcp_auth.swift` compiles alongside the production MCPClient on macOS and uses URLProtocol interception, with no real credentials or network. Five checks passed: nil token, whitespace-only token, trimmed supplied token, initialized-notification 401, and 403 preservation. Checks assert the Authorization header and secret-free error descriptions. Its placeholder MCPTool only satisfies the unrelated tools/list type; this harness does not test tool decoding, SwiftUI interactions, or Keychain storage.

The user's token type/validity and live GitHub discovery remain unverified. Do not infer that a 401 proves a bad token or that this fix guarantees successful discovery. The client now accepts JSON and SSE response envelopes, but live GitHub behavior still needs verification with a real server response.

Unsigned release archive succeeded. Artifact: `build/release/Palvia-1.0.2-mcp-auth-unsigned.ipa`. ZIP integrity passed; app executable is arm64; codesign confirms no signature. SHA-256: `bf48a995c2e45fcaec1a27e8466f87e75f95d558217ed34dc9de72b6d5278a9c`. Archive log: `build/mcp-auth-archive.log`.
