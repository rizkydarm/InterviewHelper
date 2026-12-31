import Foundation
import XCTest
import NoteCore

final class ACPFramesTests: XCTestCase {
    private func assertSendableAndEquatable<T: Sendable & Equatable>(_: T.Type) {}

    func testPublicTypesConformToSendableAndEquatable() {
        assertSendableAndEquatable(ACPProtocolConstants.self)
        assertSendableAndEquatable(ACPRPCID.self)
        assertSendableAndEquatable(ACPGenerationToken.self)
        assertSendableAndEquatable(ACPJSONValue.self)
        assertSendableAndEquatable(ACPRPCError.self)
        assertSendableAndEquatable(ACPRPCErrorCategory.self)
        assertSendableAndEquatable(ACPFrame.self)
        assertSendableAndEquatable(ACPDecodedFrame.self)
        assertSendableAndEquatable(ACPFrameError.self)
        assertSendableAndEquatable(ACPHandshakeError.self)
        assertSendableAndEquatable(ACPFrameDecoder.self)
        assertSendableAndEquatable(ACPFrameEncoder.self)
        assertSendableAndEquatable(ACPHandshakeParser.self)
    }

    func testSplitFramesAndMultibyteUTF8AcrossArbitraryChunks() throws {
        var decoder = ACPFrameDecoder(maxFrameBytes: 4096)

        let line1 = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1}}\n"
        let line2 = "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"s1\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"月面図書館\"}}}}\r\n"
        let line3 = "{\"jsonrpc\":\"2.0\",\"id\":\"req-9\",\"method\":\"session/request_permission\",\"params\":{\"sessionId\":\"s1\"}}\n"
        let combined = Array((line1 + line2 + line3).utf8)

        // Feed 1 byte at a time so every multibyte UTF-8 scalar and CRLF boundary is split.
        var decoded: [ACPFrame] = []
        for byte in combined {
            let chunkFrames = try decoder.append(Data([byte]))
            decoded.append(contentsOf: chunkFrames)
        }
        try decoder.finish()

        XCTAssertEqual(decoder.bufferedByteCount, 0)
        XCTAssertEqual(decoded.count, 3)

        XCTAssertEqual(
            decoded[0],
            .response(id: .int(1), result: .object(["protocolVersion": .int(1)]))
        )
        XCTAssertEqual(
            decoded[1],
            .notification(
                method: "session/update",
                params: .object([
                    "sessionId": .string("s1"),
                    "update": .object([
                        "sessionUpdate": .string("agent_message_chunk"),
                        "content": .object([
                            "type": .string("text"),
                            "text": .string("月面図書館"),
                        ]),
                    ]),
                ])
            )
        )
        XCTAssertEqual(
            decoded[2],
            .request(
                id: .string("req-9"),
                method: "session/request_permission",
                params: .object(["sessionId": .string("s1")])
            )
        )
    }

    func testMultipleFramesInSingleChunkAndBlankLinesIgnored() throws {
        var decoder = ACPFrameDecoder(maxFrameBytes: 1024)
        let payload = """

        {"jsonrpc":"2.0","id":1,"result":{"ok":true}}

        {"jsonrpc":"2.0","id":2,"error":{"code":-32000,"message":"Authentication required"}}

        """
        let frames = try decoder.append(Data(payload.utf8))
        try decoder.finish()

        XCTAssertEqual(frames.count, 2)
        XCTAssertEqual(frames[0], .response(id: .int(1), result: .object(["ok": .bool(true)])))
        XCTAssertEqual(
            frames[1],
            .errorResponse(
                id: .int(2),
                error: ACPRPCError(code: -32000, message: "Authentication required")
            )
        )
    }

    func testFrameSizeLimitEnforcedBeforeAndAtNewline() throws {
        var decoder = ACPFrameDecoder(maxFrameBytes: 32)

        // Chunk without newline exceeding limit fails immediately.
        let oversizedPartial = Data(repeating: UInt8(ascii: "a"), count: 33)
        XCTAssertThrowsError(try decoder.append(oversizedPartial)) { error in
            XCTAssertEqual(error as? ACPFrameError, .frameTooLarge)
        }
        XCTAssertEqual(decoder.bufferedByteCount, 0)

        // Valid multi-frame chunk whose total exceeds 32 bytes, while each frame is <= 32 bytes.
        let small1 = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":1}\n" // 35 bytes -> raise limit to 40
        var decoder2 = ACPFrameDecoder(maxFrameBytes: 40)
        let twoFrames = try decoder2.append(Data((small1 + small1).utf8))
        XCTAssertEqual(twoFrames.count, 2)

        // Exact limit with CRLF split across chunks succeeds.
        let exact = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":1}" // 35 bytes
        var decoder3 = ACPFrameDecoder(maxFrameBytes: exact.utf8.count)
        XCTAssertEqual(try decoder3.append(Data((exact + "\r").utf8)), [])
        let parsed = try decoder3.append(Data("\n".utf8))
        XCTAssertEqual(parsed, [.response(id: .int(1), result: .int(1))])
    }

    func testInvalidUTF8InvalidJSONInvalidEnvelopeAndIncompleteFrame() throws {
        var decoder = ACPFrameDecoder()
        XCTAssertThrowsError(try decoder.append(Data([0xFF, 0xFE, 0x0A]))) { error in
            XCTAssertEqual(error as? ACPFrameError, .invalidUTF8)
        }

        XCTAssertThrowsError(try decoder.append(Data("{not json}\n".utf8))) { error in
            XCTAssertEqual(error as? ACPFrameError, .invalidJSON)
        }

        // Missing jsonrpc 2.0
        XCTAssertThrowsError(try decoder.append(Data("{\"id\":1,\"result\":{}}\n".utf8))) { error in
            XCTAssertEqual(error as? ACPFrameError, .invalidEnvelope)
        }

        // Both result and error
        XCTAssertThrowsError(
            try decoder.append(
                Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{},\"error\":{\"code\":-1,\"message\":\"x\"}}\n".utf8)
            )
        ) { error in
            XCTAssertEqual(error as? ACPFrameError, .invalidEnvelope)
        }

        // Incomplete trailing frame at EOF
        var trailingDecoder = ACPFrameDecoder()
        XCTAssertEqual(try trailingDecoder.append(Data("{\"jsonrpc\":\"2.0\"".utf8)), [])
        XCTAssertThrowsError(try trailingDecoder.finish()) { error in
            XCTAssertEqual(error as? ACPFrameError, .incompleteFrame)
        }
    }

    func testEncoderProducesExpectedACPMessages() throws {
        var decoder = ACPFrameDecoder()

        let initData = try ACPFrameEncoder.encodeInitialize(id: .int(1))
        XCTAssertEqual(initData.last, 0x0A)
        let initFrames = try decoder.append(initData)
        guard case .request(let initID, let initMethod, let initParams) = initFrames.first else {
            return XCTFail("Expected initialize request")
        }
        XCTAssertEqual(initID, .int(1))
        XCTAssertEqual(initMethod, "initialize")
        XCTAssertEqual(initParams?.objectValue?["protocolVersion"], .int(1))
        let caps = initParams?.objectValue?["clientCapabilities"]?.objectValue
        XCTAssertEqual(caps?["terminal"], .bool(false))
        XCTAssertEqual(caps?["fs"]?.objectValue?["readTextFile"], .bool(false))
        XCTAssertEqual(caps?["fs"]?.objectValue?["writeTextFile"], .bool(false))

        let newData = try ACPFrameEncoder.encodeSessionNew(id: .int(2), cwd: "/tmp/empty-acp")
        let newFrames = try decoder.append(newData)
        guard case .request(let newID, let newMethod, let newParams) = newFrames.first else {
            return XCTFail("Expected session/new request")
        }
        XCTAssertEqual(newID, .int(2))
        XCTAssertEqual(newMethod, "session/new")
        XCTAssertEqual(newParams?.objectValue?["cwd"], .string("/tmp/empty-acp"))
        XCTAssertEqual(newParams?.objectValue?["mcpServers"], .array([]))

        let modelData = try ACPFrameEncoder.encodeSessionSetModel(id: .int(3), sessionID: "sess-1")
        let modelFrames = try decoder.append(modelData)
        guard case .request(let modelID, let modelMethod, let modelParams) = modelFrames.first else {
            return XCTFail("Expected session/set_model request")
        }
        XCTAssertEqual(modelID, .int(3))
        XCTAssertEqual(modelMethod, "session/set_model")
        XCTAssertEqual(modelParams?.objectValue?["sessionId"], .string("sess-1"))
        XCTAssertEqual(modelParams?.objectValue?["modelId"], .string("gemini-helium-medium"))

        let promptData = try ACPFrameEncoder.encodeSessionPrompt(
            id: .int(4),
            sessionID: "sess-1",
            text: "hello"
        )
        let promptFrames = try decoder.append(promptData)
        guard case .request(let promptID, let promptMethod, let promptParams) = promptFrames.first else {
            return XCTFail("Expected session/prompt request")
        }
        XCTAssertEqual(promptID, .int(4))
        XCTAssertEqual(promptMethod, "session/prompt")
        XCTAssertEqual(promptParams?.objectValue?["sessionId"], .string("sess-1"))
        XCTAssertEqual(
            promptParams?.objectValue?["prompt"],
            .array([.object(["type": .string("text"), "text": .string("hello")])])
        )

        let cancelData = try ACPFrameEncoder.encodeSessionCancel(sessionID: "sess-1")
        let cancelFrames = try decoder.append(cancelData)
        XCTAssertEqual(
            cancelFrames,
            [.notification(method: "session/cancel", params: .object(["sessionId": .string("sess-1")]))]
        )

        let deniedData = try ACPFrameEncoder.encodePermissionDenied(id: .string("p1"))
        let deniedFrames = try decoder.append(deniedData)
        XCTAssertEqual(
            deniedFrames,
            [.response(id: .string("p1"), result: .object(["outcome": .object(["outcome": .string("cancelled")])]))]
        )

        let rejectedData = try ACPFrameEncoder.encodeMethodNotSupportedError(id: .int(99))
        let rejectedFrames = try decoder.append(rejectedData)
        guard case .errorResponse(let errID, let errObj) = rejectedFrames.first else {
            return XCTFail("Expected error response")
        }
        XCTAssertEqual(errID, .int(99))
        XCTAssertEqual(errObj.code, -32601)
    }

    func testHandshakeParsersAndErrorClassification() throws {
        XCTAssertEqual(
            try ACPHandshakeParser.parseInitializeResult(.object(["protocolVersion": .int(1)])),
            1
        )
        XCTAssertThrowsError(try ACPHandshakeParser.parseInitializeResult(.string("bad"))) { error in
            XCTAssertEqual(error as? ACPHandshakeError, .invalidInitializeResult)
        }

        XCTAssertEqual(
            try ACPHandshakeParser.parseSessionNewResult(.object(["sessionId": .string("sess_abc")])),
            "sess_abc"
        )
        XCTAssertThrowsError(try ACPHandshakeParser.parseSessionNewResult(.object(["sessionId": .string("  ")]))) { error in
            XCTAssertEqual(error as? ACPHandshakeError, .missingSessionID)
        }

        try ACPHandshakeParser.validateSetModelResult(.object([:]))
        try ACPHandshakeParser.validateSetModelResult(.null)
        try ACPHandshakeParser.validateSetModelResult(.object(["modelId": .string("gemini-helium-medium")]))
        XCTAssertThrowsError(
            try ACPHandshakeParser.validateSetModelResult(.object(["modelId": .string("gemini-neon-high")]))
        ) { error in
            XCTAssertEqual(error as? ACPHandshakeError, .unexpectedModel("gemini-neon-high"))
        }

        XCTAssertEqual(
            ACPHandshakeParser.classifyError(ACPRPCError(code: -32000, message: "auth_required")),
            .loggedOut
        )
        XCTAssertEqual(
            ACPHandshakeParser.classifyError(ACPRPCError(code: -32603, message: "Please log in first")),
            .loggedOut
        )
        XCTAssertEqual(
            ACPHandshakeParser.classifyError(ACPRPCError(code: 429, message: "RESOURCE_EXHAUSTED: weekly quota")),
            .quotaExceeded
        )
        XCTAssertEqual(
            ACPHandshakeParser.classifyError(ACPRPCError(code: -32603, message: "dial tcp: no such host")),
            .offline
        )
        XCTAssertEqual(
            ACPHandshakeParser.classifyError(ACPRPCError(code: -32800, message: "Request cancelled")),
            .cancelled
        )
        XCTAssertEqual(
            ACPHandshakeParser.classifyError(ACPRPCError(code: -32602, message: "Invalid params")),
            .protocolFailure
        )
    }

    func testHandshakeParserRejectsUnsupportedProtocolVersionsAndWronglyTypedModelFields() {
        // Unsupported or missing protocolVersion must be rejected.
        let invalidInitResults: [ACPJSONValue] = [
            .object([:]),
            .object(["protocolVersion": .null]),
            .object(["protocolVersion": .int(0)]),
            .object(["protocolVersion": .int(2)]),
            .object(["protocolVersion": .int(99)]),
            .object(["protocolVersion": .string("1")]),
            .object(["protocolVersion": .bool(true)]),
        ]
        for candidate in invalidInitResults {
            XCTAssertThrowsError(try ACPHandshakeParser.parseInitializeResult(candidate)) { error in
                XCTAssertEqual(error as? ACPHandshakeError, .invalidInitializeResult)
            }
        }

        // Wrongly typed modelId / currentModelId fields must be rejected.
        let invalidModelResults: [ACPJSONValue] = [
            .object(["modelId": .int(1)]),
            .object(["modelId": .null]),
            .object(["modelId": .bool(true)]),
            .object(["modelId": .array([])]),
            .object(["currentModelId": .int(42)]),
            .object(["currentModelId": .null]),
            .object(["currentModelId": .object([:])]),
            .string("gemini-helium-medium"),
        ]
        for candidate in invalidModelResults {
            XCTAssertThrowsError(try ACPHandshakeParser.validateSetModelResult(candidate)) { error in
                XCTAssertEqual(error as? ACPHandshakeError, .invalidSetModelResult)
            }
        }
    }

    func testDecoderRecordsFrameStartTagAcrossSplitChunksAndBlankLines() throws {
        var decoder = ACPFrameDecoder(maxFrameBytes: 4096)

        // Partial frame begins at tag 1, receives more bytes at tag 2, finishes at tag 2 alongside a second frame.
        let part1 = "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\","
        let part2 = "\"params\":{\"sessionId\":\"s1\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"hello\"}}}}"
        let secondLine = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"stopReason\":\"end_turn\"}}\n"

        XCTAssertEqual(try decoder.append(Data(part1.utf8), arrivalTag: 1), [])
        XCTAssertEqual(decoder.bufferedByteCount, part1.utf8.count)

        XCTAssertEqual(try decoder.append(Data(part2.utf8), arrivalTag: 2), [])
        XCTAssertEqual(decoder.bufferedByteCount, part1.utf8.count + part2.utf8.count)

        let decoded1 = try decoder.append(Data(("\n" + secondLine).utf8), arrivalTag: 2)
        XCTAssertEqual(decoded1.count, 2)
        XCTAssertEqual(decoded1[0].startTag, 1)
        XCTAssertEqual(decoded1[1].startTag, 2)
        XCTAssertEqual(decoder.bufferedByteCount, 0)

        // A lone CR followed by LF is a blank line and must NOT taint the next frame's startTag.
        XCTAssertEqual(try decoder.append(Data("\r".utf8), arrivalTag: 3), [])
        XCTAssertEqual(decoder.bufferedByteCount, 1)
        let decodedAfterBlankCRLF = try decoder.append(Data(("\n" + secondLine).utf8), arrivalTag: 4)
        XCTAssertEqual(decodedAfterBlankCRLF.count, 1)
        XCTAssertEqual(decodedAfterBlankCRLF[0].startTag, 4)

        // A real frame terminated by CR in tag 5 and LF in tag 6 preserves startTag 5.
        let bodyOnly = "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"stopReason\":\"end_turn\"}}"
        XCTAssertEqual(try decoder.append(Data((bodyOnly + "\r").utf8), arrivalTag: 5), [])
        let decodedCRSplit = try decoder.append(Data("\n".utf8), arrivalTag: 6)
        XCTAssertEqual(decodedCRSplit.count, 1)
        XCTAssertEqual(decodedCRSplit[0].startTag, 5)

        // reset() clears buffered startTag state.
        XCTAssertEqual(try decoder.append(Data(part1.utf8), arrivalTag: 7), [])
        decoder.reset()
        XCTAssertEqual(decoder.bufferedByteCount, 0)
        let decodedAfterReset = try decoder.append(Data(secondLine.utf8), arrivalTag: 8)
        XCTAssertEqual(decodedAfterReset.count, 1)
        XCTAssertEqual(decodedAfterReset[0].startTag, 8)
    }
}
