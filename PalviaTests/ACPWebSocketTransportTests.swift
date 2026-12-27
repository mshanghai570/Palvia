import XCTest
@testable import Palvia

final class ACPWebSocketTransportTests: XCTestCase {
    func testAgentMessageChunkAndIdleStateBecomeStructuredEvents() async throws {
        let transport = ACPWebSocketTransport.testable()
        let events = await transport.events()
        var iterator = events.makeAsyncIterator()

        await transport.receiveTestMessage(#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"done"}}}}"#)
        await transport.receiveTestMessage(#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"state_update","state":"idle"}}}"#)

        let messageChunk = await iterator.next()
        let idleState = await iterator.next()
        XCTAssertEqual(messageChunk, .messageChunk(sessionID: "s1", text: "done"))
        XCTAssertEqual(idleState, .state(sessionID: "s1", state: .idle))
    }

    func testPermissionRequestGetsSelectedOutcomeResponse() async throws {
        let sentMessages = LockedMessages()
        let transport = ACPWebSocketTransport.testable { message in
            await sentMessages.append(message)
        }
        let events = await transport.events()
        var iterator = events.makeAsyncIterator()

        await transport.receiveTestMessage(#"{"jsonrpc":"2.0","id":9,"method":"session/request_permission","params":{"sessionId":"s1","options":[{"optionId":"allow-once","name":"Allow once"}],"title":"Run command"}}"#)

        guard case let .permissionRequest(request)? = await iterator.next() else {
            return XCTFail("Expected permission request")
        }
        XCTAssertEqual(request.id, "9")
        XCTAssertEqual(request.sessionID, "s1")
        XCTAssertEqual(request.options, [.init(id: "allow-once", name: "Allow once")])

        try await transport.respondToPermission(requestID: request.id, outcome: .selected("allow-once"))

        let messages = await sentMessages.messages
        XCTAssertEqual(messages, [
            #"{"id":9,"jsonrpc":"2.0","result":{"outcome":{"optionId":"allow-once","outcome":"selected"}}}"#
        ])
    }

    func testPermissionRequestSummarizesStandardToolCallPayload() async throws {
        let transport = ACPWebSocketTransport.testable()
        let events = await transport.events()
        var iterator = events.makeAsyncIterator()

        await transport.receiveTestMessage(#"{"jsonrpc":"2.0","id":10,"method":"session/request_permission","params":{"sessionId":"s1","options":[],"toolCall":{"title":"Run shell command","kind":"execute","rawInput":{"command":"git status"}}}}"#)

        guard case let .permissionRequest(request)? = await iterator.next() else {
            return XCTFail("Expected permission request")
        }
        XCTAssertEqual(request.summary, "Run shell command (execute): {\"command\":\"git status\"}")
    }

    func testPermissionRequestFallsBackToToolCallKindAndInput() async throws {
        let transport = ACPWebSocketTransport.testable()
        let events = await transport.events()
        var iterator = events.makeAsyncIterator()

        await transport.receiveTestMessage(#"{"jsonrpc":"2.0","id":11,"method":"session/request_permission","params":{"sessionId":"s1","options":[],"toolCall":{"kind":"edit","input":"Update README"}}}"#)

        guard case let .permissionRequest(request)? = await iterator.next() else {
            return XCTFail("Expected permission request")
        }
        XCTAssertEqual(request.summary, "edit: Update README")
    }

    func testRequestRegistersResponseContinuationBeforeSending() async throws {
        let responder = ImmediateResponsePeer()
        let transport = ACPWebSocketTransport.testable { message in
            await responder.respond(to: message)
        }
        await responder.setTransport(transport)

        let acknowledgement = try await transport.sendPrompt(sessionID: "s1", prompt: "Investigate")

        XCTAssertEqual(acknowledgement, "end_turn")
    }

    func testCancelSendsNotificationWithoutRequestID() async throws {
        let sentMessages = LockedMessages()
        let transport = ACPWebSocketTransport.testable { message in
            await sentMessages.append(message)
        }

        try await transport.cancel(sessionID: "s1")

        let messages = await sentMessages.messages
        XCTAssertEqual(messages, [
            #"{"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":"s1"}}"#
        ])
    }

    func testCreateSessionSerializesOnlyTheProvidedHTTPMCPServer() async throws {
        let sentMessages = LockedMessages()
        let responder = SessionCreateResponder()
        let transport = ACPWebSocketTransport.testable { message in
            await sentMessages.append(message)
            await responder.respond(to: message)
        }
        await responder.setTransport(transport)

        _ = try await transport.createSession(
            workingDirectory: "/agent/project",
            mcpServers: [
                ACPMCPServer(
                    name: "Mac Tools",
                    url: "https://mac.example.com/mcp",
                    headers: [.init(name: "Authorization", value: "Bearer session-secret")]
                )
            ]
        )

        let request = try decodedRequest(await sentMessages.messages)
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        let servers = try XCTUnwrap(params["mcpServers"] as? [[String: Any]])
        XCTAssertEqual(servers.count, 1)
        XCTAssertEqual(servers[0]["type"] as? String, "http")
        XCTAssertEqual(servers[0]["name"] as? String, "Mac Tools")
        XCTAssertEqual(servers[0]["url"] as? String, "https://mac.example.com/mcp")
        XCTAssertEqual(
            servers[0]["headers"] as? [[String: String]],
            [["name": "Authorization", "value": "Bearer session-secret"]]
        )
    }

    private func decodedRequest(_ messages: [String]) throws -> [String: Any] {
        let message = try XCTUnwrap(messages.first)
        let data = try XCTUnwrap(message.data(using: .utf8))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

private actor LockedMessages {
    private(set) var messages: [String] = []
    func append(_ message: String) { messages.append(message) }
}

private actor ImmediateResponsePeer {
    private var transport: ACPWebSocketTransport?

    func setTransport(_ transport: ACPWebSocketTransport) {
        self.transport = transport
    }

    func respond(to message: String) async {
        guard let data = message.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = object["id"] as? Int
        else { return }
        await transport?.receiveTestMessage(#"{"jsonrpc":"2.0","id":\#(id),"result":{"stopReason":"end_turn"}}"#)
    }
}

private actor SessionCreateResponder {
    private var transport: ACPWebSocketTransport?

    func setTransport(_ transport: ACPWebSocketTransport) {
        self.transport = transport
    }

    func respond(to message: String) async {
        guard let data = message.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["method"] as? String == "session/new",
              let id = object["id"] as? Int
        else { return }
        await transport?.receiveTestMessage(#"{"jsonrpc":"2.0","id:\#(id),"result":{"sessionId":"s1"}}"#)
    }
}
