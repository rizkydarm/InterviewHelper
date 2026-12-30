import Foundation

@available(macOS 13.0, *)
public struct TranscriptSegment: Sendable, Equatable {
    public let text: String
    public let range: Range<Duration>

    public init(text: String, range: Range<Duration>) {
        self.text = text
        self.range = range
    }
}

@available(macOS 13.0, *)
public struct DetectedQuestion: Sendable, Equatable {
    public let segment: TranscriptSegment
    public let speechEnd: ContinuousClock.Instant
    public let detectedEnd: ContinuousClock.Instant

    public init(
        segment: TranscriptSegment,
        speechEnd: ContinuousClock.Instant,
        detectedEnd: ContinuousClock.Instant
    ) {
        self.segment = segment
        self.speechEnd = speechEnd
        self.detectedEnd = detectedEnd
    }
}

@available(macOS 13.0, *)
public struct QuestionDetector: Sendable {
    public struct Configuration: Sendable, Equatable {
        public let silenceThreshold: Duration
        public let maxMergeGap: Duration
        public let maxUtteranceDuration: Duration
        public let maxDedupeHistory: Int

        public init(
            silenceThreshold: Duration = .milliseconds(500),
            maxMergeGap: Duration = .seconds(2),
            maxUtteranceDuration: Duration = .seconds(10),
            maxDedupeHistory: Int = 16
        ) {
            self.silenceThreshold = silenceThreshold > .zero ? silenceThreshold : .zero
            self.maxMergeGap = maxMergeGap > .zero ? maxMergeGap : .zero
            self.maxUtteranceDuration = maxUtteranceDuration > .zero ? maxUtteranceDuration : .zero
            self.maxDedupeHistory = max(1, maxDedupeHistory)
        }
    }

    public struct FinalIngestOutcome: Sendable, Equatable {
        public let acceptedSegment: TranscriptSegment?
        public let detectedQuestion: DetectedQuestion?

        public init(
            acceptedSegment: TranscriptSegment?,
            detectedQuestion: DetectedQuestion?
        ) {
            self.acceptedSegment = acceptedSegment
            self.detectedQuestion = detectedQuestion
        }
    }

    private struct TextFingerprint: Sendable, Equatable {
        let primaryHash: UInt64
        let secondaryHash: UInt64
        let utf8Count: Int

        init(normalizedText: String) {
            let bytes = Array(normalizedText.utf8)
            self.utf8Count = bytes.count

            // Deterministic 64-bit FNV-1a
            var h1: UInt64 = 0xcbf29ce484222325
            // Independent 64-bit DJB2-XOR
            var h2: UInt64 = 5381

            for byte in bytes {
                h1 ^= UInt64(byte)
                h1 = h1 &* 0x100000001b3
                h2 = ((h2 << 5) &+ h2) ^ UInt64(byte)
            }

            self.primaryHash = h1
            self.secondaryHash = h2
        }
    }

    private struct RangeFingerprint: Sendable, Equatable {
        let range: Range<Duration>
        let fingerprint: TextFingerprint
    }

    private struct EmittedRecord: Sendable, Equatable {
        let full: RangeFingerprint
        let parts: [RangeFingerprint]
    }

    private struct ActivityInterval: Sendable, Equatable {
        var range: Range<Duration>
        var isSpeechActive: Bool
        var observedAt: ContinuousClock.Instant
    }

    private struct SilenceQualification {
        let speechEndAudio: Duration
        let speechEndInstant: ContinuousClock.Instant
    }

    private struct PendingUtterance: Sendable {
        var text: String
        var range: Range<Duration>
        var fullFingerprint: TextFingerprint
        var parts: [RangeFingerprint]
    }

    private static let maxActivityTimelineEntries = 512
    private static let activityRetentionWindow: Duration = .seconds(60)

    public let configuration: Configuration

    private var pending: PendingUtterance?
    private var latestAudioTime: Duration?
    private var activityTimeline: [ActivityInterval] = []
    private var emittedHistory: [EmittedRecord] = []

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    public mutating func reset() {
        pending = nil
        latestAudioTime = nil
        activityTimeline.removeAll(keepingCapacity: false)
        emittedHistory.removeAll(keepingCapacity: false)
    }

