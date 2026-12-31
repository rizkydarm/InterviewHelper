import Foundation
import XCTest
import NoteCore

@available(macOS 13.0, *)
final class QuestionDetectorTests: XCTestCase {
    private func assertSendableAndEquatable<T: Sendable & Equatable>(_: T.Type) {}

    func testPublicTypesConformances() {
        assertSendableAndEquatable(TranscriptSegment.self)
        assertSendableAndEquatable(DetectedQuestion.self)
        assertSendableAndEquatable(QuestionDetector.Configuration.self)
        assertSendableAndEquatable(QuestionDetector.FinalIngestOutcome.self)
    }

    func testJapaneseQuestionEndingsAndNonQuestions() {
        let questions = [
            "月面図書館ではどんな工夫をしましたか？",
            "月面図書館ではどんな工夫をしましたか?",
            "前職での役割は何ですか",
            "チームの課題はどう解決しますか。",
            "その点についてはいかがでしょうか。",
            "設計で一番苦労した点は何でしたか",
            "もう少し具体的に教えていただけますか",
            "強みについて教えてください。",
            "志望動機をお聞かせください。",
            "これまでの経歴をお話しください",
            "自己紹介をお願いします。",
            "ご経歴についてお願いいたします。",
            "構成を説明してください",
            "工夫した点を挙げてください。",
            "もう一度確認しませんか",
            "次の質問に進みましょうか。",
            "Tell me about your lunar project?",
            "「一番の成果は何ですか？」",
        ]

        for text in questions {
            XCTAssertTrue(
                QuestionDetector.isQuestionEnding(text),
                "Expected question ending for: \(text)"
            )
        }

        let nonQuestions = [
            "",
            "   ",
            "月面図書館のプロジェクトについて、",
            "前職ではチームリーダーを担当していて、",
            "ありがとうございます。",
            "承知しました。",
            "なるほど、よく分かりました。",
            "では次の話題に移ります。",
            "具体的には返却箱の設計ですが",
            "もしよろしければ、",
            "えーと、",
            "工夫した点ですか、",
        ]

        for text in nonQuestions {
            XCTAssertFalse(
                QuestionDetector.isQuestionEnding(text),
                "Did not expect question ending for: \(text)"
            )
        }
    }

    func testVolatileNeverTriggersMatchingAndPreservesOriginalText() {
        var detector = QuestionDetector()
        let origin = ContinuousClock().now

        let volatile = TranscriptSegment(
            text: "月面図書館ではどんな工夫をしましたか？",
            range: Duration.zero..<Duration.seconds(2)
        )
        XCTAssertEqual(detector.ingestVolatile(volatile), volatile)
        XCTAssertNil(detector.ingestVolatile(TranscriptSegment(text: "   ", range: Duration.zero..<Duration.seconds(1))))

        // Even with 1 second of audio silence after volatile preview, no question is detected.
        XCTAssertNil(
            detector.ingestAudioActivity(
                range: Duration.zero..<Duration.seconds(2),
                isSpeechActive: true,
                at: origin.advanced(by: .seconds(2))
            )
        )
        XCTAssertNil(
            detector.ingestAudioActivity(
                range: Duration.seconds(2)..<Duration.seconds(3),
                isSpeechActive: false,
                at: origin.advanced(by: .seconds(3))
            )
        )
    }

    func testSilenceThresholdRequiresAudioActivityNotCallbackGap() {
        var detector = QuestionDetector()
        let origin = ContinuousClock().now

        // Active speech from 0s to 2s.
        XCTAssertNil(
            detector.ingestAudioActivity(
                range: Duration.zero..<Duration.seconds(2),
                isSpeechActive: true,
                at: origin.advanced(by: .seconds(2))
            )
        )

        // Final arrives 800ms later on the wall/monotonic clock, but no silent audio buffers arrived yet.
        let segment = TranscriptSegment(
            text: "強みを教えてください。",
            range: Duration.zero..<Duration.seconds(2)
        )
        XCTAssertNil(detector.ingestFinal(segment, at: origin.advanced(by: .milliseconds(2800))))

        // Only 400ms of silent audio -> still below 500ms threshold.
        XCTAssertNil(
            detector.ingestAudioActivity(
                range: Duration.seconds(2)..<Duration.milliseconds(2400),
                isSpeechActive: false,
                at: origin.advanced(by: .milliseconds(3200))
            )
        )

        // Reaching 500ms of silent audio triggers detection and stamps speechEnd vs detectedEnd.
        let detectedAt = origin.advanced(by: .milliseconds(3300))
        let detected = detector.ingestAudioActivity(
            range: Duration.milliseconds(2400)..<Duration.milliseconds(2500),
            isSpeechActive: false,
            at: detectedAt
        )

        XCTAssertEqual(
            detected,
            DetectedQuestion(
                segment: segment,
                speechEnd: origin.advanced(by: .seconds(2)),
                detectedEnd: detectedAt
            )
        )
    }

    func testActiveAudioAfterFinalDelaysDetectionUntilRealSilence() {
        var detector = QuestionDetector()
        let origin = ContinuousClock().now

        XCTAssertNil(
            detector.ingestAudioActivity(
                range: Duration.zero..<Duration.seconds(2),
                isSpeechActive: true,
                at: origin.advanced(by: .seconds(2))
            )
        )
        let segment = TranscriptSegment(
            text: "どんな工夫をしましたか？",
            range: Duration.zero..<Duration.seconds(2)
        )
        XCTAssertNil(detector.ingestFinal(segment, at: origin.advanced(by: .milliseconds(2100))))

        // Interviewer keeps making speech sound until 2.3s.
        XCTAssertNil(
            detector.ingestAudioActivity(
                range: Duration.seconds(2)..<Duration.milliseconds(2300),
                isSpeechActive: true,
                at: origin.advanced(by: .milliseconds(2300))
            )
        )

        // Silent audio until 2.7s is only 400ms after 2.3s -> must not emit yet.
        XCTAssertNil(
            detector.ingestAudioActivity(
                range: Duration.milliseconds(2300)..<Duration.milliseconds(2700),
                isSpeechActive: false,
                at: origin.advanced(by: .milliseconds(2700))
            )
        )

        // Silent audio reaches 2.8s (500ms after 2.3s speech activity) -> emits now.
        let detectedAt = origin.advanced(by: .milliseconds(2800))
        let detected = detector.ingestAudioActivity(
            range: Duration.milliseconds(2700)..<Duration.milliseconds(2800),
            isSpeechActive: false,
            at: detectedAt
        )
        XCTAssertEqual(detected?.segment, segment)
        XCTAssertEqual(detected?.speechEnd, origin.advanced(by: .milliseconds(2300)))
        XCTAssertEqual(detected?.detectedEnd, detectedAt)
    }

