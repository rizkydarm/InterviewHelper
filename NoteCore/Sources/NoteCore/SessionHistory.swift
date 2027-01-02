import Foundation

public struct HistorySession: Codable, Identifiable, Sendable {
    public let id: UUID
    public let startedAt: Date
    public var endedAt: Date?
    public var lastCommitAt: Date?
    public var interrupted: Bool?
    public var provider: TranscriptionProviderKind
    public var selectedProvider: TranscriptionProviderKind?

    public init(id: UUID = UUID(), startedAt: Date = Date(), provider: TranscriptionProviderKind) {
        self.id = id
        self.startedAt = startedAt
        self.lastCommitAt = startedAt
        self.provider = provider
    }

    public var retentionAnchor: Date {
        endedAt ?? lastCommitAt ?? startedAt
    }

    public var transcriptionMethod: String {
        let method = (selectedProvider ?? provider) == .apple ? "Apple SpeechAnalyzer" : "tinyASR"
        return selectedProvider == nil ? "\(method) (requested)" : method
    }
}

public struct HistorySegment: Codable, Equatable, Sendable {
    public let start: Double
    public let end: Double
    public let text: String

    public let startMicros: Int64?
    public let endMicros: Int64?
    public let acceptanceSequence: UInt64?
    public let replaces: [UInt64]?
    public let questionMembers: [UInt64]?

    public init(_ segment: TranscriptSegment) {
        if segment.range.upperBound > segment.range.lowerBound {
            startMicros = Self.microseconds(segment.range.lowerBound, roundUp: false)
            endMicros = Self.microseconds(segment.range.upperBound, roundUp: true)
        } else {
            startMicros = nil
            endMicros = nil
        }
        start = startMicros.map { Double($0) / 1_000_000 } ?? 0
        end = endMicros.map { Double($0) / 1_000_000 } ?? 0
        text = segment.text
        acceptanceSequence = segment.acceptanceSequence
        replaces = segment.replaces
        questionMembers = segment.questionMembers
    }

    public static func microseconds(_ time: Duration, roundUp: Bool) -> Int64? {
        guard time >= .zero else { return nil }
        let parts = time.components
        let (seconds, overflow) = parts.seconds.multipliedReportingOverflow(by: 1_000_000)
        let unit: Int64 = 1_000_000_000_000
        let fractional = parts.attoseconds / unit
        let rounding: Int64 = roundUp && parts.attoseconds % unit != 0 ? 1 : 0
        let (total, additionOverflow) = seconds.addingReportingOverflow(fractional + rounding)
        return overflow || additionOverflow ? nil : total
    }

    public var timestamp: String {
        guard let startMicros else { return String(format: "%.3f s", start) }
        let ms = startMicros / 1_000
        return String(format: "%02lld:%02lld:%02lld.%03lld",
                      ms / 3_600_000, (ms / 60_000) % 60, (ms / 1_000) % 60, ms % 1_000)
    }
}

public enum HistoryMatchMethod: String, Codable, Sendable {
    case agy = "agy Helium"
    case local = "Local"
    case manual = "Manual"
    case noHit = "No match"
}

public struct HistoryMatch: Codable, Equatable, Sendable {
    public let questionNumber: UInt64?
    public let question: HistorySegment?
    public let decidedAt: Date
    public let method: HistoryMatchMethod
    public let noteID: String?
    public let noteTitle: String?
    public let noteRevision: UInt64?
    public let elapsedMicros: Int64?

    public init(questionNumber: UInt64?, question: HistorySegment?, method: HistoryMatchMethod, note: Note?) {
        self.init(questionNumber: questionNumber, question: question, method: method, noteID: note?.id, noteRevision: nil)
    }

    public init(questionNumber: UInt64?, question: HistorySegment?, method: HistoryMatchMethod,
                noteID: NoteID?, noteRevision: UInt64?, elapsedMicros: Int64? = nil) {
        self.questionNumber = questionNumber
        self.question = question
        self.decidedAt = Date()
        self.method = method
        self.noteID = noteID?.rawValue
        self.noteTitle = nil
        self.noteRevision = noteRevision
        self.elapsedMicros = elapsedMicros
    }

    public var description: String {
        let label = questionNumber.map { "Question \($0)" } ?? "Manual selection"
        let note = noteID.map { id in noteRevision.map { "Revision \($0) · \(id)" } ?? id } ?? "No match"
        let context = question.map { " [\($0.timestamp)] \($0.text)" } ?? ""
        return "\(label) · \(method.rawValue) · \(note)\(context)"
    }
}

public struct HistoryQuestion: Codable, Equatable, Sendable {
    public let number: UInt64
    public let startMicros: Int64
    public let endMicros: Int64
    public let members: [UInt64]

    public init?(number: UInt64, segment: HistorySegment) {
        guard let start = segment.startMicros, let end = segment.endMicros,
              start < end, let members = segment.questionMembers, !members.isEmpty else { return nil }
        self.number = number
        self.startMicros = start
        self.endMicros = end
        self.members = members
    }
}

public enum HistoryEvent: Codable, Equatable, Sendable {
    case segment(HistorySegment)
    case question(HistoryQuestion)
    case match(HistoryMatch)
}

public struct HistoryCleanup: Codable, Equatable, Sendable {
    public let text: String
    public let model: String
    public let date: Date

    public init(text: String, model: String, date: Date = Date()) {
        self.text = text
        self.model = model
        self.date = date
    }
}

