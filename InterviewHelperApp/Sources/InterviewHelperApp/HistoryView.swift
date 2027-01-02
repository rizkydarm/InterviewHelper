import AppKit
import Foundation
import NoteCore
import SwiftUI
import UniformTypeIdentifiers

struct HistoryView: View {
    let history: InterviewHistory
    let cliPath: () -> String?

    @State private var sessions: [HistorySession] = []
    @State private var selection: UUID?
    @State private var detail: HistoryDetail?
    @State private var showingCleaned = false
    @State private var reviewing: HistoryDetail?
    @State private var excluded: Set<Int> = []
    @State private var confirmation: Confirmation?
    @State private var exportDocument: HistoryTextExport?
    @State private var isExporting = false
    @State private var includeReferences = false
    @State private var loadError: String?

    private enum Confirmation: Identifiable {
        case delete(UUID), deleteAll, enableExpiry(Int)

        var id: String { title }

        var title: String {
            switch self {
            case .delete: return "Delete this session?"
            case .deleteAll: return "Delete all session history?"
            case .enableExpiry: return "Enable 30-day retention?"
            }
        }

        var message: String {
            switch self {
            case .delete, .deleteAll:
                return "This removes saved history from this app. Existing exports, backups and text sent to Google cannot be recalled."
            case .enableExpiry(let count):
                if count > 0 {
                    return "Closed sessions older than 30 days will be removed automatically. \(count) saved session(s) will be removed immediately."
                }
                return "Closed sessions older than 30 days will be removed automatically. No saved sessions will be removed immediately."
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Toggle("Save session history", isOn: Binding(
                    get: { history.isEnabled },
                    set: history.setEnabled
                ))
                .help("Applies to the next interview. System playback can include other apps. Finalized text and note references are saved locally on this Mac.")
                Spacer()
                Button("Delete All…", role: .destructive) { confirmation = .deleteAll }
                    .disabled(history.activeID != nil || (sessions.isEmpty && loadError == nil))
            }

            Toggle("Delete closed sessions after 30 days", isOn: Binding(
                get: { history.expiresAfter30Days },
                set: { enable in
                    if enable {
                        Task {
                            let affected = await history.expirableSessionCount()
                            confirmation = .enableExpiry(affected)
                        }
                    } else {
                        Task { await history.setRetention(false) }
                    }
                }
            ))

            if let message = loadError ?? history.errorMessage {
                Text(message)
                    .foregroundStyle(.red)
            }

            HSplitView {
                List(selection: $selection) {
                    ForEach(sessions) { session in
                        Text(session.startedAt.formatted(date: .abbreviated, time: .shortened))
                            .tag(session.id)
                    }
                }
                .overlay {
                    if sessions.isEmpty {
                        Text("No saved sessions").foregroundStyle(.secondary)
                    }
                }
                .frame(minWidth: 150, idealWidth: 170)

                if let detail {
                    sessionDetail(detail)
                        .frame(minWidth: 250, maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Text("Select a session")
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 250, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .padding()
        .frame(minWidth: 440, minHeight: 400)
        .task(id: history.revision) { await reload() }
        .task(id: selection) { await reloadDetail() }
        .onChange(of: selection) {
            showingCleaned = false
        }
        .confirmationDialog(
            confirmation?.title ?? "",
            isPresented: Binding(
                get: { confirmation != nil },
                set: { if !$0 { confirmation = nil } }
            ),
            titleVisibility: .visible,
            presenting: confirmation
        ) { action in
            switch action {
            case .delete(let id):
                Button("Delete Session", role: .destructive) { Task { await history.delete(id) } }
            case .deleteAll:
                Button("Delete All \(sessions.count) Sessions", role: .destructive) { Task { await history.deleteAll() } }
            case .enableExpiry:
                Button("Enable 30-Day Retention", role: .destructive) { Task { await history.setRetention(true) } }
            }
        } message: { action in
            Text(action.message)
        }
        .sheet(item: $reviewing) { reviewed in
            VStack(alignment: .leading, spacing: 12) {
                Text("Send transcript to Google via agy?").font(.headline)
                Text("Model: \(AgyEffort.saved.modelID). Review the exact transcript text below. Included chunks can contain the entire conversation. Deselect sensitive segments before sending.")
                ScrollView {
                    VStack(alignment: .leading) {
                        ForEach(Array(reviewed.segments.enumerated()), id: \.offset) { index, segment in
                            Toggle(isOn: Binding(
                                get: { !excluded.contains(index) },
                                set: { include in
                                    if include { excluded.remove(index) } else { excluded.insert(index) }
                                }
                            )) {
                                Text(segment.text).textSelection(.enabled)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    Button("Cancel") { reviewing = nil }
                    Spacer()
                    Button("Send to Google and Clean Up") {
                        let path = cliPath()
                        let omitted = excluded
                        reviewing = nil
                        Task { await history.cleanup(reviewed.session.id, reviewed: reviewed.segments, excluded: omitted, cliPath: path) }
                    }
                    .disabled(!history.canClean || excluded.count == reviewed.segments.count)
                }
            }
            .padding()
            .frame(minWidth: 480, minHeight: 360)
        }
        .fileExporter(
            isPresented: $isExporting,
            document: exportDocument,
            contentType: HistoryTextExport.type,
            defaultFilename: "Interview-\(detail?.session.startedAt.formatted(.iso8601.year().month().day()) ?? "Session").txt"
        ) { result in
            if case .failure = result { loadError = "Could not export the session." }
        }
    }

    private func sessionDetail(_ detail: HistoryDetail) -> some View {
        let session = detail.session
        let raw = detail.rawTranscript
        let isActive = history.activeID == session.id
        let end = session.endedAt?.formatted(date: .abbreviated, time: .shortened)
            ?? (isActive ? "In progress" : "Unknown")
        let methods = Set(detail.matches.map { $0.method.rawValue }).sorted().joined(separator: ", ")

        return VStack(alignment: .leading, spacing: 8) {
            LabeledContent("Started", value: session.startedAt.formatted(date: .abbreviated, time: .shortened))
            LabeledContent("Ended", value: end)
            if session.endedAt == nil, !isActive, let lastCommit = session.lastCommitAt {
                LabeledContent("Last saved", value: lastCommit.formatted(date: .abbreviated, time: .shortened))
            }
            if session.interrupted == true { Text("Interrupted · Saved portion only") }
            if !isActive {
                if history.expiresAfter30Days {
                    let expiry = session.retentionAnchor.addingTimeInterval(30 * 86_400)
                    LabeledContent("Expires", value: expiry.formatted(date: .abbreviated, time: .omitted))
                } else {
                    LabeledContent("Retention", value: "Kept until deleted")
                }
            }
            LabeledContent("Transcription", value: session.transcriptionMethod)
            LabeledContent("Matching", value: methods.isEmpty ? "No decisions" : methods)

            Toggle("Include note references in exports", isOn: $includeReferences)

            ViewThatFits(in: .horizontal) {
                HStack { sessionActions(session.id, canClean: !isActive && !detail.segments.isEmpty) }
                VStack(alignment: .leading) { sessionActions(session.id, canClean: !isActive && !detail.segments.isEmpty) }
            }

            Picker("Transcript", selection: $showingCleaned) {
                Text("Raw").tag(false)
                Text("Machine-formatted").tag(true)
            }
            .pickerStyle(.segmented)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if showingCleaned {
                        if let cleanup = detail.cleanup {
                            LabeledContent("Model", value: cleanup.model)
                            LabeledContent("Cleaned", value: cleanup.date.formatted(date: .abbreviated, time: .shortened))
                            Text(cleanup.text).textSelection(.enabled)
                        } else {
                            Text("No cleaned transcript").foregroundStyle(.secondary)
                        }
                    } else {
                        Text(raw.isEmpty ? "No transcript segments" : raw)
                            .textSelection(.enabled)
                    }

                    if !detail.matches.isEmpty {
                        Divider()
                        Text("Matching decisions").font(.headline)
                        ForEach(Array(detail.matches.enumerated()), id: \.offset) { _, match in
                            Text(match.description).textSelection(.enabled)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.leading, 8)
    }

    @ViewBuilder
    private func sessionActions(_ id: UUID, canClean: Bool) -> some View {
        Button("Review for agy Cleanup…") {
            excluded = []
            reviewing = detail
        }
        .disabled(!canClean || !history.canClean)
        if history.cleaningID == id {
            ProgressView().controlSize(.small).accessibilityLabel("Cleaning transcript")
            if let progress = history.cleaningProgress {
                Text(progress).foregroundStyle(.secondary)
            }
            Button("Cancel Cleanup", action: history.cancelCleanup)
        }
        Button("Export Raw Text…") {
            guard let detail else { return }
            exportDocument = HistoryTextExport(text: detail.plainText(includeReferences: includeReferences))
            isExporting = true
        }
        .disabled(history.activeID == id)
        if let detail, detail.cleanup != nil {
            Button("Export Cleaned Text…") {
                exportDocument = HistoryTextExport(text: detail.plainText(cleaned: true, includeReferences: includeReferences))
                isExporting = true
            }
            .disabled(history.activeID == id)
        }
        Button("Delete Session…", role: .destructive) { confirmation = .delete(id) }
            .disabled(history.activeID == id)
    }

    private func reload() async {
        do {
            let saved = try await history.sessions()
            guard !Task.isCancelled else { return }
            sessions = saved
            if let selection, !sessions.contains(where: { $0.id == selection }) {
                self.selection = nil
            }
            await reloadDetail()
        } catch {
            loadError = "Could not load session history."
        }
    }

    private func reloadDetail() async {
        let selected = selection
        do {
            let loaded: HistoryDetail?
            if let selected { loaded = try await history.detail(selected) } else { loaded = nil }
            guard !Task.isCancelled, selection == selected else { return }
            detail = loaded
            loadError = nil
        } catch {
            guard !Task.isCancelled, selection == selected else { return }
            detail = nil
            loadError = "Could not read the selected session."
        }
    }
}

private struct HistoryTextExport: FileDocument {
    static let type = UTType.plainText
    static var readableContentTypes: [UTType] { [type] }

    let text: String

    init(text: String) { self.text = text }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents,
              let text = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.text = text
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}
