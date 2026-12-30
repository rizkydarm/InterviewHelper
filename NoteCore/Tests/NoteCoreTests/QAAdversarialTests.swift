import Foundation
import XCTest
@testable import NoteCore

final class QAAdversarialTests: XCTestCase {
    // MARK: - ACP Framing & Error Classification

    func testClassifyErrorPreservesOfflineOverCancelMention() {
        let error = ACPRPCError(
            code: 0,
            message: "network connection reset, request canceled by peer"
        )
        let category = ACPHandshakeParser.classifyError(error)
        XCTAssertEqual(
            category,
            .offline,
            "Bug (ACPFrames.swift:552): 'canceled' check runs before offline keywords and masks network failures."
        )
    }

    func testClassifyErrorPreservesQuotaOverCancelMention() {
        let error = ACPRPCError(
            code: 429,
            message: "quota exceeded; retry canceled"
        )
        let category = ACPHandshakeParser.classifyError(error)
        XCTAssertEqual(
            category,
            .quotaExceeded,
            "Bug (ACPFrames.swift:552): 'canceled' check runs before HTTP 429/quota checks."
        )
    }

    func testClassifyErrorPreservesLoggedOutOverCancelMention() {
        let error = ACPRPCError(
            code: 401,
            message: "authentication required; login canceled"
        )
        let category = ACPHandshakeParser.classifyError(error)
        XCTAssertEqual(
            category,
            .loggedOut,
            "Bug (ACPFrames.swift:552): 'canceled' check runs before HTTP 401/auth checks."
        )
    }

    func testFrameDecoderHandlesSplitCRLFAndEmptyLines() throws {
        var decoder = ACPFrameDecoder(maxFrameBytes: 1024)
        let chunk1 = Data("{\"jsonrpc\":\"2.0\",\"id\":1,".utf8)
        let chunk2 = Data("\"result\":{\"sessionId\":\"s1\"}}\r".utf8)
        let chunk3 = Data("\n\r\n".utf8)

        XCTAssertTrue(try decoder.append(chunk1).isEmpty)
        XCTAssertTrue(try decoder.append(chunk2).isEmpty)
        let frames = try decoder.append(chunk3)
        XCTAssertEqual(frames.count, 1)
        if case .response(let id, let result) = frames[0] {
            XCTAssertEqual(id, .int(1))
            XCTAssertEqual(result.objectValue?["sessionId"]?.stringValue, "s1")
        } else {
            XCTFail("Expected response frame, got \(frames[0])")
        }
        try decoder.finish()
    }

    func testFrameDecoderRejectsOversizedFrameAndClearsBuffer() {
        var decoder = ACPFrameDecoder(maxFrameBytes: 32)
        let oversized = Data(repeating: 0x61, count: 40) + Data([0x0A])
        XCTAssertThrowsError(try decoder.append(oversized)) { error in
            XCTAssertEqual(error as? ACPFrameError, .frameTooLarge)
        }
        XCTAssertEqual(decoder.bufferedByteCount, 0)
    }

    // MARK: - ACP Turn Reducer

    func testTurnReducerIgnoresStaleGenerationAndOtherSession() {
        let activeGen = ACPGenerationToken(command: 2, incarnation: 1, turn: 5)
        let staleGen = ACPGenerationToken(command: 1, incarnation: 1, turn: 5)
        let allowed = Set([NoteID(rawValue: "n001")!])
        var reducer = ACPTurnReducer(
            generation: activeGen,
            sessionID: "sess-a",
            rpcID: .int(10),
            allowedIDs: allowed
        )

        let staleChunk: ACPFrame = .notification(
            method: "session/update",
            params: .object([
                "sessionId": .string("sess-a"),
                "update": .object([
                    "sessionUpdate": .string("agent_message_chunk"),
                    "content": .object(["type": .string("text"), "text": .string("WRONG")]),
                ]),
            ])
        )
        XCTAssertEqual(reducer.receive(staleChunk, generation: staleGen).outcome, .ignored)
        XCTAssertEqual(reducer.assembledText, "")

        let wrongSessionChunk: ACPFrame = .notification(
            method: "session/update",
            params: .object([
                "sessionId": .string("sess-b"),
                "update": .object([
                    "sessionUpdate": .string("agent_message_chunk"),
                    "content": .object(["type": .string("text"), "text": .string("WRONG")]),
                ]),
            ])
        )
        XCTAssertEqual(reducer.receive(wrongSessionChunk, generation: activeGen).outcome, .ignored)
        XCTAssertEqual(reducer.assembledText, "")
    }