    func testPauseInsideSentenceMergesAdjacentFinalRanges() {
        var detector = QuestionDetector()
        let origin = ContinuousClock().now

        // First clause with trailing comma (incomplete thought).
        XCTAssertNil(
            detector.ingestAudioActivity(
                range: Duration.zero..<Duration.milliseconds(1500),
                isSpeechActive: true,
                at: origin.advanced(by: .milliseconds(1500))
            )
        )
        XCTAssertNil(
            detector.ingestFinal(
                TranscriptSegment(
                    text: "月面図書館のプロジェクトで、",
                    range: Duration.zero..<Duration.milliseconds(1500)
                ),
                at: origin.advanced(by: .milliseconds(1600))
            )
        )

        // 700ms intra-sentence pause (> 500ms silence threshold!) must NOT trigger early.
        XCTAssertNil(
            detector.ingestAudioActivity(
                range: Duration.milliseconds(1500)..<Duration.milliseconds(2200),
                isSpeechActive: false,
                at: origin.advanced(by: .milliseconds(2200))
            )
        )

        // Second clause completes the question.
        XCTAssertNil(
            detector.ingestAudioActivity(
                range: Duration.milliseconds(2200)..<Duration.milliseconds(3600),
                isSpeechActive: true,
                at: origin.advanced(by: .milliseconds(3600))
            )
        )
        XCTAssertNil(
            detector.ingestFinal(
                TranscriptSegment(
                    text: "どんな工夫をしましたか？",
                    range: Duration.milliseconds(2200)..<Duration.milliseconds(3600)
                ),
                at: origin.advanced(by: .milliseconds(3700))
            )
        )

        // 500ms silence after completed sentence emits the merged utterance.
        let detectedAt = origin.advanced(by: .milliseconds(4100))
        let detected = detector.ingestAudioActivity(
            range: Duration.milliseconds(3600)..<Duration.milliseconds(4100),
            isSpeechActive: false,
            at: detectedAt
        )

        XCTAssertEqual(
            detected,
            DetectedQuestion(
                segment: TranscriptSegment(
                    text: "月面図書館のプロジェクトで、どんな工夫をしましたか？",
                    range: Duration.zero..<Duration.milliseconds(3600)
                ),
                speechEnd: origin.advanced(by: .milliseconds(3600)),
                detectedEnd: detectedAt
            )
        )
    }

    func testLongSilenceBetweenUnrelatedStatementAndNewQuestionDoesNotMerge() {
        var detector = QuestionDetector()
        let origin = ContinuousClock().now

        XCTAssertNil(
            detector.ingestAudioActivity(
                range: Duration.zero..<Duration.seconds(1),
                isSpeechActive: true,
                at: origin.advanced(by: .seconds(1))
            )
        )
        XCTAssertNil(
            detector.ingestFinal(
                TranscriptSegment(text: "ありがとうございます。", range: Duration.zero..<Duration.seconds(1)),
                at: origin.advanced(by: .milliseconds(1100))
            )
        )

        // 4 seconds of silence (> default 2s maxMergeGap).
        XCTAssertNil(
            detector.ingestAudioActivity(
                range: Duration.seconds(1)..<Duration.seconds(5),
                isSpeechActive: false,
                at: origin.advanced(by: .seconds(5))
            )
        )

        // New question starts at 5s.
        XCTAssertNil(
            detector.ingestAudioActivity(
                range: Duration.seconds(5)..<Duration.seconds(7),
                isSpeechActive: true,
                at: origin.advanced(by: .seconds(7))
            )
        )
        XCTAssertNil(
            detector.ingestFinal(
                TranscriptSegment(text: "自己紹介をお願いします。", range: Duration.seconds(5)..<Duration.seconds(7)),
                at: origin.advanced(by: .milliseconds(7100))
            )
        )

        let detectedAt = origin.advanced(by: .milliseconds(7500))
        let detected = detector.ingestAudioActivity(
            range: Duration.seconds(7)..<Duration.milliseconds(7500),
            isSpeechActive: false,
            at: detectedAt
        )

        XCTAssertEqual(
            detected?.segment,
            TranscriptSegment(text: "自己紹介をお願いします。", range: Duration.seconds(5)..<Duration.seconds(7))
        )
    }

