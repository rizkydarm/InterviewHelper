import Foundation
import XCTest
@testable import NoteCore

final class TinyASREventsTests: XCTestCase {
    func testPinnedEOUScoresDoNotCreateOrDiscardCommits() {
        var mapper = TinyASRTranscriptMapper(generation: 1, streamTimeOffset: .seconds(1))
        for score in [0.1, 0.5, 0.9] {
            XCTAssertTrue(mapper.ingest([.eou(at: 0.48, probability: score)]).isEmpty)
            XCTAssertEqual(mapper.lastEOU?.indicatesSentenceEnd, score > 0.5)
            XCTAssertEqual(mapper.currentSegmentID, 1)
        }

        let finals = mapper.ingest([
            .commit([TinyASRWord(text: "前半", start: 0.1, end: 0.4)]),
            .eou(at: 0.9, probability: 0.1),
            .commit([TinyASRWord(text: "後半ですか？", start: 0.5, end: 0.8)]),
        ])
        XCTAssertEqual(finals.map(\.segmentID), [1, 2])
        XCTAssertEqual(finals.map(\.range), [
            .milliseconds(1100) ..< .milliseconds(1400),
            .milliseconds(1500) ..< .milliseconds(1800),
        ])
        XCTAssertTrue(finals.allSatisfy(\.isFinal))
    }

