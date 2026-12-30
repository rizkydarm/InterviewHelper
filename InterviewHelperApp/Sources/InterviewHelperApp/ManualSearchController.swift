import AppKit
import NoteCore
import Observation
import SwiftUI

struct SearchResultRow: Identifiable, Equatable, Sendable {
    let version: UInt64
    let candidate: Candidate

    var id: String {
        "\(version):\(candidate.id.rawValue)"
    }
}

@Observable
@MainActor
final class ManualSearchModel {
    var version: UInt64 = 0
    var query: String = ""
    var results: [Candidate] = []
    var resultRows: [SearchResultRow] = []
    var highlightedIndex: Int = 0
    var textSize: OverlayTextSize = .small
    var focusRequestToken: Int = 0

    func update(with search: SearchState, textSize: OverlayTextSize) {
        let isNewSession = version != search.version && search.query != query
        self.version = search.version
        self.results = search.results
        self.resultRows = search.results.map {
            SearchResultRow(version: search.version, candidate: $0)
        }
        self.textSize = textSize

        if isNewSession {
            self.query = search.query
            self.highlightedIndex = 0
        } else if resultRows.isEmpty {
            self.highlightedIndex = 0
        } else if highlightedIndex >= resultRows.count {
            self.highlightedIndex = resultRows.count - 1
        }
    }

    func moveSelection(by delta: Int) {
        guard !resultRows.isEmpty else {
            highlightedIndex = 0
            return
        }
        let next = highlightedIndex + delta
        highlightedIndex = min(max(next, 0), resultRows.count - 1)
    }

    var highlightedRow: SearchResultRow? {
        guard !resultRows.isEmpty, highlightedIndex >= 0, highlightedIndex < resultRows.count else {
            return nil
        }
        return resultRows[highlightedIndex]
    }
}

@MainActor
final class ManualSearchController: NSObject, NSWindowDelegate {
    private var panel: SearchPanel?
    private var hostingView: NSHostingView<ManualSearchView>?
    private let model = ManualSearchModel()
    private var priorForegroundApp: NSRunningApplication?
    private var isClosingProgrammatically = false

    var onAction: ((OverlayAction) -> Void)?

    var isPresented: Bool {
        panel?.isVisible ?? false
    }

    func update(
        search: SearchState?,
        textSize: OverlayTextSize,
        relativeTo overlayFrame: NSRect?
    ) {
        guard let search else {
            close(restoreFocus: true)
            return
        }

        let wasPresented = isPresented
        model.update(with: search, textSize: textSize)

        let panel = ensurePanel()
        if !wasPresented {
            capturePriorForegroundApp()
            model.query = search.query
            model.highlightedIndex = 0
            position(panel, relativeTo: overlayFrame)
            panel.orderFrontRegardless()
            NSApplication.shared.activate()
            panel.makeKeyAndOrderFront(nil)
            model.focusRequestToken &+= 1
        }
    }

    func close(restoreFocus: Bool = true) {
        guard let panel else {
            if restoreFocus {
                restorePriorForegroundApp()
            } else {
                priorForegroundApp = nil
            }
            return
        }

        if panel.isVisible {
            isClosingProgrammatically = true
            panel.orderOut(nil)
            isClosingProgrammatically = false
        }

        if restoreFocus {
            restorePriorForegroundApp()
        } else {
            priorForegroundApp = nil
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard !isClosingProgrammatically else {
            return
        }
        restorePriorForegroundApp()
        onAction?(.shortcut(.dismissSearch))
    }

    private func ensurePanel() -> SearchPanel {
        if let panel {
            return panel
        }

        let rect = NSRect(x: 0, y: 0, width: 380, height: 280)
        let panel = SearchPanel(contentRect: rect)
        panel.delegate = self
        panel.onEscape = { [weak self] in
            self?.onAction?(.shortcut(.dismissSearch))
        }

        let view = ManualSearchView(
            model: model,
            onQueryChanged: { [weak self] query in
                self?.model.query = query
                self?.model.highlightedIndex = 0
                self?.onAction?(.queryChanged(query))
            },
            onChooseCandidate: { [weak self] version, id in
                self?.onAction?(.chooseResult(version: version, id: id))
            },
            onDismiss: { [weak self] in
                self?.onAction?(.shortcut(.dismissSearch))
            }
        )

        let hostingView = NSHostingView(rootView: view)
        panel.contentView = hostingView
        self.panel = panel
        self.hostingView = hostingView
        return panel
    }

    private func position(_ panel: SearchPanel, relativeTo overlayFrame: NSRect?) {
        let size = panel.frame.size
        let screen = NSScreen.main ?? NSScreen.screens.first
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)

        let proposedOrigin: NSPoint
        if let overlayFrame {
            let belowY = overlayFrame.minY - size.height - 10
            let y = belowY >= visibleFrame.minY ? belowY : overlayFrame.maxY + 10
            proposedOrigin = NSPoint(x: overlayFrame.origin.x, y: y)
        } else {
            proposedOrigin = NSPoint(
                x: (visibleFrame.midX - size.width / 2).rounded(),
                y: (visibleFrame.midY - size.height / 2).rounded()
            )
        }

        let minX = visibleFrame.minX
        let maxX = max(minX, visibleFrame.maxX - size.width)
        let minY = visibleFrame.minY
        let maxY = max(minY, visibleFrame.maxY - size.height)

        let clamped = NSPoint(
            x: min(max(proposedOrigin.x, minX), maxX).rounded(),
            y: min(max(proposedOrigin.y, minY), maxY).rounded()
        )
        panel.setFrameOrigin(clamped)
    }