    func testRepeatedCallbacksAreDeduplicatedByRangeAndNormalizedText() {
        var detector = QuestionDetector()
        let origin = ContinuousClock().now

        let original = TranscriptSegment(
            text: "月面図書館ではどんな工夫をしましたか？",
            range: Duration.seconds(1)..<Duration.seconds(3)
        )

        // Speech + silence already observed up to 3.6s before final arrives (recognition latency).
        XCTAssertNil(
            detector.ingestAudioActivity(
                range: Duration.seconds(1)..<Duration.seconds(3),
                isSpeechActive: true,
                at: origin.advanced(by: .seconds(3))
            )
        )
        XCTAssertNil(
            detector.ingestAudioActivity(
                range: Duration.seconds(3)..<Duration.milliseconds(3600),
                isSpeechActive: false,
                at: origin.advanced(by: .milliseconds(3600))
            )
        )

        let detectedAt = origin.advanced(by: .milliseconds(3750))
        let firstOutcome = detector.ingestFinalOutcome(original, at: detectedAt)
        XCTAssertEqual(firstOutcome.acceptedSegment, original)
        XCTAssertEqual(
            firstOutcome.detectedQuestion,
            DetectedQuestion(
                segment: original,
                speechEnd: origin.advanced(by: .seconds(3)),
                detectedEnd: detectedAt
            )
        )

        // Exact repeated callback for the same range.
        let exactDup = detector.ingestFinalOutcome(original, at: origin.advanced(by: .milliseconds(3800)))
        XCTAssertNil(exactDup.acceptedSegment)
        XCTAssertNil(exactDup.detectedQuestion)

        // Punctuation/whitespace variant over the exact same range.
        let normalizedDup = detector.ingestFinalOutcome(
            TranscriptSegment(
                text: "月面図書館では どんな工夫をしましたか?",
                range: Duration.seconds(1)..<Duration.seconds(3)
            ),
            at: origin.advanced(by: .milliseconds(3850))
        )
        XCTAssertNil(normalizedDup.acceptedSegment)
        XCTAssertNil(normalizedDup.detectedQuestion)

        // Contained sub-range callback with identical normalized text is dropped as a duplicate.
        let subRangeSameTextDup = detector.ingestFinalOutcome(
            TranscriptSegment(
                text: "月面図書館ではどんな工夫をしましたか",
                range: Duration.milliseconds(1100)..<Duration.milliseconds(2900)
            ),
            at: origin.advanced(by: .milliseconds(3900))
        )
        XCTAssertNil(subRangeSameTextDup.acceptedSegment)
        XCTAssertNil(subRangeSameTextDup.detectedQuestion)

        // Overlapping range with identical normalized text.
        let overlappingDup = detector.ingestFinalOutcome(
            TranscriptSegment(
                text: "月面図書館ではどんな工夫をしましたか",
                range: Duration.milliseconds(1200)..<Duration.milliseconds(3100)
            ),
            at: origin.advanced(by: .milliseconds(3950))
        )
        XCTAssertNil(overlappingDup.acceptedSegment)
        XCTAssertNil(overlappingDup.detectedQuestion)

        // Contained sub-range with DIFFERENT normalized text is NOT dropped (requires normalized text equality).
        let differentTextContained = TranscriptSegment(
            text: "別の質問をしてもいいですか？",
            range: Duration.seconds(2)..<Duration.seconds(3)
        )
        let acceptedDifferent = detector.ingestFinalOutcome(
            differentTextContained,
            at: origin.advanced(by: .milliseconds(3960))
        )
        XCTAssertEqual(acceptedDifferent.acceptedSegment, differentTextContained)
    }

    func testGenuineRepeatInNewRangeIsEligible() {
        var detector = QuestionDetector()
        let origin = ContinuousClock().now

        let firstSegment = TranscriptSegment(
            text: "強みを教えてください。",
            range: Duration.zero..<Duration.seconds(2)
        )
        XCTAssertNil(
            detector.ingestAudioActivity(
                range: Duration.zero..<Duration.seconds(2),
                isSpeechActive: true,
                at: origin.advanced(by: .seconds(2))
            )
        )
        XCTAssertNil(detector.ingestFinal(firstSegment, at: origin.advanced(by: .milliseconds(2100))))
        let firstDetected = detector.ingestAudioActivity(
            range: Duration.seconds(2)..<Duration.milliseconds(2500),
            isSpeechActive: false,
            at: origin.advanced(by: .milliseconds(2500))
        )
        XCTAssertEqual(firstDetected?.segment, firstSegment)

        // Later genuine repeat of the exact same wording in a new disjoint range [8s, 10s).
        let repeatSegment = TranscriptSegment(
            text: "強みを教えてください。",
            range: Duration.seconds(8)..<Duration.seconds(10)
        )
        XCTAssertNil(
            detector.ingestAudioActivity(
                range: Duration.seconds(8)..<Duration.seconds(10),
                isSpeechActive: true,
                at: origin.advanced(by: .seconds(10))
            )
        )
        XCTAssertNil(detector.ingestFinal(repeatSegment, at: origin.advanced(by: .milliseconds(10100))))
        let secondDetectedAt = origin.advanced(by: .milliseconds(10500))
        let secondDetected = detector.ingestAudioActivity(
            range: Duration.seconds(10)..<Duration.milliseconds(10500),
            isSpeechActive: false,
            at: secondDetectedAt
        )

        XCTAssertEqual(
            secondDetected,
            DetectedQuestion(
                segment: repeatSegment,
                speechEnd: origin.advanced(by: .seconds(10)),
                detectedEnd: secondDetectedAt
            )
        )
    }

    func testSupersetFinalRefinementDoesNotDuplicatePrefixText() {
        var detector = QuestionDetector()
        let origin = ContinuousClock().now

        // Initial partial final followed by recognizer re-emitting an expanded final over the same origin.
        XCTAssertNil(
            detector.ingestFinal(
                TranscriptSegment(text: "月面図書館では", range: Duration.zero..<Duration.seconds(1)),
                at: origin.advanced(by: .seconds(1))
            )
        )
        XCTAssertNil(
            detector.ingestFinal(
                TranscriptSegment(
                    text: "月面図書館ではどんな工夫をしましたか？",
                    range: Duration.zero..<Duration.seconds(2)
                ),
                at: origin.advanced(by: .seconds(2))
            )
        )

        // Duplicate of earlier part before emission is ignored.
        let dupPart = detector.ingestFinalOutcome(
            TranscriptSegment(text: "月面図書館では", range: Duration.zero..<Duration.seconds(1)),
            at: origin.advanced(by: .milliseconds(2050))
        )
        XCTAssertNil(dupPart.acceptedSegment)

        let detectedAt = origin.advanced(by: .milliseconds(2500))
        let detected = detector.ingestAudioActivity(
            range: Duration.seconds(2)..<Duration.milliseconds(2500),
            isSpeechActive: false,
            at: detectedAt
        )

        XCTAssertEqual(
            detected?.segment,
            TranscriptSegment(
                text: "月面図書館ではどんな工夫をしましたか？",
                range: Duration.zero..<Duration.seconds(2)
            )
        )
    }