    /// Volatile text updates preview only and never triggers matching or mutates finalized state.
    public mutating func ingestVolatile(_ segment: TranscriptSegment) -> TranscriptSegment? {
        guard segment.range.lowerBound >= .zero else {
            return nil
        }
        guard !segment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return segment
    }

    /// Record audio signal activity for a processed audio slice on this stream's audio timeline.
    /// Signal observation time (`observedAt`) is kept strictly separate from the detection instant
    /// (`detectedAt`) so buffered/delayed activity never consumes the downstream match budget.
    public mutating func ingestAudioActivity(
        range: Range<Duration>,
        isSpeechActive: Bool,
        observedAt: ContinuousClock.Instant,
        detectedAt: ContinuousClock.Instant
    ) -> DetectedQuestion? {
        guard range.lowerBound >= .zero, range.upperBound > range.lowerBound else {
            return nil
        }

        recordActivityInterval(
            ActivityInterval(
                range: range,
                isSpeechActive: isSpeechActive,
                observedAt: observedAt
            )
        )

        if let existingLatest = latestAudioTime {
            if range.upperBound > existingLatest {
                latestAudioTime = range.upperBound
            }
        } else {
            latestAudioTime = range.upperBound
        }

        pruneActivityTimeline()
        return evaluatePending(at: detectedAt)
    }

    /// Convenience overload when signal observation time and detection time are identical.
    public mutating func ingestAudioActivity(
        range: Range<Duration>,
        isSpeechActive: Bool,
        at now: ContinuousClock.Instant
    ) -> DetectedQuestion? {
        ingestAudioActivity(
            range: range,
            isSpeechActive: isSpeechActive,
            observedAt: now,
            detectedAt: now
        )
    }

    /// Record a finalized transcript segment. Returns a `DetectedQuestion` if the utterance
    /// already satisfies the ending rule and sufficient audio silence has been observed.
    public mutating func ingestFinal(
        _ segment: TranscriptSegment,
        at now: ContinuousClock.Instant
    ) -> DetectedQuestion? {
        ingestFinalOutcome(segment, at: now).detectedQuestion
    }

    /// Record a finalized transcript segment, distinguishing duplicate callbacks from accepted segments.
    public mutating func ingestFinalOutcome(
        _ segment: TranscriptSegment,
        at now: ContinuousClock.Instant
    ) -> FinalIngestOutcome {
        guard segment.range.lowerBound >= .zero else {
            return FinalIngestOutcome(acceptedSegment: nil, detectedQuestion: nil)
        }

        let trimmed = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return FinalIngestOutcome(acceptedSegment: nil, detectedQuestion: nil)
        }

        let normalized = Self.normalizeForDeduplication(segment.text)
        guard !normalized.isEmpty else {
            return FinalIngestOutcome(acceptedSegment: nil, detectedQuestion: nil)
        }

        let fingerprint = TextFingerprint(normalizedText: normalized)
        let incomingRecord = RangeFingerprint(range: segment.range, fingerprint: fingerprint)

        if isDuplicateOfEmitted(incomingRecord) {
            return FinalIngestOutcome(acceptedSegment: nil, detectedQuestion: nil)
        }

