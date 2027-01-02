import Foundation
import XCTest
import NoteCore

final class ACPTurnTests: XCTestCase {
    private func assertSendableAndEquatable<T: Sendable & Equatable>(_: T.Type) {}

    private func sampleNotes() -> [Note] {
        let md = """
        ## LOCAL_TITLE_SENTINEL_1
        Q: 月面図書館ではどんな工夫をしましたか？
        Keywords: LOCAL_KEYWORD_SENTINEL_1
        - LOCAL_STARTER_SENTINEL_1
        ---
        LOCAL_ANSWER_SENTINEL_1

        ## LOCAL_MISSING_Q_SENTINEL
        Keywords: LOCAL_NO_Q_KW
        - LOCAL_NO_Q_STARTER
        ---
        LOCAL_NO_Q_ANSWER

        ## LOCAL_TITLE_SENTINEL_2
        Q: チーム開発で意見が割れたときどうしますか？
        Keywords: LOCAL_KEYWORD_SENTINEL_2
        - LOCAL_STARTER_SENTINEL_2
        ---
        LOCAL_ANSWER_SENTINEL_2
        """
        return MarkdownNoteParser.parse(md).notes
    }

    private func makeChunkFrame(
        sessionID: String,
        updateType: String = "agent_message_chunk",
        text: String? = nil,
        content: ACPJSONValue? = nil,
        rpcID: ACPRPCID? = nil
    ) -> ACPFrame {
        var update: [String: ACPJSONValue] = [
            "sessionUpdate": .string(updateType),
        ]
        if let content {
            update["content"] = content
        } else if let text {
            update["content"] = .object([
                "type": .string("text"),
                "text": .string(text),
            ])
        }
        var params: [String: ACPJSONValue] = [
            "sessionId": .string(sessionID),
            "update": .object(update),
        ]
        if let rpcID {
            switch rpcID {
            case .int(let value):
                params["rpcId"] = .int(value)
            case .string(let value):
                params["rpcId"] = .string(value)
            }
        }
        return .notification(method: "session/update", params: .object(params))
    }

    func testCleanupReturnsPlainTextAndRejectsToolRequests() {
        let token = ACPGenerationToken(command: 1, incarnation: 1, turn: 1)
        let rpcID = ACPRPCID.int(1)
        var cleanup = ACPTurnReducer(
            generation: token, sessionID: "cleanup", rpcID: rpcID,
            allowedIDs: [], acceptsTranscript: true
        )
        _ = cleanup.receive(makeChunkFrame(sessionID: "other", text: "Ignored"), generation: token)
        _ = cleanup.receive(makeChunkFrame(sessionID: "cleanup", text: "Edited transcript."), generation: token)
        var toolTurn = cleanup
        let tool = toolTurn.receive(
            makeChunkFrame(sessionID: "cleanup", updateType: "tool_call"), generation: token
        )
        XCTAssertEqual(tool.outcome, .failed(.toolOrPermissionRejected(method: "tool_call")))
        let final = cleanup.receive(
            .response(id: rpcID, result: .object(["stopReason": .string("end_turn")])),
            generation: token
        )
        XCTAssertEqual(final.outcome, .completedTranscript("Edited transcript."))
    }

    func testPublicTypesConformToSendableAndEquatable() {
        assertSendableAndEquatable(ACPRequestValidationError.self)
        assertSendableAndEquatable(ACPValidatedMatchRequest.self)
        assertSendableAndEquatable(ACPRequestValidator.self)
        assertSendableAndEquatable(ACPTurnFailure.self)
        assertSendableAndEquatable(ACPWireReply.self)
        assertSendableAndEquatable(ACPTurnOutcome.self)
        assertSendableAndEquatable(ACPTurnStep.self)
        assertSendableAndEquatable(ACPTurnState.self)
        assertSendableAndEquatable(ACPTurnReducer.self)
    }

