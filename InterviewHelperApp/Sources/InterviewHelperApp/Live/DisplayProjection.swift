import Foundation
import NoteCore

enum DisplayProjection: Sendable {
    static func projectContent(
        selection: LiveSelectionState?,
        transcript: String?,
        isTranscriptVisible: Bool,
        noHit: Bool,
        snapshot: NoteSnapshot
    ) -> OverlayContent {
        let visibleTranscript = isTranscriptVisible ? normalizedNonEmpty(transcript) : nil

        guard let selection,
              selection.revision == snapshot.revision,
              let note = snapshot.notes.first(where: { $0.id == selection.selectedID }) else {
            return .empty(transcript: visibleTranscript, noHit: noHit)
        }

        let rows: [DisplayRow] = note.points.enumerated().compactMap { index, point in
            let keyword = normalizedNonEmpty(point.keyword)
            let starter = normalizedNonEmpty(point.starter)
            guard keyword != nil || starter != nil else {
                return nil
            }
            return DisplayRow(
                number: index + 1,
                keyword: keyword,
                starter: starter
            )
        }

        let resolvedCandidateIDs = resolveCandidateIDs(
            selection.candidateIDs,
            primaryID: note.id,
            in: snapshot
        )
        var byID: [NoteID: Note] = [:]
        byID.reserveCapacity(snapshot.notes.count)
        for item in snapshot.notes {
            byID[item.id] = item
        }
        let candidates: [Candidate] = resolvedCandidateIDs.compactMap { id in
            guard let item = byID[id] else {
                return nil
            }
            return Candidate(id: item.id, title: item.title)
        }

        let display = DisplayB(
            id: note.id,
            title: note.title,
            transcript: visibleTranscript,
            rows: rows,
            source: selection.source,
            candidates: candidates
        )

        let fullAnswer = normalizedNonEmpty(note.fullAnswer)
        let expanded = selection.expanded && fullAnswer != nil
        return .selected(display, fullAnswer: fullAnswer, expanded: expanded)
    }

    static func resolveCandidateIDs(
        _ candidateIDs: [NoteID],
        primaryID: NoteID,
        in snapshot: NoteSnapshot
    ) -> [NoteID] {
        let validIDs = Set(snapshot.notes.map(\.id))
        guard validIDs.contains(primaryID) else {
            return []
        }

        var ordered: [NoteID] = []
        ordered.reserveCapacity(3)
        var seen = Set<NoteID>()

        for id in candidateIDs where validIDs.contains(id) {
            if seen.insert(id).inserted {
                ordered.append(id)
                if ordered.count == 3 {
                    break
                }
            }
        }

        if !seen.contains(primaryID) {
            ordered.insert(primaryID, at: 0)
            if ordered.count > 3 {
                ordered = Array(ordered.prefix(3))
            }
        }

        return ordered
    }

    static func formatAudioStatus(_ status: AudioStatus?) -> String? {
        guard let status else {
            return nil
        }
        switch status {
        case .stopped:
            return nil
        case .checking, .needsPermission, .needsAssets, .downloading, .listening, .listeningWithCoreAudio, .listeningWithScreenCaptureFallback, .failed:
            return status.userFacingSummary
        }
    }

    static func formatACPStatus(_ status: ACPStatus?) -> String? {
        guard let status else {
            return nil
        }
        switch status {
        case .stopped:
            return nil
        case .starting:
            return "Starting agy (local matching active)"
        case .ready:
            return "agy ready (Helium Medium)"
        case .missingCLI:
            return "agy CLI not found — local matching active"
        case .loggedOut:
            return "agy not signed in — local matching active"
        case .offline:
            return "agy offline — local matching active"
        case .quota:
            return "agy quota reached — local matching active"
        case .error(let transportError):
            switch transportError {
            case .unavailable:
                return "agy unavailable — local matching active"
            case .offline:
                return "agy offline — local matching active"
            case .quotaExceeded:
                return "agy quota reached — local matching active"
            case .processFailed:
                return "agy process failed — local matching active"
            case .protocolFailure:
                return "agy protocol error — local matching active"
            case .timeout:
                return "agy timed out — local matching active"
            }
        }
    }

    static func formatImportMessages(snapshot: NoteSnapshot) -> [String] {
        guard snapshot.revision > 0 || !snapshot.notes.isEmpty || !snapshot.diagnostics.isEmpty else {
            return []
        }

        let noteCount = snapshot.notes.count
        let questionCount = snapshot.notes.compactMap(\.questionEntry).count
        let noteWord = noteCount == 1 ? "note" : "notes"
        var messages: [String] = [
            "Loaded \(noteCount) \(noteWord) (\(questionCount) with Q) — revision \(snapshot.revision)"
        ]

        for diagnostic in snapshot.diagnostics {
            messages.append(formatDiagnostic(diagnostic))
        }
        return messages
    }

    static func formatImportFailure(_ error: NoteStoreError) -> [String] {
        switch error {
        case .unreadable:
            return ["Import failed: could not read the selected file. Previous notes kept."]
        case .invalidUTF8:
            return ["Import failed: file is not valid UTF-8. Previous notes kept."]
        case .rejected(let diagnostics):
            let issueWord = diagnostics.count == 1 ? "issue" : "issues"
            var messages: [String] = [
                "Import rejected: no usable notes (\(diagnostics.count) \(issueWord)). Previous notes kept."
            ]
            for diagnostic in diagnostics {
                messages.append(formatDiagnostic(diagnostic))
            }
            return messages
        case .open:
            return ["Storage error: could not open local note store."]
        case .incompatibleSchema:
            return ["Storage error: local note store schema is incompatible."]
        case .corrupt:
            return ["Storage error: local note store data is corrupt."]
        case .write:
            return ["Import failed: could not save notes locally. Previous notes kept."]
        }
    }

    static func formatDiagnostic(_ diagnostic: StoredDiagnostic) -> String {
        let severity = diagnostic.severity.rawValue.uppercased()
        let sectionSuffix = diagnostic.sectionLine.map { " (section line \($0))" } ?? ""
        return "\(severity) [\(diagnostic.code.rawValue)] line \(diagnostic.line)\(sectionSuffix): \(diagnostic.message)"
    }

    static func normalizedNonEmpty(_ text: String?) -> String? {
        guard let text else {
            return nil
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
