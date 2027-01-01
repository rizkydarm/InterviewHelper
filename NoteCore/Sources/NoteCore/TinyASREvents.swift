import Foundation

/// Pinned upstream tinyASR contract constants (`dkaraush/tinyasr`, C API v10).
public enum TinyASRContractVersion {
    public static let upstreamRepository = "https://github.com/dkaraush/tinyasr.git"
    public static let pinnedCommit = "c2e03f26442ab2e4b9e14c3919a85eede2f86d84"
    public static let pinnedHeaderSHA256 = "56637eb7785bbe79e38f97dc445ff47773f4f24ae1aa18bf379d1aec177962d5"
    public static let pinnedCargoLockSHA256 = "ab2c0471eca5c8a0f2d7014206f0c606c9002511e6e3143c002626ada0176803"
    public static let pinnedRustToolchain = "1.101.0"
    public static let pinnedTarget = "aarch64-apple-darwin"
    public static let pinnedFeatures = "c-api"
    public static let pinnedDeploymentTarget = "26.0"
    public static let expectedAPIVersion: UInt32 = 10
    public static let requiredPCMFormat = STTPCMFormat.tinyASR16kMonoFloat32
}

/// Normalizes BCP-47 / Apple locale identifiers into the single language code required by
/// `tinyasr_session_new` (which rejects empty strings and comma-separated language lists).
public enum TinyASRLocaleNormalizer {
    /// Returns `"ja"` for Japanese locales supported in Phase 2 (`"ja"`, `"ja-JP"`, `"ja_JP"`,
    /// case-insensitive), and `nil` for unsupported locales or multi-language lists.
    public static func japaneseLanguageCode(for localeIdentifier: String) -> String? {
        let trimmed = localeIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(",") else {
            return nil
        }
        let normalized = trimmed
            .replacingOccurrences(of: "_", with: "-")
            .lowercased()
        let parts = normalized.split(separator: "-")
        guard let primary = parts.first, primary == "ja" else {
            return nil
        }
        if parts.count == 1 {
            return "ja"
        }
        if parts.count == 2 && parts[1] == "jp" {
            return "ja"
        }
        return nil
    }
}

/// Validation errors produced when parsing JSON returned by `tinyasr_session_push` / `tinyasr_session_finish`.
public enum TinyASREventSchemaError: Error, Sendable, Equatable {
    case invalidUTF8
    case invalidJSON
    case expectedArray
    case invalidEventObject
    case missingField(String)
    case invalidFieldType(String)
    case unknownEventType(String)
    case invalidTimestampRange(start: Double, end: Double)
    case invalidProbability(Double)
    case invalidTimestamp(Double)
}

/// A single timed word/unit emitted by tinyASR (`{"text","start","end","join"?:true}`).
public struct TinyASRWord: Sendable, Equatable {
    public let text: String
    public let start: Double
    public let end: Double
    public let join: Bool

    public init(text: String, start: Double, end: Double, join: Bool = false) {
        self.text = text
        self.start = start
        self.end = end
        self.join = join
    }

    /// Joins words according to tinyASR's `join` contract (`join == true` omits leading space).
    public static func joinText(_ words: [TinyASRWord]) -> String {
        guard !words.isEmpty else {
            return ""
        }
        var output = ""
        for (index, word) in words.enumerated() {
            if index > 0 && !word.join {
                output.append(" ")
            }
            output.append(word.text)
        }
        return output
    }
}

/// Pinned tinyASR v10 session event union (`include/tinyasr.h` / `src/ffi.rs`).
public enum TinyASREvent: Sendable, Equatable {
    case commit([TinyASRWord])
    case replace([TinyASRWord])
    case partial(open: [TinyASRWord], tail: [TinyASRWord])
    case eou(at: Double, probability: Double)
}

/// End-of-utterance diagnostic emitted by tinyASR at a speech pause or finish.
@available(macOS 13.0, *)
public struct TinyASREndOfUtterance: Sendable, Equatable {
    public let at: Duration
    public let probability: Double

    public init(at: Duration, probability: Double) {
        self.at = at
        self.probability = probability
    }

    /// Upstream contract (`include/tinyasr.h`): `p > 0.5` indicates the sentence ended.
    public var indicatesSentenceEnd: Bool {
        probability > 0.5
    }
}

/// Strict parser for JSON arrays returned by tinyASR C API v10.
public enum TinyASREventParser {
    public static func parse(jsonString: String) throws -> [TinyASREvent] {
        guard let data = jsonString.data(using: .utf8) else {
            throw TinyASREventSchemaError.invalidUTF8
        }
        return try parse(jsonData: data)
    }