    func testTurnReducerDeniesPermissionAndFailsTurn() {
        let gen = ACPGenerationToken(command: 1, incarnation: 1, turn: 1)
        let allowed = Set([NoteID(rawValue: "n001")!])
        var reducer = ACPTurnReducer(
            generation: gen,
            sessionID: "sess-a",
            rpcID: .int(1),
            allowedIDs: allowed
        )

        let permissionReq: ACPFrame = .request(
            id: .int(99),
            method: "session/request_permission",
            params: .object([:])
        )
        let step = reducer.receive(permissionReq, generation: gen)
        XCTAssertEqual(step.reply, .denyPermission(id: .int(99)))
        XCTAssertEqual(step.outcome, .failed(.toolOrPermissionRejected(method: "session/request_permission")))
        XCTAssertTrue(reducer.state.isTerminal)
    }

    func testTurnReducerRejectsMissingAndNullStopReason() {
        let gen = ACPGenerationToken(command: 1, incarnation: 1, turn: 1)
        let allowed = Set([NoteID(rawValue: "n001")!])
        let validChunk: ACPFrame = .notification(
            method: "session/update",
            params: .object([
                "sessionId": .string("sess-a"),
                "update": .object([
                    "sessionUpdate": .string("agent_message_chunk"),
                    "content": .object([
                        "type": .string("text"),
                        "text": .string("{\"matched_id\":\"n001\",\"alternatives\":[],\"confidence\":0.9}"),
                    ]),
                ]),
            ])
        )

        var missingReducer = ACPTurnReducer(
            generation: gen,
            sessionID: "sess-a",
            rpcID: .int(1),
            allowedIDs: allowed
        )
        _ = missingReducer.receive(validChunk, generation: gen)
        let missingStep = missingReducer.receive(.response(id: .int(1), result: .object([:])), generation: gen)
        XCTAssertEqual(missingStep.outcome, .failed(.invalidTerminalResult))

        var nullReducer = ACPTurnReducer(
            generation: gen,
            sessionID: "sess-a",
            rpcID: .int(2),
            allowedIDs: allowed
        )
        _ = nullReducer.receive(validChunk, generation: gen)
        let nullStep = nullReducer.receive(
            .response(id: .int(2), result: .object(["stopReason": .null])),
            generation: gen
        )
        XCTAssertEqual(nullStep.outcome, .failed(.invalidTerminalResult))
    }

    // MARK: - MatchResponseParser Strictness

    func testResponseParserRejectsDuplicateKeysAndInvalidConfidence() {
        let allowed = Set([NoteID(rawValue: "n001")!, NoteID(rawValue: "n002")!])

        let duplicateKey = "{\"matched_id\":\"n001\",\"matched_id\":\"n002\",\"alternatives\":[],\"confidence\":0.5}"
        XCTAssertThrowsError(try MatchResponseParser.parse(duplicateKey, allowedIDs: allowed)) { error in
            XCTAssertEqual(error as? MatchResponseError, .invalidShape)
        }

        let boolConfidence = "{\"matched_id\":\"n001\",\"alternatives\":[],\"confidence\":true}"
        XCTAssertThrowsError(try MatchResponseParser.parse(boolConfidence, allowedIDs: allowed)) { error in
            XCTAssertEqual(error as? MatchResponseError, .invalidConfidence)
        }

        let overOneConfidence = "{\"matched_id\":\"n001\",\"alternatives\":[],\"confidence\":1.0001}"
        XCTAssertThrowsError(try MatchResponseParser.parse(overOneConfidence, allowedIDs: allowed)) { error in
            XCTAssertEqual(error as? MatchResponseError, .invalidConfidence)
        }

        let trailingGarbage = "{\"matched_id\":\"n001\",\"alternatives\":[],\"confidence\":0.5} extra"
        XCTAssertThrowsError(try MatchResponseParser.parse(trailingGarbage, allowedIDs: allowed)) { error in
            XCTAssertEqual(error as? MatchResponseError, .invalidJSON)
        }
    }

    // MARK: - Privacy Boundary (Fictional Sentinels Only)

