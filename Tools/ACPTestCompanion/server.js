#!/usr/bin/env bun
// A stateful ACP v1 WebSocket companion for device integration tests.
// It intentionally implements the production protocol sequence, not a
// transport mock. Use a trusted tunnel to expose its local ws:// listener as wss://.
const port = Number(process.env.PORT || process.argv[2] || 18767);

function send(socket, message) {
  socket.send(JSON.stringify(message));
}

Bun.serve({
  hostname: "127.0.0.1",
  port,
  fetch(request, server) {
    if (server.upgrade(request, { data: { sessionID: null } })) return;
    return new Response("ACP test companion", { status: 426 });
  },
  websocket: {
    message(socket, raw) {
      const message = JSON.parse(String(raw));
      const params = message.params ?? {};
      if (message.method === "initialize") {
        return send(socket, { jsonrpc: "2.0", id: message.id, result: {
          protocolVersion: 1,
          agentCapabilities: { sessionCancel: true, permissionRequests: true, toolUpdates: true }
        }});
      }
      if (message.method === "session/new") {
        socket.data.sessionID = crypto.randomUUID();
        return send(socket, { jsonrpc: "2.0", id: message.id, result: { sessionId: socket.data.sessionID } });
      }
      if (message.method === "session/prompt") {
        const task = params.prompt?.map(part => part.text ?? "").join("") ?? "";
        if (task.includes("ACP_TEST_FAILURE")) {
          return send(socket, { jsonrpc: "2.0", id: message.id, error: { code: -32001, message: "intentional ACP test failure" } });
        }
        send(socket, { jsonrpc: "2.0", id: message.id, result: {} });
        send(socket, { jsonrpc: "2.0", method: "session/update", params: { sessionId: socket.data.sessionID, update: { sessionUpdate: "state_update", state: "running" } }});
        if (!task.includes("ACP_TEST_CANCEL")) {
          send(socket, { jsonrpc: "2.0", id: `permission-${socket.data.sessionID}`, method: "session/request_permission", params: {
            sessionId: socket.data.sessionID,
            toolCall: { title: "Write ACP test result", kind: "edit", rawInput: { path: "result.txt" } },
            options: [{ optionId: "allow-once", name: "Allow once" }, { optionId: "reject", name: "Reject" }]
          }});
        }
        return;
      }
      if (message.method === "session/cancel") {
        return send(socket, { jsonrpc: "2.0", method: "session/update", params: { sessionId: socket.data.sessionID, update: { sessionUpdate: "state_update", state: "idle" } }});
      }
      if (typeof message.id === "string" && message.id.startsWith("permission-") && message.result?.outcome?.outcome === "selected") {
        send(socket, { jsonrpc: "2.0", method: "session/update", params: { sessionId: socket.data.sessionID, update: { sessionUpdate: "tool_call", title: "Write ACP test result" } }});
        send(socket, { jsonrpc: "2.0", method: "session/update", params: { sessionId: socket.data.sessionID, update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "delegated streamed output" } } }});
        send(socket, { jsonrpc: "2.0", method: "session/update", params: { sessionId: socket.data.sessionID, update: { sessionUpdate: "state_update", state: "idle" } }});
      }
    }
  }
});
console.log(`ACP companion listening on ws://127.0.0.1:${port}`);
