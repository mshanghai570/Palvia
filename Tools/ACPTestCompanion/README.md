# ACP test companion

A stateful ACP v1 WebSocket companion for Palvia device integration testing.
It performs initialize, session creation, streamed updates, an inbound permission request, final idle state, cancellation, and a deliberate JSON-RPC failure. It is not part of the iOS application.

```sh
bun Tools/ACPTestCompanion/server.js 18767
cloudflared tunnel --url http://127.0.0.1:18767
```

Configure Palvia with the printed URL after replacing `https://` with `wss://` and appending `/acp` if needed.

- Any ordinary task requests permission, then returns `delegated streamed output` after approval.
- A task containing `ACP_TEST_CANCEL` remains running until Palvia sends `session/cancel`.
- A task containing `ACP_TEST_FAILURE` returns a JSON-RPC error from `session/prompt`.