    func testRequestValidationRejectsBlankEmptyDuplicatesAndEnforcesPrivacy() throws {
        let notes = sampleNotes()
        let entries = notes.compactMap(\.questionEntry)
        XCTAssertEqual(entries.count, 2)

        // Blank transcript rejected
        XCTAssertThrowsError(
            try ACPRequestValidator.validate(MatchRequest(transcript: "  \n\t ", questions: entries))
        ) { error in
            XCTAssertEqual(error as? ACPRequestValidationError, .blankTranscript)
        }

        // Empty list rejected
        XCTAssertThrowsError(
            try ACPRequestValidator.validate(MatchRequest(transcript: "質問です", questions: []))
        ) { error in
            XCTAssertEqual(error as? ACPRequestValidationError, .emptyQuestions)
        }

        // Duplicate ID rejected
        let duplicated = [entries[0], entries[0]]
        XCTAssertThrowsError(
            try ACPRequestValidator.validate(MatchRequest(transcript: "質問です", questions: duplicated))
        ) { error in
            XCTAssertEqual(error as? ACPRequestValidationError, .duplicateQuestionID(entries[0].id))
        }

        // Valid request + wire payload privacy sentinels
        let request = MatchRequest(transcript: "月面図書館での工夫について教えてください", questions: entries)
        let validated = try ACPRequestValidator.validate(request)
        XCTAssertEqual(validated.allowedIDs, Set(entries.map(\.id)))

        let wireData = try ACPFrameEncoder.encodeSessionPrompt(
            id: .int(7),
            sessionID: "sess-privacy",
            text: validated.promptText
        )
        let wireText = try XCTUnwrap(String(data: wireData, encoding: .utf8))

        XCTAssertTrue(wireText.contains("月面図書館での工夫について教えてください"))
        XCTAssertTrue(wireText.contains("月面図書館ではどんな工夫をしましたか？"))
        XCTAssertTrue(wireText.contains("チーム開発で意見が割れたときどうしますか？"))

        let forbiddenSentinels = [
            "LOCAL_TITLE_SENTINEL_1",
            "LOCAL_KEYWORD_SENTINEL_1",
            "LOCAL_STARTER_SENTINEL_1",
            "LOCAL_ANSWER_SENTINEL_1",
            "LOCAL_MISSING_Q_SENTINEL",
            "LOCAL_NO_Q_KW",
            "LOCAL_NO_Q_STARTER",
            "LOCAL_NO_Q_ANSWER",
            "LOCAL_TITLE_SENTINEL_2",
            "LOCAL_KEYWORD_SENTINEL_2",
            "LOCAL_STARTER_SENTINEL_2",
            "LOCAL_ANSWER_SENTINEL_2",
        ]
        for sentinel in forbiddenSentinels {
            XCTAssertFalse(wireText.contains(sentinel), "Forbidden sentinel leaked into ACP wire frame: \(sentinel)")
        }
    }