public struct HistoryDetail: Sendable, Identifiable {
    public var id: UUID { session.id }
    public let session: HistorySession
    public let events: [HistoryEvent]
    public let cleanup: HistoryCleanup?

    public init(session: HistorySession, events: [HistoryEvent], cleanup: HistoryCleanup?) {
        self.session = session
        self.events = events
        self.cleanup = cleanup
    }

    public var allSegments: [HistorySegment] {
        events.enumerated().compactMap { index, event -> (Int, HistorySegment)? in
            guard case .segment(let segment) = event else { return nil }
            return (index, segment)
        }.sorted { lhs, rhs in
            if let lStart = lhs.1.startMicros, let rStart = rhs.1.startMicros, lStart != rStart {
                return lStart < rStart
            }
            if lhs.1.start != rhs.1.start {
                return lhs.1.start < rhs.1.start
            }
            if let lSeq = lhs.1.acceptanceSequence, let rSeq = rhs.1.acceptanceSequence, lSeq != rSeq {
                return lSeq < rSeq
            }
            return lhs.0 < rhs.0
        }.map { $0.1 }
    }

    public var segments: [HistorySegment] {
        let all = allSegments
        let superseded = Set(all.flatMap { $0.replaces ?? [] })
        return all.filter { segment in
            segment.acceptanceSequence.map { !superseded.contains($0) } ?? true
        }
    }

    public var matches: [HistoryMatch] {
        events.compactMap {
            guard case .match(let match) = $0 else { return nil }
            return match
        }
    }

    public var rawTranscript: String {
        let all = allSegments
        let superseded = Set(all.flatMap { $0.replaces ?? [] })
        return all.map { segment in
            let revised = segment.acceptanceSequence.map(superseded.contains) ?? false
            return "[\(segment.timestamp)] \(revised ? "[Superseded] " : "")\(segment.text)"
        }.joined(separator: "\n")
    }

    public func plainText(cleaned: Bool = false, includeReferences: Bool = false) -> String {
        let iso = ISO8601DateFormatter()
        let end = session.endedAt.map { iso.string(from: $0) } ?? "Unknown"
        let status = session.interrupted == true || session.endedAt == nil ? "Interrupted" : "Complete"
        let published = cleaned ? cleanup : nil
        var output = """
        Interview session
        Started \(iso.string(from: session.startedAt))
        Ended \(end)
        Transcription \(session.transcriptionMethod)
        Status \(status)

        \(published == nil ? "Raw transcript" : "Machine-formatted transcript")
        \(published?.text ?? rawTranscript)
        """
        if includeReferences {
            output += "\n\nMatching decisions"
            for match in matches {
                let context = match.questionNumber.map { "Question \($0)" } ?? "Manual selection"
                let reference = match.noteID.map { id in
                    match.noteRevision.map { "Revision \($0) · \(id)" } ?? id
                } ?? "No match"
                output += "\n\(context) · \(match.method.rawValue) · \(reference)"
            }
        }
        return output + "\n"
    }
}

/// Use from a single writer. Each event is committed by atomic rename, so a
/// process interruption leaves the preceding transcript segments readable.
public struct SessionHistoryStore: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    public func create(_ session: HistorySession) throws {
        try FileManager.default.createDirectory(
            at: directory(session.id), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try update(session)
    }

    public func update(_ session: HistorySession) throws {
        try write(session, to: metadata(session.id))
    }

    public func append(_ event: HistoryEvent, sessionID: UUID, sequence: UInt64) throws {
        let filename = String(format: "%020llu.event", sequence)
        try write(event, to: directory(sessionID).appendingPathComponent(filename))
    }

    public func saveCleanup(_ cleanup: HistoryCleanup, sessionID: UUID) throws {
        try write(cleanup, to: cleanupFile(sessionID))
    }

    public func sessions() throws -> [HistorySession] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        return try contents(root).compactMap { url -> HistorySession? in
            guard let id = UUID(uuidString: url.lastPathComponent),
                  FileManager.default.fileExists(atPath: metadata(id).path) else { return nil }
            return try read(HistorySession.self, from: metadata(id))
        }.sorted { ($0.startedAt, $0.id.uuidString) > ($1.startedAt, $1.id.uuidString) }
    }

    public func detail(_ id: UUID) throws -> HistoryDetail {
        let session = try read(HistorySession.self, from: metadata(id))
        let events = try contents(directory(id))
            .filter { $0.pathExtension == "event" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { try read(HistoryEvent.self, from: $0) }
        let cleanupURL = cleanupFile(id)
        let cleanup = FileManager.default.fileExists(atPath: cleanupURL.path)
            ? try read(HistoryCleanup.self, from: cleanupURL) : nil
        return HistoryDetail(session: session, events: events, cleanup: cleanup)
    }

    public func delete(_ id: UUID) throws {
        try remove(directory(id))
    }

    public func deleteAll() throws {
        for session in try sessions() { try delete(session.id) }
    }

    private func remove(_ url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    private func directory(_ id: UUID) -> URL {
        root.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func metadata(_ id: UUID) -> URL {
        directory(id).appendingPathComponent("session.json")
    }

    private func cleanupFile(_ id: UUID) -> URL {
        directory(id).appendingPathComponent("cleanup.json")
    }

    private func contents(_ url: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
    }

    private func read<Value: Decodable>(_ type: Value.Type, from url: URL) throws -> Value {
        try JSONDecoder().decode(type, from: Data(contentsOf: url))
    }

    private func write(_ value: some Encodable, to url: URL) throws {
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
    }
}
