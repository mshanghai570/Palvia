# ACP Agentic Sessions Design

## Goal

Make a configured remote ACP WebSocket agent behave as a cancellable delegated agent: Palvia receives its streamed status and final output, handles its permission requests, and returns the completed output through the existing `acp_<agent>_<id>_delegate` tool.

## Scope

This design preserves `ToolDefinitions.tools(for:)` and `FunctionCallRouter` as the existing registration and execution seams. It covers remote WebSocket ACP only. It does not add MCP or Palvia tool delegation to an ACP agent, local stdio transport, HTTP ACP transport, agent discovery, or durable cross-launch session resume.

## Current constraints

- `ACPWebSocketTransport` already manages a `URLSessionWebSocketTask`, JSON-RPC response correlation, and an event stream.
- `ACPService.invoke` currently opens a transport, creates a session, invokes `session/prompt`, and returns the direct RPC result as JSON text.
- `ACPEvent` has progress, tool activity, permission-request, completion, cancellation, and failure cases, but production code does not consume them.
- Palvia has no generic runtime approval broker. Its existing permission controls are static agent-tool policy, not an interactive approval channel.
- The app must only use remote WebSocket ACP in this change. `wss` is required for production configuration.

## Architecture

### ACP transport

`ACPWebSocketTransport` remains the protocol adapter. It will decode ACP v1 `session/update` notifications into structured events scoped to a session and handle inbound `session/request_permission` JSON-RPC requests by returning a correlated response. The direct response to `session/prompt` acknowledges prompt acceptance; it is not completed delegated output. A foreground turn completes only after the matching session has entered `running` and later receives a matching `state_update` with `idle`. The transport continues to correlate JSON-RPC responses and report server and socket failures.

### ACP execution session

A new `ACPExecutionSession` owns one transport for one delegated task. It starts event consumption before creating the remote session, records the remote session ID, forwards progress and tool activity to a callback, waits for the matching foreground turn to enter `running` and return to `idle`, and accumulates streamed assistant-message chunks as authoritative output. It sends the `session/cancel` notification when its Swift task is cancelled, answers any pending permission request with ACP's `cancelled` outcome, then disconnects the transport in all exit paths.

The coordinator does not persist `ACPExternalSession`. The existing type has no usage and a persisted session alone cannot safely resume a live WebSocket event stream after app suspension or launch. It remains a future persistence model once reconnect/resume semantics are implemented and tested.

### Approval

`ACPExecutionSession` forwards each permission request to an approval callback that returns one of the remote agent's offered option IDs or an ACP cancellation outcome. The foreground chat flow supplies that callback and presents a bounded ACP permission prompt. Headless contexts, including cron and Palvia sub-agent execution, return a cancellation outcome. The coordinator sends the correlated JSON-RPC response before continuing the remote session.

### Existing Palvia tool flow

`ACPService.invoke` will create an execution session and return its final streamed output as `ToolCallResult`. `FunctionCallRouter` retains the current alias dispatch and gains an ACP event/approval callback property. `ChatViewModel` attaches the callback in the same place it attaches `videoProgressCallback`; it shows live ACP status and waits for a user permission response. The LLM tool name and schema remain unchanged.

## Data flow

1. The LLM emits `acp_<agent>_<id>_delegate(task:)`.
2. `FunctionCallRouter` calls `ACPService.invoke` and supplies its event/approval callbacks.
3. `ACPExecutionSession` connects, initializes, subscribes to events, creates a remote session, and sends the task prompt.
4. Session updates become Palvia progress/output/tool-activity events. Permission requests await a foreground decision or receive a headless cancellation response.
5. After the matching foreground turn changes from `running` to `idle`, its accumulated delegated output becomes the normal tool-result message.
6. A transport/server failure becomes the existing normal tool error. Swift cancellation sends `session/cancel`, returns cancellation, and disconnects.

## Error handling

- Invalid endpoint, handshake, socket, JSON-RPC server, and malformed-message failures mark the configuration as error and reach the existing tool error path.
- A remote permission request without an available interactive handler receives ACP's cancellation outcome.
- A prompt acknowledgement with no subsequent matching `running → idle` state transition is not presented as a final answer; the execution session waits for the terminal state update or fails on connection loss/cancellation.
- Cancellation always attempts remote cancellation after a session is created, then releases socket resources.

## Verification

Tests will use a controllable ACP transport/test peer to exercise: initialize, session creation, prompt acknowledgement, session-update streaming and completed output; permission request and response; cancellation; and failures. Tests must demonstrate that the final `ToolCallResult` contains the completed streamed output instead of the serialized prompt RPC result.