    func testOrderedAssistantChunksUnrelatedNotificationsAndTerminalSuccess() throws {
        let n1 = try XCTUnwrap(NoteID(rawValue: "n001"))
        let n3 = try XCTUnwrap(NoteID(rawValue: "n003"))
        let gen = ACPGenerationToken(command: 1, incarnation: 1, turn: 1)

        var reducer = ACPTurnReducer(
            generation: gen,
            sessionID: "sess-1",
            rpcID: .int(42),
            allowedIDs: [n1, n3]
        )

        // Unrelated notifications and thought chunks are ignored.
        XCTAssertEqual(
            reducer.receive(.notification(method: "$/progress", params: .object(["pct": .int(50)])), generation: gen),
            ACPTurnStep(outcome: .ignored)
        )
        XCTAssertEqual(
            reducer.receive(makeChunkFrame(sessionID: "sess-1", updateType: "agent_thought_chunk", text: "thinking..."), generation: gen),
            ACPTurnStep(outcome: .ignored)
        )
        // Wrong session ID is ignored.
        XCTAssertEqual(
            reducer.receive(makeChunkFrame(sessionID: "sess-other", text: "BAD"), generation: gen),
            ACPTurnStep(outcome: .ignored)
        )
        // Wrong generation is ignored.
        XCTAssertEqual(
            reducer.receive(makeChunkFrame(sessionID: "sess-1", text: "STALE"), generation: ACPGenerationToken(command: 1, incarnation: 1, turn: 99)),
            ACPTurnStep(outcome: .ignored)
        )
        // Wrong tagged RPC ID is ignored.
        XCTAssertEqual(
            reducer.receive(makeChunkFrame(sessionID: "sess-1", text: "WRONG_RPC", rpcID: .int(41)), generation: gen),
            ACPTurnStep(outcome: .ignored)
        )
        // Non-text content block inside agent_message_chunk is ignored.
        XCTAssertEqual(
            reducer.receive(
                makeChunkFrame(
                    sessionID: "sess-1",
                    content: .object(["type": .string("image"), "data": .string("abc")])
                ),
                generation: gen
            ),
            ACPTurnStep(outcome: .ignored)
        )

        // Ordered assistant text chunks concatenated cleanly.
        XCTAssertEqual(
            reducer.receive(makeChunkFrame(sessionID: "sess-1", text: "{\"matched_id\":\"n001\","), generation: gen),
            ACPTurnStep(outcome: .appendedText("{\"matched_id\":\"n001\","))
        )
        XCTAssertEqual(
            reducer.receive(makeChunkFrame(sessionID: "sess-1", text: "\"alternatives\":[\"n003\"],"), generation: gen),
            ACPTurnStep(outcome: .appendedText("\"alternatives\":[\"n003\"],"))
        )
        XCTAssertEqual(
            reducer.receive(makeChunkFrame(sessionID: "sess-1", text: "\"confidence\":0.91}"), generation: gen),
            ACPTurnStep(outcome: .appendedText("\"confidence\":0.91}"))
        )

        // Stale response ID does not complete the turn.
        XCTAssertEqual(
            reducer.receive(.response(id: .int(41), result: .object(["stopReason": .string("end_turn")])), generation: gen),
            ACPTurnStep(outcome: .ignored)
        )

        // Matching terminal response validates assembled JSON once.
        let finalStep = reducer.receive(
            .response(id: .int(42), result: .object(["stopReason": .string("end_turn")])),
            generation: gen
        )
        guard case .completed(let selection) = finalStep.outcome else {
            return XCTFail("Expected completed selection, got \(finalStep)")
        }
        XCTAssertEqual(selection.matchedID, n1)
        XCTAssertEqual(selection.alternatives, [n3])
        XCTAssertEqual(selection.confidence, 0.91, accuracy: 1e-12)
        XCTAssertTrue(reducer.state.isTerminal)

        // Late chunk after terminal is ignored.
        XCTAssertEqual(
            reducer.receive(makeChunkFrame(sessionID: "sess-1", text: "late"), generation: gen),
            ACPTurnStep(outcome: .ignored)
        )
    }

    func testInvalidModelOutputPropagatesMatchResponseError() throws {
        let n1 = try XCTUnwrap(NoteID(rawValue: "n001"))
        let gen = ACPGenerationToken(command: 1, incarnation: 1, turn: 2)
        var reducer = ACPTurnReducer(generation: gen, sessionID: "sess-1", rpcID: .int(5), allowedIDs: [n1])

        _ = reducer.receive(
            makeChunkFrame(sessionID: "sess-1", text: "{\"matched_id\":\"n999\",\"alternatives\":[],\"confidence\":0.8}"),
            generation: gen
        )
        let step = reducer.receive(
            .response(id: .int(5), result: .object(["stopReason": .string("end_turn")])),
            generation: gen
        )
        XCTAssertEqual(step, ACPTurnStep(outcome: .failed(.responseValidation(.invalidMatchedID))))
    }