        if var current = pending {
            if isDuplicateWithinPending(incomingRecord, pending: current) {
                return FinalIngestOutcome(acceptedSegment: nil, detectedQuestion: nil)
            }

            if segment.range.lowerBound <= current.range.lowerBound
                && segment.range.upperBound >= current.range.upperBound
            {
                // Superset or same-range refinement from recognizer replaces pending utterance.
                pending = PendingUtterance(
                    text: segment.text,
                    range: segment.range,
                    fullFingerprint: fingerprint,
                    parts: [incomingRecord]
                )
            } else if segment.range.lowerBound >= current.range.upperBound {
                let gap = segment.range.lowerBound - current.range.upperBound
                let combinedDuration = segment.range.upperBound - current.range.lowerBound
                let canMerge = gap <= configuration.maxMergeGap
                    && combinedDuration <= configuration.maxUtteranceDuration
                    && !Self.isCompletedStatement(current.text)
                    && !(Self.isQuestionEnding(current.text) && gap >= configuration.silenceThreshold)
                if canMerge {
                    let mergedText = Self.joinSegments(current.text, segment.text)
                    let mergedRange = current.range.lowerBound..<segment.range.upperBound
                    let mergedNorm = Self.normalizeForDeduplication(mergedText)
                    current.text = mergedText
                    current.range = mergedRange
                    current.fullFingerprint = TextFingerprint(normalizedText: mergedNorm)
                    current.parts.append(incomingRecord)
                    pending = current
                } else {
                    pending = PendingUtterance(
                        text: segment.text,
                        range: segment.range,
                        fullFingerprint: fingerprint,
                        parts: [incomingRecord]
                    )
                }
            } else if segment.range.upperBound <= current.range.lowerBound {
                // Delayed final for an earlier disjoint utterance arriving after a newer utterance began.
                if Self.isQuestionEnding(segment.text),
                   let silence = qualifyingSilence(after: segment.range, detectedEnd: now)
                {
                    let detected = DetectedQuestion(
                        segment: segment,
                        speechEnd: silence.speechEndInstant,
                        detectedEnd: now
                    )
                    recordEmitted(
                        EmittedRecord(
                            full: incomingRecord,
                            parts: [incomingRecord]
                        )
                    )
                    return FinalIngestOutcome(acceptedSegment: segment, detectedQuestion: detected)
                }
                return FinalIngestOutcome(acceptedSegment: nil, detectedQuestion: nil)
            } else if segment.range.upperBound > current.range.upperBound {
                // Partial overlap extending forward.
                let overlap = current.range.upperBound - segment.range.lowerBound
                let existingNormalized = Self.normalizeForDeduplication(current.text)
                if normalized.hasPrefix(existingNormalized) {
                    let mergedRange = current.range.lowerBound..<segment.range.upperBound
                    pending = PendingUtterance(
                        text: segment.text,
                        range: mergedRange,
                        fullFingerprint: fingerprint,
                        parts: [RangeFingerprint(range: mergedRange, fingerprint: fingerprint)]
                    )
                } else if overlap <= .milliseconds(100) {
                    let mergedText = Self.joinSegments(current.text, segment.text)
                    let mergedRange = current.range.lowerBound..<segment.range.upperBound
                    let mergedNorm = Self.normalizeForDeduplication(mergedText)
                    current.text = mergedText
                    current.range = mergedRange
                    current.fullFingerprint = TextFingerprint(normalizedText: mergedNorm)
                    current.parts.append(incomingRecord)
                    pending = current
                } else {
                    let mergedRange = min(current.range.lowerBound, segment.range.lowerBound)..<segment.range.upperBound
                    pending = PendingUtterance(
                        text: segment.text,
                        range: mergedRange,
                        fullFingerprint: fingerprint,
                        parts: [incomingRecord]
                    )
                }
            } else {
                // Incoming range ends within or before current pending upper bound without matching fingerprint.
                return FinalIngestOutcome(acceptedSegment: nil, detectedQuestion: nil)
            }
        } else {
            pending = PendingUtterance(
                text: segment.text,
                range: segment.range,
                fullFingerprint: fingerprint,
                parts: [incomingRecord]
            )
        }