    func testResetClearsPendingAndDeduplicationState() {
        var detector = QuestionDetector()
        let origin = ContinuousClock().now

        let seg = TranscriptSegment(text: "強みを教えてください。", range: Duration.zero..<Duration.seconds(2))
        XCTAssertNil(
            detector.ingestAudioActivity(
                range: Duration.zero..<Duration.seconds(2),
                isSpeechActive: true,
                at: origin.advanced(by: .seconds(2))
            )
        )
        XCTAssertNil(detector.ingestFinal(seg, at: origin.advanced(by: .milliseconds(2100))))
        XCTAssertNotNil(
            detector.ingestAudioActivity(
                range: Duration.seconds(2)..<Duration.milliseconds(2500),
                isSpeechActive: false,
                at: origin.advanced(by: .milliseconds(2500))
            )
        )

        detector.reset()

        // After reset (e.g., new stream generation starting at 0s), the same range [0, 2s) is accepted again.
        let newOrigin = origin.advanced(by: .seconds(10))
        XCTAssertNil(
            detector.ingestAudioActivity(
                range: Duration.zero..<Duration.seconds(2),
                isSpeechActive: true,
                at: newOrigin.advanced(by: .seconds(2))
            )
        )
        XCTAssertNil(detector.ingestFinal(seg, at: newOrigin.advanced(by: .milliseconds(2100))))
        let detected = detector.ingestAudioActivity(
            range: Duration.seconds(2)..<Duration.milliseconds(2500),
            isSpeechActive: false,
            at: newOrigin.advanced(by: .milliseconds(2500))
        )
        XCTAssertEqual(detected?.segment, seg)
    }

    func testCompletedStatementsSeparatedBySilenceDoNotChainIntoLaterQuestion() {
        var detector = QuestionDetector()
        let origin = ContinuousClock().now

        // Statement 1: completed Japanese full stop + 1s silence (< 2s maxMergeGap).
        XCTAssertNil(
            detector.ingestAudioActivity(
                range: Duration.zero..<Duration.seconds(1),
                isSpeechActive: true,
                at: origin.advanced(by: .seconds(1))
            )
        )
        XCTAssertNil(
            detector.ingestFinal(
                TranscriptSegment(text: "ありがとうございます。", range: Duration.zero..<Duration.seconds(1)),
                at: origin.advanced(by: .milliseconds(1050))
            )
        )
        XCTAssertNil(
            detector.ingestAudioActivity(
                range: Duration.seconds(1)..<Duration.seconds(2),
                isSpeechActive: false,
                at: origin.advanced(by: .seconds(2))
            )
        )

        // Statement 2: another completed statement + 1s silence.
        XCTAssertNil(
            detector.ingestAudioActivity(
                range: Duration.seconds(2)..<Duration.seconds(3),
                isSpeechActive: true,
                at: origin.advanced(by: .seconds(3))
            )
        )
        XCTAssertNil(
            detector.ingestFinal(
                TranscriptSegment(text: "承知しました。", range: Duration.seconds(2)..<Duration.seconds(3)),
                at: origin.advanced(by: .milliseconds(3050))
            )
        )
        XCTAssertNil(
            detector.ingestAudioActivity(
                range: Duration.seconds(3)..<Duration.seconds(4),
                isSpeechActive: false,
                at: origin.advanced(by: .seconds(4))
            )
        )

        // Statement 3: unpunctuated completed polite statement + 1s silence.
        XCTAssertNil(
            detector.ingestAudioActivity(
                range: Duration.seconds(4)..<Duration.seconds(5),
                isSpeechActive: true,
                at: origin.advanced(by: .seconds(5))
            )
        )
        XCTAssertNil(
            detector.ingestFinal(
                TranscriptSegment(text: "なるほどよく分かりました", range: Duration.seconds(4)..<Duration.seconds(5)),
                at: origin.advanced(by: .milliseconds(5050))
            )
        )
        XCTAssertNil(
            detector.ingestAudioActivity(
                range: Duration.seconds(5)..<Duration.seconds(6),
                isSpeechActive: false,
                at: origin.advanced(by: .seconds(6))
            )
        )

        // Actual interview question starts at 6s.
        XCTAssertNil(
            detector.ingestAudioActivity(
                range: Duration.seconds(6)..<Duration.seconds(8),
                isSpeechActive: true,
                at: origin.advanced(by: .seconds(8))
            )
        )
        XCTAssertNil(
            detector.ingestFinal(
                TranscriptSegment(text: "強みは何ですか？", range: Duration.seconds(6)..<Duration.seconds(8)),
                at: origin.advanced(by: .milliseconds(8050))
            )
        )
        let detectedAt = origin.advanced(by: .milliseconds(8500))
        let detected = detector.ingestAudioActivity(
            range: Duration.seconds(8)..<Duration.milliseconds(8500),
            isSpeechActive: false,
            at: detectedAt
        )

        XCTAssertEqual(
            detected,
            DetectedQuestion(
                segment: TranscriptSegment(text: "強みは何ですか？", range: Duration.seconds(6)..<Duration.seconds(8)),
                speechEnd: origin.advanced(by: .seconds(8)),
                detectedEnd: detectedAt
            )
        )
    }