    func testResponseSizeBoundEnforced() throws {
        let n1 = try XCTUnwrap(NoteID(rawValue: "n001"))
        let gen = ACPGenerationToken(command: 1, incarnation: 1, turn: 3)
        var reducer = ACPTurnReducer(
            generation: gen,
            sessionID: "sess-1",
            rpcID: .int(6),
            allowedIDs: [n1],
            maxResponseBytes: 10
        )

        XCTAssertEqual(
            reducer.receive(makeChunkFrame(sessionID: "sess-1", text: "12345"), generation: gen),
            ACPTurnStep(outcome: .appendedText("12345"))
        )
        XCTAssertEqual(
            reducer.receive(makeChunkFrame(sessionID: "sess-1", text: "678901"), generation: gen),
            ACPTurnStep(outcome: .failed(.responseTooLarge))
        )
        XCTAssertTrue(reducer.state.isTerminal)
    }

    func testPermissionAndToolRequestsAreRejectedWithReplies() throws {
        let n1 = try XCTUnwrap(NoteID(rawValue: "n001"))
        let gen = ACPGenerationToken(command: 1, incarnation: 1, turn: 4)

        var permReducer = ACPTurnReducer(generation: gen, sessionID: "sess-1", rpcID: .int(10), allowedIDs: [n1])
        let permStep = permReducer.receive(
            .request(id: .int(100), method: "session/request_permission", params: .object(["sessionId": .string("sess-1")])),
            generation: gen
        )
        XCTAssertEqual(
            permStep,
            ACPTurnStep(
                outcome: .failed(.toolOrPermissionRejected(method: "session/request_permission")),
                reply: .denyPermission(id: .int(100))
            )
        )

        var fsReducer = ACPTurnReducer(generation: gen, sessionID: "sess-1", rpcID: .int(11), allowedIDs: [n1])
        let fsStep = fsReducer.receive(
            .request(id: .string("fs-1"), method: "fs/read_text_file", params: .object(["path": .string("/etc/hosts")])),
            generation: gen
        )
        XCTAssertEqual(
            fsStep,
            ACPTurnStep(
                outcome: .failed(.toolOrPermissionRejected(method: "fs/read_text_file")),
                reply: .rejectMethod(id: .string("fs-1"))
            )
        )

        var toolUpdateReducer = ACPTurnReducer(generation: gen, sessionID: "sess-1", rpcID: .int(12), allowedIDs: [n1])
        let toolUpdateStep = toolUpdateReducer.receive(
            makeChunkFrame(sessionID: "sess-1", updateType: "tool_call", text: nil),
            generation: gen
        )
        XCTAssertEqual(
            toolUpdateStep,
            ACPTurnStep(outcome: .failed(.toolOrPermissionRejected(method: "tool_call")))
        )
    }

    func testCancellationQuarantinesChunksAndCompletesOnTerminal() throws {
        let n1 = try XCTUnwrap(NoteID(rawValue: "n001"))
        let gen = ACPGenerationToken(command: 1, incarnation: 1, turn: 5)
        var reducer = ACPTurnReducer(generation: gen, sessionID: "sess-1", rpcID: .int(20), allowedIDs: [n1])

        _ = reducer.receive(makeChunkFrame(sessionID: "sess-1", text: "{\"matched_id\":\"n001\""), generation: gen)
        reducer.beginCancellation()
        XCTAssertEqual(reducer.state, .cancelling)
        XCTAssertEqual(reducer.assembledText, "")

        // Chunks arriving during quarantine are discarded.
        XCTAssertEqual(
            reducer.receive(makeChunkFrame(sessionID: "sess-1", text: ",\"alternatives\":[],\"confidence\":0.9}"), generation: gen),
            ACPTurnStep(outcome: .ignored)
        )

        // Permission request during quarantine still gets a denial reply without terminating drain.
        XCTAssertEqual(
            reducer.receive(.request(id: .int(55), method: "session/request_permission", params: nil), generation: gen),
            ACPTurnStep(outcome: .ignored, reply: .denyPermission(id: .int(55)))
        )

        // Terminal response completes drain cleanly.
        XCTAssertEqual(
            reducer.receive(.response(id: .int(20), result: .object(["stopReason": .string("cancelled")])), generation: gen),
            ACPTurnStep(outcome: .cancelled)
        )
        XCTAssertEqual(reducer.state, .cancelled)
    }