        let detected = evaluatePending(at: now)
        return FinalIngestOutcome(acceptedSegment: segment, detectedQuestion: detected)
    }

    /// Recognize Japanese question punctuation and common interview question/prompt endings.
    public static func isQuestionEnding(_ text: String) -> Bool {
        let nfkc = text.precomposedStringWithCompatibilityMapping
        let trimmed = nfkc.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return false
        }

        // Unwrap trailing closing quotes/brackets to inspect sentence-final punctuation.
        let closingWrappers: Set<Character> = ["」", "』", ")", "]", "\"", "'", "”", "’"]
        var core = trimmed
        while let last = core.last, closingWrappers.contains(last) || last.isWhitespace {
            core.removeLast()
        }
        guard !core.isEmpty else {
            return false
        }

        // Explicit question mark (full-width ？ becomes ? under NFKC).
        if core.hasSuffix("?") || core.hasSuffix("?!") || core.hasSuffix("!?") {
            return true
        }

        // A trailing comma indicates an incomplete mid-sentence clause, not question end.
        if core.hasSuffix("、") || core.hasSuffix(",") {
            return false
        }

        // Strip trailing non-question sentence terminators.
        let terminalPunctuation: Set<Character> = ["。", ".", "!", "…", "・"]
        while let last = core.last, terminalPunctuation.contains(last) || last.isWhitespace {
            core.removeLast()
        }
        guard !core.isEmpty else {
            return false
        }

        // Re-check after stripping trailing wrappers/periods.
        if core.hasSuffix("?") {
            return true
        }

        for suffix in japaneseQuestionSuffixes {
            if core.hasSuffix(suffix) {
                return true
            }
        }

        return false
    }

    /// Recognize completed non-question statements that should close once silence is observed
    /// so unrelated speech never chains into a subsequent question.
    public static func isCompletedStatement(_ text: String) -> Bool {
        guard !isQuestionEnding(text) else {
            return false
        }
        let nfkc = text.precomposedStringWithCompatibilityMapping
        let trimmed = nfkc.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return false
        }

        let closingWrappers: Set<Character> = ["」", "』", ")", "]", "\"", "'", "”", "’"]
        var core = trimmed
        while let last = core.last, closingWrappers.contains(last) || last.isWhitespace {
            core.removeLast()
        }
        guard !core.isEmpty else {
            return false
        }

        // Trailing comma explicitly indicates an unfinished continuation clause.
        if core.hasSuffix("、") || core.hasSuffix(",") {
            return false
        }

        if core.hasSuffix("。") || core.hasSuffix(".") || core.hasSuffix("!") {
            return true
        }

        for suffix in japaneseCompletedStatementSuffixes {
            if core.hasSuffix(suffix) {
                return true
            }
        }

        return false
    }

    /// Normalize transcript text for deduplication checks without mutating emitted original text.
    public static func normalizeForDeduplication(_ text: String) -> String {
        let nfkc = text.precomposedStringWithCompatibilityMapping.lowercased()
        let ignoredPunctuation: Set<Character> = [
            "?", "!", "。", "、", ".", ",", "「", "」", "『", "』",
            "(", ")", "[", "]", "\"", "'", "”", "’", "・", "…",
        ]
        var result = String()
        result.reserveCapacity(nfkc.count)
        for char in nfkc where !char.isWhitespace && !ignoredPunctuation.contains(char) {
            result.append(char)
        }
        return result
    }

    // MARK: - Private Helpers

    private static let japaneseQuestionSuffixes: [String] = [
        // Polite interrogative endings
        "ですか",
        "ますか",
        "ましたか",
        "でしたか",
        "でしょうか",
        "ませんか",
        "ましょうか",
        "ですかね",
        "でしょうかね",
        "いかがでしょう",
        // Common Japanese interview request / prompt endings
        "教えてください",
        "おしえてください",
        "お聞かせください",
        "おきかせください",
        "聞かせてください",
        "きかせてください",
        "お話しください",
        "おはなしください",
        "話してください",
        "はなしてください",
        "説明してください",
        "ご説明ください",
        "お願いします",
        "お願いいたします",
        "述べてください",
        "挙げてください",
        "あげてください",
        "お答えください",
        "答えてください",
        "紹介してください",
        "ご紹介ください",
    ]

    private static let japaneseCompletedStatementSuffixes: [String] = [
        "ありがとうございます",
        "ありがとうございました",
        "承知しました",
        "分かりました",
        "わかりました",
        "了解しました",
        "なるほど",
        "そうですね",
        "そうです",
        "ございました",
        "ございます",
        "ました",
        "ますね",
        "ます",
        "でした",
        "ですね",
        "です",
    ]

    private mutating func recordActivityInterval(_ interval: ActivityInterval) {
        if var last = activityTimeline.last {
            if interval.range.lowerBound >= last.range.upperBound {
                if last.isSpeechActive == interval.isSpeechActive
                    && last.range.upperBound == interval.range.lowerBound
                {
                    last.range = last.range.lowerBound..<interval.range.upperBound
                    last.observedAt = interval.observedAt
                    activityTimeline[activityTimeline.count - 1] = last
                } else {
                    activityTimeline.append(interval)
                }
                return
            }
        }

        // Out-of-order insertion fallback: keep timeline ordered by lowerBound.
        let insertionIndex = activityTimeline.firstIndex { $0.range.lowerBound > interval.range.lowerBound }
            ?? activityTimeline.endIndex
        activityTimeline.insert(interval, at: insertionIndex)
    }

    private mutating func pruneActivityTimeline() {
        guard let latest = latestAudioTime else {
            return
        }
        if latest > Self.activityRetentionWindow {
            let cutoff = latest - Self.activityRetentionWindow
            while let first = activityTimeline.first, first.range.upperBound < cutoff {
                activityTimeline.removeFirst()
            }
        }
        if activityTimeline.count > Self.maxActivityTimelineEntries {
            activityTimeline.removeFirst(activityTimeline.count - Self.maxActivityTimelineEntries)
        }
    }

    private mutating func evaluatePending(at detectedAt: ContinuousClock.Instant) -> DetectedQuestion? {
        guard let current = pending else {
            return nil
        }

        if let silence = qualifyingSilence(after: current.range, detectedEnd: detectedAt) {
            if Self.isQuestionEnding(current.text) {
                let detected = DetectedQuestion(
                    segment: TranscriptSegment(text: current.text, range: current.range),
                    speechEnd: silence.speechEndInstant,
                    detectedEnd: detectedAt
                )
                recordEmitted(
                    EmittedRecord(
                        full: RangeFingerprint(range: current.range, fingerprint: current.fullFingerprint),
                        parts: current.parts
                    )
                )
                pending = nil
                return detected
            }

            if Self.isCompletedStatement(current.text) {
                pending = nil
                return nil
            }
        }

        // Close stale unfinished non-question fragments once observed silence exceeds maxMergeGap.
        if !Self.isQuestionEnding(current.text),
           hasUnbrokenSilence(after: current.range.upperBound, atLeast: configuration.maxMergeGap)
        {
            pending = nil
        }

        return nil
    }

    private func qualifyingSilence(
        after utteranceRange: Range<Duration>,
        detectedEnd: ContinuousClock.Instant
    ) -> SilenceQualification? {
        let utteranceEnd = utteranceRange.upperBound
        var effectiveSpeechEnd = utteranceEnd
        var accumulatedSilence: Duration = .zero

        for interval in activityTimeline {
            if interval.range.upperBound <= utteranceEnd {
                continue
            }

            let clippedStart = max(interval.range.lowerBound, utteranceEnd)
            let clippedEnd = interval.range.upperBound
            guard clippedEnd > clippedStart else {
                continue
            }

            if interval.isSpeechActive {
                effectiveSpeechEnd = max(effectiveSpeechEnd, clippedEnd)
                accumulatedSilence = .zero
            } else {
                accumulatedSilence += (clippedEnd - clippedStart)
                if accumulatedSilence >= configuration.silenceThreshold {
                    let speechEndInstant = resolveSpeechEndInstant(
                        forAudioTime: effectiveSpeechEnd,
                        detectedEnd: detectedEnd
                    )
                    return SilenceQualification(
                        speechEndAudio: effectiveSpeechEnd,
                        speechEndInstant: speechEndInstant
                    )
                }
            }
        }

        return nil
    }

    private func hasUnbrokenSilence(after audioTime: Duration, atLeast threshold: Duration) -> Bool {
        guard threshold > .zero else {
            return true
        }
        var accumulated: Duration = .zero
        for interval in activityTimeline {
            if interval.range.upperBound <= audioTime {
                continue
            }
            let clippedStart = max(interval.range.lowerBound, audioTime)
            let clippedEnd = interval.range.upperBound
            guard clippedEnd > clippedStart else {
                continue
            }
            if interval.isSpeechActive {
                return false
            }
            accumulated += (clippedEnd - clippedStart)
            if accumulated > threshold {
                return true
            }
        }
        return false
    }

    private func resolveSpeechEndInstant(
        forAudioTime audioTime: Duration,
        detectedEnd: ContinuousClock.Instant
    ) -> ContinuousClock.Instant {
        // 1. Prefer an exact upper-bound match on a speech interval.
        if let exactSpeech = activityTimeline.last(where: { $0.isSpeechActive && $0.range.upperBound == audioTime }) {
            return min(exactSpeech.observedAt, detectedEnd)
        }

        // 2. Otherwise map from any interval containing audioTime.
        if let containing = activityTimeline.last(where: {
            $0.range.lowerBound <= audioTime && audioTime <= $0.range.upperBound
        }) {
            let delta = containing.range.upperBound - audioTime
            let mapped = containing.observedAt.advanced(by: .zero - delta)
            return min(mapped, detectedEnd)
        }

        // 3. Fallback to the closest interval after or before audioTime.
        if let anchor = activityTimeline.first(where: { $0.range.lowerBound >= audioTime }) ?? activityTimeline.last {
            let delta = anchor.range.upperBound - audioTime
            let mapped = anchor.observedAt.advanced(by: .zero - delta)
            return min(mapped, detectedEnd)
        }

        return detectedEnd
    }

    private func isDuplicateOfEmitted(_ incoming: RangeFingerprint) -> Bool {
        for emitted in emittedHistory {
            if matchesDuplicate(incoming, against: emitted.full) {
                return true
            }
            for part in emitted.parts {
                if matchesDuplicate(incoming, against: part) {
                    return true
                }
            }
        }
        return false
    }

    private func matchesDuplicate(
        _ incoming: RangeFingerprint,
        against existing: RangeFingerprint
    ) -> Bool {
        guard incoming.fingerprint == existing.fingerprint else {
            return false
        }
        if incoming.range == existing.range {
            return true
        }
        if incoming.range.lowerBound >= existing.range.lowerBound
            && incoming.range.upperBound <= existing.range.upperBound
        {
            return true
        }
        return Self.rangesOverlap(incoming.range, existing.range)
    }

    private func isDuplicateWithinPending(
        _ incoming: RangeFingerprint,
        pending: PendingUtterance
    ) -> Bool {
        if incoming.range == pending.range && incoming.fingerprint == pending.fullFingerprint {
            return true
        }
        for part in pending.parts {
            if incoming.range == part.range && incoming.fingerprint == part.fingerprint {
                return true
            }
            if incoming.range.lowerBound >= part.range.lowerBound
                && incoming.range.upperBound <= part.range.upperBound
                && incoming.fingerprint == part.fingerprint
            {
                return true
            }
        }
        return false
    }

    private mutating func recordEmitted(_ record: EmittedRecord) {
        emittedHistory.append(record)
        if emittedHistory.count > configuration.maxDedupeHistory {
            emittedHistory.removeFirst(emittedHistory.count - configuration.maxDedupeHistory)
        }
    }

    private static func rangesOverlap(_ lhs: Range<Duration>, _ rhs: Range<Duration>) -> Bool {
        lhs.lowerBound < rhs.upperBound && rhs.lowerBound < lhs.upperBound
    }

    private static func joinSegments(_ first: String, _ second: String) -> String {
        guard let lastChar = first.last, let firstChar = second.first else {
            return first + second
        }
        if lastChar.isWhitespace || firstChar.isWhitespace {
            return first + second
        }
        if lastChar.isASCII && firstChar.isASCII
            && (lastChar.isLetter || lastChar.isNumber)
            && (firstChar.isLetter || firstChar.isNumber)
        {
            return first + " " + second
        }
        return first + second
    }
}