    func testDelayedFinalForQuestionAAfterSpeechBBeginsEmitsBothDistinctQuestionsCleanly() {
        var detector = QuestionDetector()
        let origin = ContinuousClock().now

        // Audio timeline: Question A [0, 2s), qualifying 700ms silence [2s, 2.7s), Speech B [2.7s, 4.5s).
        XCTAssertNil(
            detector.ingestAudioActivity(
                range: Duration.zero..<Duration.seconds(2),
                isSpeechActive: true,
                at: origin.advanced(by: .seconds(2))
            )
        )
        XCTAssertNil(
            detector.ingestAudioActivity(
                range: Duration.seconds(2)..<Duration.milliseconds(2700),
                isSpeechActive: false,
                at: origin.advanced(by: .milliseconds(2700))
            )
        )
        XCTAssertNil(
            detector.ingestAudioActivity(
                range: Duration.milliseconds(2700)..<Duration.milliseconds(4500),
                isSpeechActive: true,
                at: origin.advanced(by: .milliseconds(4500))
            )
        )

        // Delayed final for Question A arrives AFTER Speech B has already begun!
        let questionA = TranscriptSegment(text: "強みは何ですか？", range: Duration.zero..<Duration.seconds(2))
        let detectedAtA = origin.advanced(by: .milliseconds(4600))
        let detectedA = detector.ingestFinal(questionA, at: detectedAtA)
        XCTAssertEqual(
            detectedA,
            DetectedQuestion(
                segment: questionA,
                speechEnd: origin.advanced(by: .seconds(2)),
                detectedEnd: detectedAtA
            )
        )

        // Speech B final arrives and later gets its own 500ms silence -> emits exact Question B only.
        let questionB = TranscriptSegment(text: "志望動機をお聞かせください。", range: Duration.milliseconds(2700)..<Duration.milliseconds(4500))
        XCTAssertNil(detector.ingestFinal(questionB, at: origin.advanced(by: .milliseconds(4700))))
        let detectedAtB = origin.advanced(by: .seconds(5))
        let detectedB = detector.ingestAudioActivity(
            range: Duration.milliseconds(4500)..<Duration.seconds(5),
            isSpeechActive: false,
            at: detectedAtB
        )
        XCTAssertEqual(
            detectedB,
            DetectedQuestion(
                segment: questionB,
                speechEnd: origin.advanced(by: .milliseconds(4500)),
                detectedEnd: detectedAtB
            )
        )
    }

    func testUnfinishedUtteranceChainRespectsMaxUtteranceDurationBound() {
        var detector = QuestionDetector(
            configuration: QuestionDetector.Configuration(
                silenceThreshold: .milliseconds(500),
                maxMergeGap: .seconds(2),
                maxUtteranceDuration: .seconds(4)
            )
        )
        let origin = ContinuousClock().now

        // Unfinished fragment [0, 3s) followed by question [3.5s, 5.5s): combined span 5.5s > 4s maxUtteranceDuration.
        XCTAssertNil(
            detector.ingestAudioActivity(
                range: Duration.zero..<Duration.seconds(3),
                isSpeechActive: true,
                at: origin.advanced(by: .seconds(3))
            )
        )
        XCTAssertNil(
            detector.ingestFinal(
                TranscriptSegment(text: "えーと前の話題について、", range: Duration.zero..<Duration.seconds(3)),
                at: origin.advanced(by: .milliseconds(3100))
            )
        )
        XCTAssertNil(
            detector.ingestAudioActivity(
                range: Duration.seconds(3)..<Duration.milliseconds(3500),
                isSpeechActive: false,
                at: origin.advanced(by: .milliseconds(3500))
            )
        )
        XCTAssertNil(
            detector.ingestAudioActivity(
                range: Duration.milliseconds(3500)..<Duration.milliseconds(5500),
                isSpeechActive: true,
                at: origin.advanced(by: .milliseconds(5500))
            )
        )
        let question = TranscriptSegment(
            text: "どんな工夫をしましたか？",
            range: Duration.milliseconds(3500)..<Duration.milliseconds(5500)
        )
        XCTAssertNil(detector.ingestFinal(question, at: origin.advanced(by: .milliseconds(5600))))
        let detected = detector.ingestAudioActivity(
            range: Duration.milliseconds(5500)..<Duration.seconds(6),
            isSpeechActive: false,
            at: origin.advanced(by: .seconds(6))
        )
        XCTAssertEqual(detected?.segment, question)
    }

    func testDelayedActivitySeparatesSignalObservationTimeFromDetectionInstant() {
        var detector = QuestionDetector()
        let origin = ContinuousClock().now

        let speechObservedAt = origin.advanced(by: .seconds(2))
        XCTAssertNil(
            detector.ingestAudioActivity(
                range: Duration.zero..<Duration.seconds(2),
                isSpeechActive: true,
                observedAt: speechObservedAt,
                detectedAt: speechObservedAt
            )
        )

        let question = TranscriptSegment(text: "強みを教えてください。", range: Duration.zero..<Duration.seconds(2))
        XCTAssertNil(detector.ingestFinal(question, at: origin.advanced(by: .milliseconds(2100))))

        // Qualifying silent buffer captured at 2.5s but queued for 800ms before detector ingests it at 3.3s.
        let silentObservedAt = origin.advanced(by: .milliseconds(2500))
        let detectedAt = origin.advanced(by: .milliseconds(3300))
        let detected = detector.ingestAudioActivity(
            range: Duration.seconds(2)..<Duration.milliseconds(2500),
            isSpeechActive: false,
            observedAt: silentObservedAt,
            detectedAt: detectedAt
        )

        XCTAssertEqual(
            detected,
            DetectedQuestion(
                segment: question,
                speechEnd: speechObservedAt,
                detectedEnd: detectedAt
            )
        )
    }