    func testUncorrelatedErrorDoesNotTerminateRunningOrCancellingTurn() throws {
        let n1 = try XCTUnwrap(NoteID(rawValue: "n001"))
        let gen = ACPGenerationToken(command: 1, incarnation: 1, turn: 6)

        var runningReducer = ACPTurnReducer(generation: gen, sessionID: "sess-1", rpcID: .int(30), allowedIDs: [n1])
        let uncorrelatedError: ACPFrame = .errorResponse(
            id: nil,
            error: ACPRPCError(code: -32600, message: "Invalid request")
        )
        XCTAssertEqual(runningReducer.receive(uncorrelatedError, generation: gen), ACPTurnStep(outcome: .ignored))
        XCTAssertEqual(runningReducer.state, .running)

        runningReducer.beginCancellation()
        XCTAssertEqual(runningReducer.receive(uncorrelatedError, generation: gen), ACPTurnStep(outcome: .ignored))
        XCTAssertEqual(runningReducer.state, .cancelling)

        // Only a correlated response/error for rpcID completes cancellation drain.
        let correlatedError: ACPFrame = .errorResponse(
            id: .int(30),
            error: ACPRPCError(code: -32800, message: "Cancelled")
        )
        XCTAssertEqual(runningReducer.receive(correlatedError, generation: gen), ACPTurnStep(outcome: .cancelled))
        XCTAssertEqual(runningReducer.state, .cancelled)
    }

    func testMalformedIdentifiersAndMissingOrNullStopReasonAreRejected() throws {
        let n1 = try XCTUnwrap(NoteID(rawValue: "n001"))
        let gen = ACPGenerationToken(command: 1, incarnation: 1, turn: 7)

        // Non-string sessionId must NOT be treated like an absent tag.
        for badSessionID in [ACPJSONValue.int(123), .null, .bool(true), .object([:])] {
            var reducer = ACPTurnReducer(generation: gen, sessionID: "sess-1", rpcID: .int(40), allowedIDs: [n1])
            let frame: ACPFrame = .notification(
                method: "session/update",
                params: .object([
                    "sessionId": badSessionID,
                    "update": .object([
                        "sessionUpdate": .string("agent_message_chunk"),
                        "content": .object([
                            "type": .string("text"),
                            "text": .string("{\"matched_id\":\"n001\",\"alternatives\":[],\"confidence\":0.9}"),
                        ]),
                    ]),
                ])
            )
            XCTAssertEqual(reducer.receive(frame, generation: gen), ACPTurnStep(outcome: .failed(.malformedNotification)))
            XCTAssertEqual(reducer.assembledText, "")
        }

        // Missing, null, or wrongly typed stopReason must be rejected even with valid assembled JSON.
        let badResults: [ACPJSONValue] = [
            .object([:]),
            .object(["stopReason": .null]),
            .object(["stopReason": .int(1)]),
            .object(["stopReason": .bool(true)]),
        ]
        for badResult in badResults {
            var reducer = ACPTurnReducer(generation: gen, sessionID: "sess-1", rpcID: .int(41), allowedIDs: [n1])
            _ = reducer.receive(
                makeChunkFrame(
                    sessionID: "sess-1",
                    text: "{\"matched_id\":\"n001\",\"alternatives\":[],\"confidence\":0.9}"
                ),
                generation: gen
            )
            XCTAssertEqual(
                reducer.receive(.response(id: .int(41), result: badResult), generation: gen),
                ACPTurnStep(outcome: .failed(.invalidTerminalResult))
            )
        }
    }
}
