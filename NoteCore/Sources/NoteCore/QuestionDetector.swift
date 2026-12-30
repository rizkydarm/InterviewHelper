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
        public let maxDedupeHistory: Int

        public init(
            silenceThreshold: Duration = .milliseconds(500),
            maxMergeGap: Duration = .seconds(2),
            maxDedupeHistory: Int = 16
        ) {
            self.silenceThreshold = silenceThreshold > .zero ? silenceThreshold : .zero
            self.maxMergeGap = maxMergeGap > .zero ? maxMergeGap : .zero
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

    private struct PendingUtterance: Sendable {
        var text: String
        var range: Range<Duration>
        var fullFingerprint: TextFingerprint
        var parts: [RangeFingerprint]
    }

    public let configuration: Configuration

    private var pending: PendingUtterance?
    private var latestAudioTime: Duration?
    private var latestAudioInstant: ContinuousClock.Instant?
    private var lastSpeechActivityAudioTime: Duration?
    private var lastSpeechActivityInstant: ContinuousClock.Instant?
    private var emittedHistory: [RangeFingerprint] = []

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    public mutating func reset() {
        pending = nil
        latestAudioTime = nil
        latestAudioInstant = nil
        lastSpeechActivityAudioTime = nil
        lastSpeechActivityInstant = nil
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
    /// Silence is measured strictly from audio signal progression, never from callback gaps.
    public mutating func ingestAudioActivity(
        range: Range<Duration>,
        isSpeechActive: Bool,
        at now: ContinuousClock.Instant
    ) -> DetectedQuestion? {
        guard range.lowerBound >= .zero else {
            return nil
        }

        if let existingLatest = latestAudioTime {
            if range.upperBound >= existingLatest {
                latestAudioTime = range.upperBound
                latestAudioInstant = now
            }
        } else {
            latestAudioTime = range.upperBound
            latestAudioInstant = now
        }

        if isSpeechActive {
            if let existingSpeech = lastSpeechActivityAudioTime {
                if range.upperBound >= existingSpeech {
                    lastSpeechActivityAudioTime = range.upperBound
                    lastSpeechActivityInstant = now
                }
            } else {
                lastSpeechActivityAudioTime = range.upperBound
                lastSpeechActivityInstant = now
            }
        }

        return evaluatePending(at: now)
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
                if gap <= configuration.maxMergeGap {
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

    private mutating func evaluatePending(at now: ContinuousClock.Instant) -> DetectedQuestion? {
        guard let current = pending else {
            return nil
        }
        guard Self.isQuestionEnding(current.text) else {
            return nil
        }
        guard let latestAudio = latestAudioTime, let latestInstant = latestAudioInstant else {
            return nil
        }

        let referenceAudioEnd: Duration
        if let speechAudio = lastSpeechActivityAudioTime {
            referenceAudioEnd = max(current.range.upperBound, speechAudio)
        } else {
            referenceAudioEnd = current.range.upperBound
        }

        guard latestAudio >= referenceAudioEnd else {
            return nil
        }

        let silenceDuration = latestAudio - referenceAudioEnd
        guard silenceDuration >= configuration.silenceThreshold else {
            return nil
        }

        let speechEnd = resolveSpeechEndInstant(
            for: current.range,
            latestAudio: latestAudio,
            latestInstant: latestInstant,
            detectedEnd: now
        )

        let detected = DetectedQuestion(
            segment: TranscriptSegment(text: current.text, range: current.range),
            speechEnd: speechEnd,
            detectedEnd: now
        )

        recordEmitted(RangeFingerprint(range: current.range, fingerprint: current.fullFingerprint))
        pending = nil
        return detected
    }

    private func resolveSpeechEndInstant(
        for segmentRange: Range<Duration>,
        latestAudio: Duration,
        latestInstant: ContinuousClock.Instant,
        detectedEnd: ContinuousClock.Instant
    ) -> ContinuousClock.Instant {
        let candidate: ContinuousClock.Instant
        if let speechAudio = lastSpeechActivityAudioTime,
           let speechInstant = lastSpeechActivityInstant,
           speechAudio >= segmentRange.lowerBound
        {
            candidate = speechInstant
        } else {
            let delta = latestAudio - segmentRange.upperBound
            candidate = latestInstant.advanced(by: .zero - delta)
        }
        return min(candidate, detectedEnd)
    }

    private func isDuplicateOfEmitted(_ incoming: RangeFingerprint) -> Bool {
        for emitted in emittedHistory {
            if incoming.range == emitted.range {
                return true
            }
            // Any callback wholly contained inside an already-emitted finalized range is a duplicate.
            if incoming.range.lowerBound >= emitted.range.lowerBound
                && incoming.range.upperBound <= emitted.range.upperBound
            {
                return true
            }
            // Same normalized text overlapping an already-emitted range is a duplicate callback.
            if Self.rangesOverlap(incoming.range, emitted.range)
                && incoming.fingerprint == emitted.fingerprint
            {
                return true
            }
        }
        return false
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

    private mutating func recordEmitted(_ record: RangeFingerprint) {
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