    func testM5OutOfOrderFinalsAndDelayedInterveningSilenceRetainBothQuestions() {
        let origin = ContinuousClock().now
        let questionA = TranscriptSegment(
            text: "強みは何ですか？",
            range: Duration.zero..<Duration.seconds(2)
        )
        let questionB = TranscriptSegment(
            text: "志望動機をお聞かせください。",
            range: Duration.milliseconds(2700)..<Duration.milliseconds(4500)
        )

        // Order 1: Final A [0, 2), then Final B [2.7, 4.5), then intervening silence [2.0, 2.7), then B silence [4.5, 5.0).
        var detector1 = QuestionDetector()
        var emitted1: [DetectedQuestion] = []
        if let q = detector1.ingestFinal(questionA, at: origin.advanced(by: .milliseconds(2100))) {
            emitted1.append(q)
        }
        if let q = detector1.ingestFinal(questionB, at: origin.advanced(by: .milliseconds(4600))) {
            emitted1.append(q)
        }
        XCTAssertTrue(emitted1.isEmpty)

        let detectedAtA1 = origin.advanced(by: .milliseconds(4700))
        emitted1.append(
            contentsOf: detector1.ingestAudioActivityBatch(
                range: Duration.seconds(2)..<Duration.milliseconds(2700),
                isSpeechActive: false,
                observedAt: origin.advanced(by: .milliseconds(2700)),
                detectedAt: detectedAtA1
            )
        )
        let detectedAtB1 = origin.advanced(by: .seconds(5))
        emitted1.append(
            contentsOf: detector1.ingestAudioActivityBatch(
                range: Duration.milliseconds(4500)..<Duration.seconds(5),
                isSpeechActive: false,
                observedAt: origin.advanced(by: .seconds(5)),
                detectedAt: detectedAtB1
            )
        )

        XCTAssertEqual(emitted1.count, 2)
        XCTAssertEqual(emitted1[0].segment, questionA)
        XCTAssertEqual(emitted1[0].speechEnd, origin.advanced(by: .seconds(2)))
        XCTAssertEqual(emitted1[0].detectedEnd, detectedAtA1)
        XCTAssertEqual(emitted1[1].segment, questionB)
        XCTAssertEqual(emitted1[1].speechEnd, origin.advanced(by: .milliseconds(4500)))
        XCTAssertEqual(emitted1[1].detectedEnd, detectedAtB1)

        // Order 2 (reversed finals): Final B [2.7, 4.5), then Final A [0, 2), then silences.
        var detector2 = QuestionDetector()
        var emitted2: [DetectedQuestion] = []
        if let q = detector2.ingestFinal(questionB, at: origin.advanced(by: .milliseconds(4600))) {
            emitted2.append(q)
        }
        if let q = detector2.ingestFinal(questionA, at: origin.advanced(by: .milliseconds(4650))) {
            emitted2.append(q)
        }
        XCTAssertTrue(emitted2.isEmpty)

        emitted2.append(
            contentsOf: detector2.ingestAudioActivityBatch(
                range: Duration.seconds(2)..<Duration.milliseconds(2700),
                isSpeechActive: false,
                observedAt: origin.advanced(by: .milliseconds(2700)),
                detectedAt: origin.advanced(by: .milliseconds(4700))
            )
        )
        emitted2.append(
            contentsOf: detector2.ingestAudioActivityBatch(
                range: Duration.milliseconds(4500)..<Duration.seconds(5),
                isSpeechActive: false,
                observedAt: origin.advanced(by: .seconds(5)),
                detectedAt: origin.advanced(by: .seconds(5))
            )
        )

        XCTAssertEqual(emitted2.count, 2)
        XCTAssertEqual(emitted2.map(\.segment.text), ["強みは何ですか？", "志望動機をお聞かせください。"])

        // Order 3: Speech B + silence B arrive before intervening silence A -> B emits first without falsely qualifying A, then A emits.
        var detector3 = QuestionDetector()
        var emitted3: [DetectedQuestion] = []
        XCTAssertNil(detector3.ingestFinal(questionA, at: origin.advanced(by: .milliseconds(2100))))
        XCTAssertNil(detector3.ingestFinal(questionB, at: origin.advanced(by: .milliseconds(4600))))
        emitted3.append(
            contentsOf: detector3.ingestAudioActivityBatch(
                range: Duration.milliseconds(2700)..<Duration.milliseconds(4500),
                isSpeechActive: true,
                observedAt: origin.advanced(by: .milliseconds(4500)),
                detectedAt: origin.advanced(by: .milliseconds(4650))
            )
        )
        XCTAssertTrue(emitted3.isEmpty)

        emitted3.append(
            contentsOf: detector3.ingestAudioActivityBatch(
                range: Duration.milliseconds(4500)..<Duration.seconds(5),
                isSpeechActive: false,
                observedAt: origin.advanced(by: .seconds(5)),
                detectedAt: origin.advanced(by: .seconds(5))
            )
        )
        XCTAssertEqual(emitted3.count, 1)
        XCTAssertEqual(emitted3[0].segment, questionB)

        emitted3.append(
            contentsOf: detector3.ingestAudioActivityBatch(
                range: Duration.seconds(2)..<Duration.milliseconds(2700),
                isSpeechActive: false,
                observedAt: origin.advanced(by: .milliseconds(2700)),
                detectedAt: origin.advanced(by: .milliseconds(5100))
            )
        )
        XCTAssertEqual(emitted3.count, 2)
        XCTAssertEqual(emitted3[1].segment, questionA)
        XCTAssertEqual(emitted3[1].speechEnd, origin.advanced(by: .seconds(2)))
    }