    public static func parse(jsonData: Data) throws -> [TinyASREvent] {
        guard String(data: jsonData, encoding: .utf8) != nil else {
            throw TinyASREventSchemaError.invalidUTF8
        }

        let root: ACPJSONValue
        do {
            root = try JSONDecoder().decode(ACPJSONValue.self, from: jsonData)
        } catch {
            throw TinyASREventSchemaError.invalidJSON
        }

        guard case .array(let items) = root else {
            throw TinyASREventSchemaError.expectedArray
        }

        var events: [TinyASREvent] = []
        events.reserveCapacity(items.count)

        for item in items {
            guard case .object(let dict) = item else {
                throw TinyASREventSchemaError.invalidEventObject
            }
            guard let typeValue = dict["type"] else {
                throw TinyASREventSchemaError.missingField("type")
            }
            guard case .string(let eventType) = typeValue else {
                throw TinyASREventSchemaError.invalidFieldType("type")
            }

            switch eventType {
            case "commit":
                let words = try parseWordsField("words", in: dict)
                events.append(.commit(words))

            case "replace":
                let words = try parseWordsField("words", in: dict)
                events.append(.replace(words))

            case "partial":
                let open = try parseWordsField("open", in: dict)
                let tail = try parseWordsField("tail", in: dict)
                events.append(.partial(open: open, tail: tail))

            case "eou":
                let at = try parseNumberField("at", in: dict)
                guard at.isFinite, at >= 0 else {
                    throw TinyASREventSchemaError.invalidTimestamp(at)
                }
                let probability = try parseNumberField("p", in: dict)
                guard probability.isFinite, probability >= 0.0, probability <= 1.0 else {
                    throw TinyASREventSchemaError.invalidProbability(probability)
                }
                events.append(.eou(at: at, probability: probability))

            default:
                throw TinyASREventSchemaError.unknownEventType(eventType)
            }
        }

        return events
    }

    private static func parseWordsField(
        _ field: String,
        in dict: [String: ACPJSONValue]
    ) throws -> [TinyASRWord] {
        guard let rawValue = dict[field] else {
            throw TinyASREventSchemaError.missingField(field)
        }
        guard case .array(let elements) = rawValue else {
            throw TinyASREventSchemaError.invalidFieldType(field)
        }

        var words: [TinyASRWord] = []
        words.reserveCapacity(elements.count)

        for element in elements {
            guard case .object(let wordDict) = element else {
                throw TinyASREventSchemaError.invalidFieldType(field)
            }

            guard let textValue = wordDict["text"] else {
                throw TinyASREventSchemaError.missingField("text")
            }
            guard case .string(let text) = textValue else {
                throw TinyASREventSchemaError.invalidFieldType("text")
            }

            let start = try parseNumberField("start", in: wordDict)
            let end = try parseNumberField("end", in: wordDict)
            guard start.isFinite, end.isFinite, start >= 0, end >= start else {
                throw TinyASREventSchemaError.invalidTimestampRange(start: start, end: end)
            }

            let join: Bool
            if let joinValue = wordDict["join"] {
                guard case .bool(let flag) = joinValue else {
                    throw TinyASREventSchemaError.invalidFieldType("join")
                }
                join = flag
            } else {
                join = false
            }

            words.append(TinyASRWord(text: text, start: start, end: end, join: join))
        }

        return words
    }

    private static func parseNumberField(
        _ field: String,
        in dict: [String: ACPJSONValue]
    ) throws -> Double {
        guard let rawValue = dict[field] else {
            throw TinyASREventSchemaError.missingField(field)
        }
        switch rawValue {
        case .double(let value):
            return value
        case .int(let value):
            return Double(value)
        default:
            throw TinyASREventSchemaError.invalidFieldType(field)
        }
    }
}

/// Maps pinned tinyASR events into generation-scoped `STTTranscriptEvent` values while preserving
/// stream-relative ranges across decoder segments/gaps and guaranteeing single final emission per segment.
@available(macOS 13.0, *)
public struct TinyASRTranscriptMapper: Sendable, Equatable {
    public private(set) var generation: UInt64
    public private(set) var streamTimeOffset: Duration
    public private(set) var currentSegmentID: UInt64 = 1
    public private(set) var lastEOU: TinyASREndOfUtterance? = nil

    private var hasEmittedFinal = false
    private var lastCommittedEnd: Duration = .zero

    public init(generation: UInt64, streamTimeOffset: Duration = .zero) {
        self.generation = generation
        self.streamTimeOffset = max(.zero, streamTimeOffset)
        self.lastCommittedEnd = self.streamTimeOffset
    }