    func testPromptExcludesAllLocalOnlySentinelsAndMissingQTitles() throws {
        let markdown = """
        ## TITLE_SENTINEL_ALPHA
        Q: 宇宙図書館の工夫は何ですか？
        Keywords: KEYWORD_SENTINEL_ONE, KEYWORD_SENTINEL_TWO
        - STARTER_SENTINEL_ONE
        - STARTER_SENTINEL_TWO
        ---
        ANSWER_SENTINEL_NEVER_SEND

        ## MISSING_Q_TITLE_SENTINEL
        Keywords: LOCAL_ONLY_KW
        - LOCAL_ONLY_STARTER
        ---
        LOCAL_ONLY_ANSWER
        """
        let parsed = MarkdownNoteParser.parse(markdown)
        XCTAssertEqual(parsed.notes.count, 2)

        let request = try XCTUnwrap(MatchRequest.live(transcript: "図書館の工夫を教えてください", notes: parsed.notes))
        XCTAssertEqual(request.questions.count, 1)
        XCTAssertEqual(request.questions[0].id, NoteID(rawValue: "n001"))

        let prompt = MatchPromptBuilder.build(transcript: request.transcript, questions: request.questions)
        for sentinel in [
            "TITLE_SENTINEL_ALPHA",
            "KEYWORD_SENTINEL_ONE",
            "KEYWORD_SENTINEL_TWO",
            "STARTER_SENTINEL_ONE",
            "STARTER_SENTINEL_TWO",
            "ANSWER_SENTINEL_NEVER_SEND",
            "MISSING_Q_TITLE_SENTINEL",
            "LOCAL_ONLY_KW",
            "LOCAL_ONLY_STARTER",
            "LOCAL_ONLY_ANSWER",
        ] {
            XCTAssertFalse(prompt.contains(sentinel), "Privacy leak: prompt contained \(sentinel)")
        }
    }

    func testMatchRequestLiveRejectsBlankTranscriptAndNoQuestions() {
        let missingQ = MarkdownNoteParser.parse("## Local Only\nKeywords: alpha\n- beta\n").notes
        XCTAssertNil(MatchRequest.live(transcript: "hello", notes: missingQ))

        let withQ = MarkdownNoteParser.parse("## Has Q\nQ: What happened?\n").notes
        XCTAssertNil(MatchRequest.live(transcript: "   \n\t ", notes: withQ))
    }

    // MARK: - Decision Reducer Deadline & Event Ordering

    @available(macOS 13.0, *)
    func testDecisionReducerExactDeadlineTieIsFirstEventWins() throws {
        let start = ContinuousClock().now
        let deadline = start.advanced(by: .seconds(3))
        let token = MatchToken(interview: 1, question: 1, revision: 1)
        let selection = try MatchResponseParser.parse(
            "{\"matched_id\":\"n001\",\"alternatives\":[],\"confidence\":0.75}",
            allowedIDs: Set([NoteID(rawValue: "n001")!])
        )

        let agyFirst = MatchDecision.pending
            .applying(.validated(selection), token: token, active: token, now: deadline, deadline: deadline)
        XCTAssertEqual(agyFirst, .agy(selection))
        XCTAssertEqual(
            agyFirst.applying(.expiry, token: token, active: token, now: deadline, deadline: deadline),
            .agy(selection)
        )

        let expiryFirst = MatchDecision.pending
            .applying(.expiry, token: token, active: token, now: deadline, deadline: deadline)
        XCTAssertEqual(expiryFirst, .local)
        XCTAssertEqual(
            expiryFirst.applying(.validated(selection), token: token, active: token, now: deadline, deadline: deadline),
            .local
        )
    }

    @available(macOS 13.0, *)
    func testDecisionReducerAfterDeadlineRejectsValidatedResult() throws {
        let start = ContinuousClock().now
        let deadline = start.advanced(by: .seconds(3))
        let late = deadline.advanced(by: .nanoseconds(1))
        let token = MatchToken(interview: 1, question: 1, revision: 1)
        let selection = try MatchResponseParser.parse(
            "{\"matched_id\":\"n001\",\"alternatives\":[],\"confidence\":0.99}",
            allowedIDs: Set([NoteID(rawValue: "n001")!])
        )

        let decided = MatchDecision.pending
            .applying(.validated(selection), token: token, active: token, now: late, deadline: deadline)
        XCTAssertEqual(decided, .local)
    }

    @available(macOS 13.0, *)
    func testDecisionReducerIgnoresWrongTokenAndEarlyExpiry() {
        let start = ContinuousClock().now
        let deadline = start.advanced(by: .seconds(3))
        let early = start.advanced(by: .seconds(2))
        let active = MatchToken(interview: 1, question: 2, revision: 1)
        let stale = MatchToken(interview: 1, question: 1, revision: 1)

        XCTAssertEqual(
            MatchDecision.pending.applying(.failed, token: stale, active: active, now: early, deadline: deadline),
            .pending
        )
        XCTAssertEqual(
            MatchDecision.pending.applying(.expiry, token: active, active: active, now: early, deadline: deadline),
            .pending
        )
        XCTAssertEqual(
            MatchDecision.pending.applying(.invalidate, token: active, active: active, now: early, deadline: deadline),
            .discarded
        )
    }