    func testM5FiftyMillisecondOverlapRespectsCompletedStatementAndDurationGuards() {
        let origin = ContinuousClock().now

        // 1. 50ms overlap after a completed statement MUST NOT merge the statement into the question.
        var detectorStatement = QuestionDetector()
        var eventsStatement: [DetectedQuestion] = []
        let statement = TranscriptSegment(
            text: "ありがとうございます。",
            range: Duration.zero..<Duration.seconds(1)
        )
        let questionAfterStatement = TranscriptSegment(
            text: "強みは何ですか？",
            range: Duration.milliseconds(950)..<Duration.seconds(3)
        )
        if let q = detectorStatement.ingestFinal(statement, at: origin.advanced(by: .milliseconds(1050))) {
            eventsStatement.append(q)
        }
        if let q = detectorStatement.ingestFinal(questionAfterStatement, at: origin.advanced(by: .milliseconds(3050))) {
            eventsStatement.append(q)
        }
        eventsStatement.append(
            contentsOf: detectorStatement.ingestAudioActivityBatch(
                range: Duration.seconds(3)..<Duration.milliseconds(3500),
                isSpeechActive: false,
                at: origin.advanced(by: .milliseconds(3500))
            )
        )
        XCTAssertEqual(eventsStatement.count, 1)
        XCTAssertEqual(eventsStatement[0].segment, questionAfterStatement)
        XCTAssertEqual(eventsStatement[0].segment.text, "強みは何ですか？")

        // 2. 50ms overlap exceeding maxUtteranceDuration MUST NOT merge the stale unfinished fragment.
        var detectorDuration = QuestionDetector(
            configuration: QuestionDetector.Configuration(
                silenceThreshold: .milliseconds(500),
                maxMergeGap: .seconds(2),
                maxUtteranceDuration: .seconds(4)
            )
        )
        var eventsDuration: [DetectedQuestion] = []
        let staleFragment = TranscriptSegment(
            text: "えーと前の話題について、",
            range: Duration.zero..<Duration.seconds(3)
        )
        let questionAfterFragment = TranscriptSegment(
            text: "どんな工夫をしましたか？",
            range: Duration.milliseconds(2950)..<Duration.seconds(5)
        )
        if let q = detectorDuration.ingestFinal(staleFragment, at: origin.advanced(by: .milliseconds(3050))) {
            eventsDuration.append(q)
        }
        if let q = detectorDuration.ingestFinal(questionAfterFragment, at: origin.advanced(by: .milliseconds(5050))) {
            eventsDuration.append(q)
        }
        eventsDuration.append(
            contentsOf: detectorDuration.ingestAudioActivityBatch(
                range: Duration.seconds(5)..<Duration.milliseconds(5500),
                isSpeechActive: false,
                at: origin.advanced(by: .milliseconds(5500))
            )
        )
        XCTAssertEqual(eventsDuration.count, 1)
        XCTAssertEqual(eventsDuration[0].segment, questionAfterFragment)
        XCTAssertEqual(eventsDuration[0].segment.text, "どんな工夫をしましたか？")

        // 3. 50ms overlap on a genuine unfinished continuation WITHIN maxUtteranceDuration still merges cleanly.
        var detectorValid = QuestionDetector()
        var eventsValid: [DetectedQuestion] = []
        let clause1 = TranscriptSegment(
            text: "月面図書館のプロジェクトで、",
            range: Duration.zero..<Duration.milliseconds(1500)
        )
        let clause2 = TranscriptSegment(
            text: "どんな工夫をしましたか？",
            range: Duration.milliseconds(1450)..<Duration.seconds(3)
        )
        if let q = detectorValid.ingestFinal(clause1, at: origin.advanced(by: .milliseconds(1550))) {
            eventsValid.append(q)
        }
        if let q = detectorValid.ingestFinal(clause2, at: origin.advanced(by: .milliseconds(3050))) {
            eventsValid.append(q)
        }
        eventsValid.append(
            contentsOf: detectorValid.ingestAudioActivityBatch(
                range: Duration.seconds(3)..<Duration.milliseconds(3500),
                isSpeechActive: false,
                at: origin.advanced(by: .milliseconds(3500))
            )
        )
        XCTAssertEqual(eventsValid.count, 1)
        XCTAssertEqual(eventsValid[0].segment.text, "月面図書館のプロジェクトで、どんな工夫をしましたか？")
        XCTAssertEqual(eventsValid[0].segment.range, Duration.zero..<Duration.seconds(3))
    }