    /// Advances the stream-relative offset for a new decoder segment after a gap or restart.
    public mutating func advanceStreamTimeOffset(to newOffset: Duration) {
        let clamped = max(.zero, newOffset)
        if clamped > streamTimeOffset {
            streamTimeOffset = clamped
        }
        if streamTimeOffset > lastCommittedEnd {
            lastCommittedEnd = streamTimeOffset
        }
    }

    /// Resets mapper state for a fresh generation.
    public mutating func reset(generation: UInt64, streamTimeOffset: Duration = .zero) {
        self.generation = generation
        self.streamTimeOffset = max(.zero, streamTimeOffset)
        self.currentSegmentID = 1
        self.lastEOU = nil
        self.hasEmittedFinal = false
        self.lastCommittedEnd = self.streamTimeOffset
    }

    /// Converts parsed tinyASR wire events into ordered `STTTranscriptEvent` values.
    public mutating func ingest(_ events: [TinyASREvent]) -> [STTTranscriptEvent] {
        var output: [STTTranscriptEvent] = []
        output.reserveCapacity(events.count)

        for event in events {
            switch event {
            case .partial(let open, let tail):
                let combined = open + tail
                let text = TinyASRWord.joinText(combined)
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    continue
                }
                let range = makeStreamRelativeRange(for: combined, enforceMonotonicCommitFloor: false)
                output.append(
                    STTTranscriptEvent(
                        generation: generation,
                        segmentID: currentSegmentID,
                        range: range,
                        text: text,
                        isFinal: false
                    )
                )

            case .commit(let words):
                let text = TinyASRWord.joinText(words)
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    continue
                }
                let segmentID = currentSegmentID
                let range = makeStreamRelativeRange(for: words, enforceMonotonicCommitFloor: true)
                hasEmittedFinal = true
                lastCommittedEnd = max(lastCommittedEnd, range.upperBound)
                currentSegmentID &+= 1
                output.append(
                    STTTranscriptEvent(
                        generation: generation,
                        segmentID: segmentID,
                        range: range,
                        text: text,
                        isFinal: true
                    )
                )

            case .replace(let words):
                // Emitted only at finish when optional tinypar is active; never duplicate prior finals.
                guard !hasEmittedFinal else {
                    continue
                }
                let text = TinyASRWord.joinText(words)
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    continue
                }
                let segmentID = currentSegmentID
                let range = makeStreamRelativeRange(for: words, enforceMonotonicCommitFloor: true)
                hasEmittedFinal = true
                lastCommittedEnd = max(lastCommittedEnd, range.upperBound)
                currentSegmentID &+= 1
                output.append(
                    STTTranscriptEvent(
                        generation: generation,
                        segmentID: segmentID,
                        range: range,
                        text: text,
                        isFinal: true
                    )
                )

            case .eou(let at, let probability):
                // The pinned decoder uses EOU internally to decide when to freeze words.
                // A score alone emits no text and can be followed by another score.
                // Commits also occur at sentence/cap cuts or finish, independent of EOU.
                let anchoredAt = streamTimeOffset + Self.duration(fromSeconds: at)
                lastEOU = TinyASREndOfUtterance(at: anchoredAt, probability: probability)
            }
        }

        return output
    }

    private func makeStreamRelativeRange(
        for words: [TinyASRWord],
        enforceMonotonicCommitFloor: Bool
    ) -> Range<Duration> {
        guard let first = words.first, let last = words.last else {
            let anchor = max(streamTimeOffset, lastCommittedEnd)
            return anchor..<anchor
        }

        let rawStart = streamTimeOffset + Self.duration(fromSeconds: first.start)
        let rawEnd = streamTimeOffset + Self.duration(fromSeconds: max(first.start, last.end))
        let start = enforceMonotonicCommitFloor ? max(rawStart, lastCommittedEnd) : rawStart
        let end = max(start, rawEnd)
        return start..<end
    }

    /// Converts finite non-negative seconds to exact integer-microsecond `Duration` to avoid
    /// floating-point attosecond drift when adding `streamTimeOffset`.
    private static func duration(fromSeconds seconds: Double) -> Duration {
        guard seconds.isFinite, seconds > 0.0 else {
            return .zero
        }
        let micros = (seconds * 1_000_000.0).rounded()
        guard micros.isFinite, micros > 0.0 else {
            return .zero
        }
        let clamped = min(micros, Double(Int64.max / 2))
        return .microseconds(Int64(clamped))
    }
}