    func testParsesValidPinnedSchemaEventsAndJoinRules() throws {
        let json = #"""
        [
          {"type":"partial","open":[{"text":"月面","start":0.10,"end":0.40,"join":true}],"tail":[{"text":"図書館では","start":0.40,"end":0.95,"join":true}]},
          {"type":"eou","at":1.20,"p":0.935},
          {"type":"commit","words":[
            {"text":"月面","start":0.10,"end":0.40},
            {"text":"図書館では","start":0.40,"end":0.95,"join":true},
            {"text":"どんな工夫をしましたか？","start":0.95,"end":1.80,"join":true}
          ]},
          {"type":"replace","words":[{"text":"Hello,","start":0.00,"end":0.50},{"text":"world!","start":0.50,"end":0.90}]}
        ]
        """#

        let events = try TinyASREventParser.parse(jsonString: json)
        XCTAssertEqual(events.count, 4)

        guard case .partial(let open, let tail) = events[0] else {
            return XCTFail("Expected partial event")
        }
        XCTAssertEqual(TinyASRWord.joinText(open + tail), "月面図書館では")

        guard case .eou(let at, let p) = events[1] else {
            return XCTFail("Expected eou event")
        }
        XCTAssertEqual(at, 1.20, accuracy: 0.0001)
        XCTAssertEqual(p, 0.935, accuracy: 0.0001)

        guard case .commit(let commitWords) = events[2] else {
            return XCTFail("Expected commit event")
        }
        XCTAssertEqual(TinyASRWord.joinText(commitWords), "月面図書館ではどんな工夫をしましたか？")

        guard case .replace(let replaceWords) = events[3] else {
            return XCTFail("Expected replace event")
        }
        XCTAssertEqual(TinyASRWord.joinText(replaceWords), "Hello, world!")
    }

    func testParsesEmptyEventArrayAndIntegerTimestamps() throws {
        XCTAssertEqual(try TinyASREventParser.parse(jsonString: "[]"), [])

        let intTimestampJSON = #"[{"type":"commit","words":[{"text":"ok","start":0,"end":1}]},{"type":"eou","at":2,"p":1}]"#
        let events = try TinyASREventParser.parse(jsonString: intTimestampJSON)
        XCTAssertEqual(
            events,
            [
                .commit([TinyASRWord(text: "ok", start: 0.0, end: 1.0, join: false)]),
                .eou(at: 2.0, probability: 1.0),
            ]
        )
    }

    func testRejectsMalformedAndSchemaDriftedPayloads() {
        XCTAssertThrowsError(try TinyASREventParser.parse(jsonData: Data([0xFF, 0xFE]))) { error in
            XCTAssertEqual(error as? TinyASREventSchemaError, .invalidUTF8)
        }
        XCTAssertThrowsError(try TinyASREventParser.parse(jsonString: "not-json")) { error in
            XCTAssertEqual(error as? TinyASREventSchemaError, .invalidJSON)
        }
        XCTAssertThrowsError(try TinyASREventParser.parse(jsonString: "{}")) { error in
            XCTAssertEqual(error as? TinyASREventSchemaError, .expectedArray)
        }
        XCTAssertThrowsError(try TinyASREventParser.parse(jsonString: #"[123]"#)) { error in
            XCTAssertEqual(error as? TinyASREventSchemaError, .invalidEventObject)
        }
        XCTAssertThrowsError(try TinyASREventParser.parse(jsonString: #"[{"words":[]}]"#)) { error in
            XCTAssertEqual(error as? TinyASREventSchemaError, .missingField("type"))
        }
        XCTAssertThrowsError(try TinyASREventParser.parse(jsonString: #"[{"type":"unknown"}]"#)) { error in
            XCTAssertEqual(error as? TinyASREventSchemaError, .unknownEventType("unknown"))
        }
        XCTAssertThrowsError(try TinyASREventParser.parse(jsonString: #"[{"type":"commit"}]"#)) { error in
            XCTAssertEqual(error as? TinyASREventSchemaError, .missingField("words"))
        }
        XCTAssertThrowsError(try TinyASREventParser.parse(jsonString: #"[{"type":"partial","open":[]}]"#)) { error in
            XCTAssertEqual(error as? TinyASREventSchemaError, .missingField("tail"))
        }
        XCTAssertThrowsError(
            try TinyASREventParser.parse(jsonString: #"[{"type":"commit","words":[{"text":"x","start":1.5,"end":1.0}]}]"#)
        ) { error in
            XCTAssertEqual(error as? TinyASREventSchemaError, .invalidTimestampRange(start: 1.5, end: 1.0))
        }
        XCTAssertThrowsError(
            try TinyASREventParser.parse(jsonString: #"[{"type":"commit","words":[{"text":"x","start":0.0,"end":1.0,"join":"yes"}]}]"#)
        ) { error in
            XCTAssertEqual(error as? TinyASREventSchemaError, .invalidFieldType("join"))
        }
        XCTAssertThrowsError(
            try TinyASREventParser.parse(jsonString: #"[{"type":"eou","at":1.0,"p":1.5}]"#)
        ) { error in
            XCTAssertEqual(error as? TinyASREventSchemaError, .invalidProbability(1.5))
        }
        XCTAssertThrowsError(
            try TinyASREventParser.parse(jsonString: #"[{"type":"eou","at":-0.1,"p":0.8}]"#)
        ) { error in
            XCTAssertEqual(error as? TinyASREventSchemaError, .invalidTimestamp(-0.1))
        }
    }

    func testMapperTracksSegmentIdentityEOUStreamOffsetAndSingleFinalPerSegment() throws {
        var mapper = TinyASRTranscriptMapper(generation: 7, streamTimeOffset: .seconds(10))

        // 1. Two partials revise the same open segment ID 1.
        let p1 = mapper.ingest([
            .partial(
                open: [TinyASRWord(text: "強みは", start: 0.2, end: 0.7)],
                tail: []
            ),
        ])
        let p2 = mapper.ingest([
            .partial(
                open: [TinyASRWord(text: "強みは", start: 0.2, end: 0.7)],
                tail: [TinyASRWord(text: "何ですか", start: 0.7, end: 1.3, join: true)]
            ),
        ])
        XCTAssertEqual(p1.count, 1)
        XCTAssertEqual(p2.count, 1)
        XCTAssertEqual(p1[0].generation, 7)
        XCTAssertEqual(p1[0].segmentID, 1)
        XCTAssertFalse(p1[0].isFinal)
        XCTAssertEqual(p2[0].segmentID, 1)
        XCTAssertEqual(p2[0].text, "強みは何ですか")
        XCTAssertEqual(p2[0].range, Duration.milliseconds(10_200)..<Duration.milliseconds(11_300))

        // 2. EOU + Commit finalizes segment ID 1 once and advances to segment ID 2.
        let committed = mapper.ingest([
            .eou(at: 1.5, probability: 0.91),
            .commit([
                TinyASRWord(text: "強みは", start: 0.2, end: 0.7),
                TinyASRWord(text: "何ですか？", start: 0.7, end: 1.5, join: true),
            ]),
            // Replace after commit must not emit a duplicate final.
            .replace([TinyASRWord(text: "強みは何ですか？", start: 0.2, end: 1.5)]),
        ])
        XCTAssertEqual(committed.count, 1)
        XCTAssertEqual(committed[0].segmentID, 1)
        XCTAssertTrue(committed[0].isFinal)
        XCTAssertEqual(committed[0].text, "強みは何ですか？")
        XCTAssertEqual(committed[0].range, Duration.milliseconds(10_200)..<Duration.milliseconds(11_500))
        XCTAssertEqual(mapper.currentSegmentID, 2)
        XCTAssertEqual(mapper.lastEOU?.indicatesSentenceEnd, true)
        XCTAssertEqual(mapper.lastEOU?.at, Duration.milliseconds(11_500))

        // 3. Advance stream offset across a gap and commit segment ID 2 with preserved stream-relative range.
        mapper.advanceStreamTimeOffset(to: .seconds(25))
        let second = mapper.ingest([
            .commit([
                TinyASRWord(text: "次の質問です。", start: 0.0, end: 1.0),
            ]),
        ])
        XCTAssertEqual(second.count, 1)
        XCTAssertEqual(second[0].segmentID, 2)
        XCTAssertEqual(second[0].range, Duration.seconds(25)..<Duration.seconds(26))
        XCTAssertEqual(mapper.currentSegmentID, 3)

        // 4. Verify compatibility with shared QuestionDetector.
        var detector = QuestionDetector()
        let t0 = ContinuousClock().now
        _ = detector.ingestAudioActivity(
            range: Duration.milliseconds(10_200)..<Duration.milliseconds(11_500),
            isSpeechActive: true,
            at: t0
        )
        let outcome = detector.ingestFinalOutcome(committed[0].transcriptSegment, at: t0.advanced(by: .milliseconds(100)))
        XCTAssertEqual(outcome.acceptedSegment?.text, "強みは何ですか？")
        let detected = detector.ingestAudioActivityBatch(
            range: Duration.milliseconds(11_500)..<Duration.milliseconds(12_100),
            isSpeechActive: false,
            observedAt: t0.advanced(by: .milliseconds(600)),
            detectedAt: t0.advanced(by: .milliseconds(650))
        )
        XCTAssertEqual(detected.count, 1)
        XCTAssertEqual(detected[0].segment.text, "強みは何ですか？")
    }

    func testLocaleNormalizerAcceptsJapaneseAndRejectsListsOrOtherLocales() {
        XCTAssertEqual(TinyASRLocaleNormalizer.japaneseLanguageCode(for: "ja-JP"), "ja")
        XCTAssertEqual(TinyASRLocaleNormalizer.japaneseLanguageCode(for: "ja_JP"), "ja")
        XCTAssertEqual(TinyASRLocaleNormalizer.japaneseLanguageCode(for: "JA"), "ja")
        XCTAssertNil(TinyASRLocaleNormalizer.japaneseLanguageCode(for: ""))
        XCTAssertNil(TinyASRLocaleNormalizer.japaneseLanguageCode(for: "en-US"))
        XCTAssertNil(TinyASRLocaleNormalizer.japaneseLanguageCode(for: "ja,en"))
        XCTAssertNil(TinyASRLocaleNormalizer.japaneseLanguageCode(for: "ja-US"))
    }

    func testPinnedConstantsMatchContract() {
        XCTAssertEqual(TinyASRContractVersion.expectedAPIVersion, 10)
        XCTAssertEqual(TinyASRContractVersion.requiredPCMFormat, .tinyASR16kMonoFloat32)
        XCTAssertEqual(TinyASRContractVersion.pinnedCommit.count, 40)
        XCTAssertEqual(TinyASRContractVersion.pinnedHeaderSHA256.count, 64)
        XCTAssertEqual(TinyASRContractVersion.pinnedCargoLockSHA256.count, 64)
        XCTAssertEqual(TinyASRContractVersion.pinnedTarget, "aarch64-apple-darwin")
        XCTAssertEqual(TinyASRContractVersion.pinnedFeatures, "c-api")
        XCTAssertEqual(TinyASRContractVersion.pinnedDeploymentTarget, "26.0")
    }
}