    private func capturePriorForegroundApp() {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        if let frontmost = NSWorkspace.shared.frontmostApplication,
           frontmost.processIdentifier != currentPID {
            priorForegroundApp = frontmost
        }
    }

    private func restorePriorForegroundApp() {
        guard let prior = priorForegroundApp else {
            return
        }
        priorForegroundApp = nil
        if !prior.isTerminated {
            prior.activate()
        }
    }
}

@MainActor
private final class SearchPanel: NSPanel {
    var onEscape: (() -> Void)?

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        level = .statusBar
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    }

    override var canBecomeKey: Bool {
        true
    }

    override var canBecomeMain: Bool {
        false
    }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}

private struct ManualSearchView: View {
    let model: ManualSearchModel
    let onQueryChanged: (String) -> Void
    let onChooseCandidate: (UInt64, NoteID) -> Void
    let onDismiss: () -> Void

    private var surfaceFill: Color {
        Color(red: 0.08, green: 0.09, blue: 0.11).opacity(0.92)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.55))

                SearchInputField(
                    text: Binding(
                        get: { model.query },
                        set: { newValue in onQueryChanged(newValue) }
                    ),
                    placeholder: "Search notes (keyword, title, question)…",
                    fontSize: max(12, model.textSize.basePointSize + 1),
                    focusRequestToken: model.focusRequestToken,
                    onMoveSelection: { delta in model.moveSelection(by: delta) },
                    onSubmit: {
                        if let row = model.highlightedRow {
                            onChooseCandidate(row.version, row.candidate.id)
                        }
                    },
                    onCancel: onDismiss
                )
                .frame(height: 24)

                Button(action: onDismiss) {
                    Text(verbatim: "Esc")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.60))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss search")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.white.opacity(0.07))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            Rectangle()
                .fill(Color.white.opacity(0.10))
                .frame(height: 1)

            if model.resultRows.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(
                        model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? "Type a keyword, title, or question fragment"
                            : "No matching notes"
                    )
                    .font(.system(size: max(11, model.textSize.basePointSize - 1)))
                    .foregroundStyle(Color.white.opacity(0.55))
                }
                .frame(maxWidth: .infinity, minHeight: 140, alignment: .center)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(model.resultRows.enumerated()), id: \.element.id) { index, row in
                            let isHighlighted = index == model.highlightedIndex
                            let capturedVersion = row.version
                            let capturedID = row.candidate.id
                            Button {
                                onChooseCandidate(capturedVersion, capturedID)
                            } label: {
                                HStack(spacing: 8) {
                                    Text(verbatim: "\(index + 1)")
                                        .font(.system(size: 10, weight: .medium))
                                        .monospacedDigit()
                                        .foregroundStyle(
                                            isHighlighted
                                                ? Color.white.opacity(0.85)
                                                : Color.white.opacity(0.45)
                                        )
                                        .frame(width: 16, alignment: .trailing)

                                    Text(row.candidate.title)
                                        .font(.system(size: max(12, model.textSize.basePointSize), weight: isHighlighted ? .semibold : .regular))
                                        .foregroundStyle(
                                            isHighlighted
                                                ? Color.white.opacity(0.96)
                                                : Color.white.opacity(0.82)
                                        )
                                        .lineLimit(1)
                                        .truncationMode(.tail)

                                    Spacer(minLength: 4)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    isHighlighted
                                        ? Color.white.opacity(0.16)
                                        : Color.clear
                                )
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 200)
            }
        }
        .padding(12)
        .frame(width: 380, alignment: .leading)
        .background(.ultraThinMaterial)
        .background(surfaceFill)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
        }
        .environment(\.colorScheme, .dark)
    }
}

private struct SearchInputField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let fontSize: CGFloat
    let focusRequestToken: Int
    let onMoveSelection: (Int) -> Void
    let onSubmit: () -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = NSFont.systemFont(ofSize: fontSize, weight: .regular)
        field.textColor = NSColor.white.withAlphaComponent(0.96)
        field.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [
                .foregroundColor: NSColor.white.withAlphaComponent(0.42),
                .font: NSFont.systemFont(ofSize: fontSize, weight: .regular),
            ]
        )
        field.delegate = context.coordinator
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        context.coordinator.parent = self
        nsView.font = NSFont.systemFont(ofSize: fontSize, weight: .regular)

        // Never overwrite while Japanese IME composition (marked text) is active.
        let hasMarkedText = (nsView.currentEditor() as? NSTextView)?.hasMarkedText() ?? false
        if !hasMarkedText && nsView.stringValue != text {
            nsView.stringValue = text
        }

        if context.coordinator.lastFocusToken != focusRequestToken {
            context.coordinator.lastFocusToken = focusRequestToken
            DispatchQueue.main.async {
                nsView.window?.makeFirstResponder(nsView)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: SearchInputField
        var lastFocusToken: Int = -1

        init(parent: SearchInputField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else {
                return
            }
            let hasMarkedText = (field.currentEditor() as? NSTextView)?.hasMarkedText() ?? false
            if hasMarkedText {
                return
            }
            let value = field.stringValue
            if parent.text != value {
                parent.text = value
            }
        }

        func control(
            _ control: NSControl,
            textView: NSTextView,
            doCommandBy commandSelector: Selector
        ) -> Bool {
            if textView.hasMarkedText() {
                return false
            }

            switch commandSelector {
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onCancel()
                return true
            case #selector(NSResponder.moveDown(_:)):
                parent.onMoveSelection(1)
                return true
            case #selector(NSResponder.moveUp(_:)):
                parent.onMoveSelection(-1)
                return true
            case #selector(NSResponder.insertNewline(_:)):
                parent.onSubmit()
                return true
            default:
                return false
            }
        }
    }
}