    // MARK: - QuestionDetector Edge Cases

    @available(macOS 13.0, *)
    func testQuestionDetectorDoesNotEmitOnTrailingCommaOrWithoutSilence() {
        var detector = QuestionDetector()
        let t0 = ContinuousClock().now
        let segComma = TranscriptSegment(text: "前のプロジェクトでは、", range: Duration.seconds(0)..<Duration.seconds(1))
        XCTAssertNil(detector.ingestFinal(segComma, at: t0))
        XCTAssertNil(detector.ingestAudioActivity(range: Duration.seconds(1)..<Duration.seconds(2), isSpeechActive: false, at: t0.advanced(by: .seconds(2))))

        let segQ = TranscriptSegment(text: "どんな工夫をしましたか？", range: Duration.seconds(2)..<Duration.seconds(3))
        XCTAssertNil(detector.ingestFinal(segQ, at: t0.advanced(by: .seconds(3))))
        // Only 400ms silence (< 500ms threshold)
        XCTAssertNil(detector.ingestAudioActivity(range: Duration.seconds(3)..<Duration.milliseconds(3400), isSpeechActive: false, at: t0.advanced(by: .milliseconds(3400))))
        // Reaching 500ms silence emits once.
        let detected = detector.ingestAudioActivity(range: Duration.milliseconds(3400)..<Duration.milliseconds(3500), isSpeechActive: false, at: t0.advanced(by: .milliseconds(3500)))
        XCTAssertNotNil(detected)
    }

    @available(macOS 13.0, *)
    func testQuestionDetectorAllowsSameTextInNewRange() {
        var detector = QuestionDetector()
        let t0 = ContinuousClock().now
        let first = TranscriptSegment(text: "強みは何ですか？", range: Duration.seconds(0)..<Duration.seconds(1))
        _ = detector.ingestFinal(first, at: t0)
        let emitted1 = detector.ingestAudioActivity(range: Duration.seconds(1)..<Duration.milliseconds(1600), isSpeechActive: false, at: t0.advanced(by: .milliseconds(1600)))
        XCTAssertNotNil(emitted1)

        let repeatSeg = TranscriptSegment(text: "強みは何ですか？", range: Duration.seconds(5)..<Duration.seconds(6))
        _ = detector.ingestFinal(repeatSeg, at: t0.advanced(by: .seconds(6)))
        let emitted2 = detector.ingestAudioActivity(range: Duration.seconds(6)..<Duration.milliseconds(6600), isSpeechActive: false, at: t0.advanced(by: .milliseconds(6600)))
        XCTAssertNotNil(emitted2)
    }

    @available(macOS 13.0, *)
    func testQuestionDetectorAllowsDifferentTextContainedInEmittedRange() {
        var detector = QuestionDetector()
        let t0 = ContinuousClock().now
        let first = TranscriptSegment(text: "強みは何ですか？", range: Duration.seconds(0)..<Duration.seconds(4))
        _ = detector.ingestFinal(first, at: t0)
        let emitted1 = detector.ingestAudioActivity(range: Duration.seconds(4)..<Duration.seconds(5), isSpeechActive: false, at: t0.advanced(by: .seconds(5)))
        XCTAssertNotNil(emitted1)

        // Duplicate-drop requires normalized text equality: different normalized text in a contained range is accepted.
        let differentContained = TranscriptSegment(text: "別の質問ですか？", range: Duration.seconds(1)..<Duration.seconds(3))
        let outcome = detector.ingestFinalOutcome(differentContained, at: t0.advanced(by: .seconds(5)))
        XCTAssertEqual(outcome.acceptedSegment, differentContained)
        XCTAssertNotNil(outcome.detectedQuestion)
        XCTAssertEqual(outcome.detectedQuestion?.segment, differentContained)
    }

    // MARK: - Parser Reload & NoteID Edge Cases

    func testNoteIDRejectsInvalidFormats() {
        XCTAssertNil(NoteID(rawValue: "n000"))
        XCTAssertNil(NoteID(rawValue: "n0001"))
        XCTAssertNil(NoteID(rawValue: "n01"))
        XCTAssertNil(NoteID(rawValue: "N001"))
        XCTAssertNil(NoteID(rawValue: "n+001"))
        XCTAssertNil(NoteID(rawValue: "n-001"))
        XCTAssertNotNil(NoteID(rawValue: "n001"))
        XCTAssertNotNil(NoteID(rawValue: "n1000"))
    }
}