    func testM5SuccessorBoundaryPreservedAfterRemovalAcrossSubsequentSilenceBatches() {
        let origin = ContinuousClock().now
        let questionA = TranscriptSegment(
            text: "強みは何ですか？",
            range: Duration.zero..<Duration.seconds(2)
        )
        let questionB = TranscriptSegment(
            text: "志望動機をお聞かせください。",
            range: Duration.milliseconds(2700)..<Duration.milliseconds(4500)
        )

        // 1. Exact round-3 counterexample:
        //    Continuous activity [0, 4.5), distinct question finals A [0, 2) and B [2.7, 4.5),
        //    then silence [4.5, 5.0) followed by silence [5.0, 5.1).
        //    First batch emits B and removes B; A must retain B's lower bound (2.7s) and NEVER
        //    reuse B's silence on the second batch. Only B emits across both batches.
        var detector1 = QuestionDetector()
        XCTAssertTrue(
            detector1.ingestAudioActivityBatch(
                range: Duration.zero..<Duration.milliseconds(4500),
                isSpeechActive: true,
                observedAt: origin.advanced(by: .milliseconds(4500)),
                detectedAt: origin.advanced(by: .milliseconds(4500))
            ).isEmpty
        )
        XCTAssertNil(detector1.ingestFinal(questionA, at: origin.advanced(by: .milliseconds(4550))))
        XCTAssertNil(detector1.ingestFinal(questionB, at: origin.advanced(by: .milliseconds(4600))))

        let batch1DetectedAt = origin.advanced(by: .seconds(5))
        let batch1 = detector1.ingestAudioActivityBatch(
            range: Duration.milliseconds(4500)..<Duration.seconds(5),
            isSpeechActive: false,
            observedAt: batch1DetectedAt,
            detectedAt: batch1DetectedAt
        )
        let batch2 = detector1.ingestAudioActivityBatch(
            range: Duration.seconds(5)..<Duration.milliseconds(5100),
            isSpeechActive: false,
            observedAt: origin.advanced(by: .milliseconds(5100)),
            detectedAt: origin.advanced(by: .milliseconds(5100))
        )

        XCTAssertEqual(batch1.count, 1)
        XCTAssertEqual(batch1[0].segment, questionB)
        XCTAssertEqual(batch1[0].speechEnd, origin.advanced(by: .milliseconds(4500)))
        XCTAssertEqual(batch1[0].detectedEnd, batch1DetectedAt)
        XCTAssertTrue(batch2.isEmpty, "Question A must not reuse B's silence after B is removed")
        XCTAssertEqual((batch1 + batch2).map(\.segment), [questionB])

        // Even additional trailing silence via single-event API must never emit stale A.
        XCTAssertNil(
            detector1.ingestAudioActivity(
                range: Duration.milliseconds(5100)..<Duration.milliseconds(5700),
                isSpeechActive: false,
                at: origin.advanced(by: .milliseconds(5700))
            )
        )

        // 2. Same scenario when successor B is a closed completed statement (not emitted):
        //    removing B must still preserve B's lower bound so A cannot reuse [4.5, 5.1).
        var detector2 = QuestionDetector()
        XCTAssertTrue(
            detector2.ingestAudioActivityBatch(
                range: Duration.zero..<Duration.milliseconds(4500),
                isSpeechActive: true,
                at: origin.advanced(by: .milliseconds(4500))
            ).isEmpty
        )
        XCTAssertNil(detector2.ingestFinal(questionA, at: origin.advanced(by: .milliseconds(4550))))
        XCTAssertNil(
            detector2.ingestFinal(
                TranscriptSegment(
                    text: "ありがとうございます。",
                    range: Duration.milliseconds(2700)..<Duration.milliseconds(4500)
                ),
                at: origin.advanced(by: .milliseconds(4600))
            )
        )
        XCTAssertTrue(
            detector2.ingestAudioActivityBatch(
                range: Duration.milliseconds(4500)..<Duration.seconds(5),
                isSpeechActive: false,
                at: origin.advanced(by: .seconds(5))
            ).isEmpty
        )
        XCTAssertTrue(
            detector2.ingestAudioActivityBatch(
                range: Duration.seconds(5)..<Duration.milliseconds(5100),
                isSpeechActive: false,
                at: origin.advanced(by: .milliseconds(5100))
            ).isEmpty
        )

        // 3. Out-of-order late arrival of A [0, 2) AFTER B [2.7, 4.5) has already emitted
        //    under continuous activity [0, 4.5) must also respect B's boundary (2.7s).
        var detector3 = QuestionDetector()
        XCTAssertTrue(
            detector3.ingestAudioActivityBatch(
                range: Duration.zero..<Duration.milliseconds(4500),
                isSpeechActive: true,
                at: origin.advanced(by: .milliseconds(4500))
            ).isEmpty
        )
        XCTAssertNil(detector3.ingestFinal(questionB, at: origin.advanced(by: .milliseconds(4600))))
        let emittedB3 = detector3.ingestAudioActivityBatch(
            range: Duration.milliseconds(4500)..<Duration.seconds(5),
            isSpeechActive: false,
            at: origin.advanced(by: .seconds(5))
        )
        XCTAssertEqual(emittedB3.map(\.segment), [questionB])
        XCTAssertNil(detector3.ingestFinal(questionA, at: origin.advanced(by: .milliseconds(5050))))
        XCTAssertTrue(
            detector3.ingestAudioActivityBatch(
                range: Duration.seconds(5)..<Duration.milliseconds(5100),
                isSpeechActive: false,
                at: origin.advanced(by: .milliseconds(5100))
            ).isEmpty
        )

        // 4. Preserving B's boundary (2.7s) blocks post-B silence [4.5, 5.1) while still allowing
        //    A's own genuine delayed intervening silence [2.0, 2.7) to qualify A.
        var detector4 = QuestionDetector()
        XCTAssertTrue(
            detector4.ingestAudioActivityBatch(
                range: Duration.zero..<Duration.seconds(2),
                isSpeechActive: true,
                at: origin.advanced(by: .seconds(2))
            ).isEmpty
        )
        XCTAssertTrue(
            detector4.ingestAudioActivityBatch(
                range: Duration.milliseconds(2700)..<Duration.milliseconds(4500),
                isSpeechActive: true,
                at: origin.advanced(by: .milliseconds(4500))
            ).isEmpty
        )
        XCTAssertNil(detector4.ingestFinal(questionA, at: origin.advanced(by: .milliseconds(4550))))
        XCTAssertNil(detector4.ingestFinal(questionB, at: origin.advanced(by: .milliseconds(4600))))

        let emittedB4 = detector4.ingestAudioActivityBatch(
            range: Duration.milliseconds(4500)..<Duration.seconds(5),
            isSpeechActive: false,
            at: origin.advanced(by: .seconds(5))
        )
        XCTAssertEqual(emittedB4.map(\.segment), [questionB])

        XCTAssertTrue(
            detector4.ingestAudioActivityBatch(
                range: Duration.seconds(5)..<Duration.milliseconds(5100),
                isSpeechActive: false,
                at: origin.advanced(by: .milliseconds(5100))
            ).isEmpty
        )

        let emittedA4 = detector4.ingestAudioActivityBatch(
            range: Duration.seconds(2)..<Duration.milliseconds(2700),
            isSpeechActive: false,
            observedAt: origin.advanced(by: .milliseconds(2700)),
            detectedAt: origin.advanced(by: .milliseconds(5200))
        )
        XCTAssertEqual(emittedA4.map(\.segment), [questionA])
        XCTAssertEqual(emittedA4.first?.speechEnd, origin.advanced(by: .seconds(2)))
    }
}
