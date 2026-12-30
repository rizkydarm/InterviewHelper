import NoteCore
import SwiftUI

struct OverlayView: View {
    let content: OverlayContent
    let textSize: OverlayTextSize
    var onAction: ((OverlayAction) -> Void)?

    init(
        content: OverlayContent,
        textSize: OverlayTextSize,
        onAction: ((OverlayAction) -> Void)? = nil
    ) {
        self.content = content
        self.textSize = textSize
        self.onAction = onAction
    }

    init(
        display: DisplayB,
        textSize: OverlayTextSize,
        onAction: ((OverlayAction) -> Void)? = nil
    ) {
        self.init(
            content: .selected(display, fullAnswer: nil, expanded: false),
            textSize: textSize,
            onAction: onAction
        )
    }

    private var cardBackground: Color {
        Color(red: 0.07, green: 0.08, blue: 0.10).opacity(0.86)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Non-interactive drag zone: title, transcript, and note body.
            // WindowDragGesture is scoped strictly here so clicks on the
            // candidate pills and action buttons below are never eaten (issue #24).
            contentRegion
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .gesture(WindowDragGesture())

            Rectangle()
                .fill(Color.white.opacity(0.10))
                .frame(height: 1)
                .padding(.horizontal, 12)

            // Interactive controls sit outside the drag gesture subtree.
            controlsRegion
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: textSize.panelWidth, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(.ultraThinMaterial)
        .background(cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
        }
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var contentRegion: some View {
        switch content {
        case .empty(let transcript, let noHit):
            emptyBody(transcript: transcript, noHit: noHit)
        case .selected(let display, let fullAnswer, let expanded):
            selectedBody(display: display, fullAnswer: fullAnswer, expanded: expanded)
        }
    }

    @ViewBuilder
    private func emptyBody(transcript: String?, noHit: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(noHit ? "No matching note" : "Listening for question")
                .font(.system(size: textSize.titlePointSize, weight: .medium))
                .foregroundStyle(Color.white.opacity(noHit ? 0.80 : 0.62))
                .lineLimit(1)

            if let transcript = normalizedText(transcript) {
                Text(transcript)
                    .font(.system(size: textSize.transcriptPointSize, weight: .regular))
                    .foregroundStyle(Color.white.opacity(0.68))
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .lineSpacing(textSize.lineSpacing)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private func selectedBody(
        display: DisplayB,
        fullAnswer: String?,
        expanded: Bool
    ) -> some View {
        let visibleRows = filteredRows(for: display)
        let trimmedAnswer = normalizedText(fullAnswer)
        let showFullAnswer = expanded && trimmedAnswer != nil

        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(display.title)
                        .font(.system(size: textSize.titlePointSize, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.96))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)

                    Spacer(minLength: 4)

                    if let sourceLabel = display.source.quietLabel {
                        Text(sourceLabel)
                            .font(.system(size: textSize.sourcePointSize, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.52))
                            .lineLimit(1)
                    }
                }

                if let transcript = normalizedText(display.transcript) {
                    Text(transcript)
                        .font(.system(size: textSize.transcriptPointSize, weight: .regular))
                        .foregroundStyle(Color.white.opacity(0.68))
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .lineSpacing(textSize.lineSpacing)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if showFullAnswer, let answer = trimmedAnswer {
                Rectangle()
                    .fill(Color.white.opacity(0.08))
                    .frame(height: 1)

                ScrollView {
                    Text(answer)
                        .font(.system(size: textSize.starterPointSize, weight: .regular))
                        .foregroundStyle(Color.white.opacity(0.92))
                        .lineSpacing(textSize.lineSpacing + 1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxHeight: 260)
            } else if !visibleRows.isEmpty {
                Rectangle()
                    .fill(Color.white.opacity(0.08))
                    .frame(height: 1)

                VStack(alignment: .leading, spacing: 6) {
                    ForEach(visibleRows) { row in
                        OverlayRowView(row: row, textSize: textSize)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var controlsRegion: some View {
        let candidates = content.visibleCandidates
        let activeID = content.display?.id

        VStack(alignment: .leading, spacing: 6) {
            if !candidates.isEmpty {
                HStack(spacing: 4) {
                    ForEach(Array(candidates.enumerated()), id: \.element.id) { index, candidate in
                        candidateButton(
                            slot: index + 1,
                            candidate: candidate,
                            isSelected: candidate.id == activeID
                        )
                    }
                }
            }

            HStack(spacing: 6) {
                answerToggleButton

                Spacer(minLength: 4)

                Button {
                    onAction?(.shortcut(.openSearch))
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: max(9, textSize.sourcePointSize), weight: .medium))
                        Text("Search")
                            .font(.system(size: max(9, textSize.sourcePointSize), weight: .medium))
                    }
                    .foregroundStyle(Color.white.opacity(0.76))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.white.opacity(0.08))
                    .clipShape(Capsule(style: .continuous))
                    .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Search notes")
            }
        }
    }

    @ViewBuilder
    private var answerToggleButton: some View {
        if case .selected(_, let fullAnswer, let expanded) = content {
            let hasAnswer = normalizedText(fullAnswer) != nil
            let isExpanded = expanded && hasAnswer

            Button {
                onAction?(.shortcut(.toggleAnswer))
            } label: {
                Text(hasAnswer ? (isExpanded ? "Short Notes" : "Full Answer") : "No full answer")
                    .font(.system(size: max(9, textSize.sourcePointSize), weight: .medium))
                    .foregroundStyle(
                        hasAnswer
                            ? Color.white.opacity(isExpanded ? 0.96 : 0.78)
                            : Color.white.opacity(0.40)
                    )
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        hasAnswer
                            ? Color.white.opacity(isExpanded ? 0.18 : 0.08)
                            : Color.white.opacity(0.04)
                    )
                    .clipShape(Capsule(style: .continuous))
                    .contentShape(Capsule(style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(!hasAnswer)
            .accessibilityLabel(hasAnswer ? (isExpanded ? "Show short notes" : "Show full answer") : "No full answer available")
        }
    }

    private func candidateButton(slot: Int, candidate: Candidate, isSelected: Bool) -> some View {
        Button {
            onAction?(.shortcut(.selectCandidate(slot)))
        } label: {
            HStack(spacing: 4) {
                Text(verbatim: "\(slot)")
                    .font(.system(size: max(9, textSize.sourcePointSize), weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(
                        isSelected
                            ? Color.white.opacity(0.95)
                            : Color.white.opacity(0.48)
                    )

                Text(candidate.title)
                    .font(.system(size: max(9, textSize.sourcePointSize), weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(
                        isSelected
                            ? Color.white.opacity(0.96)
                            : Color.white.opacity(0.68)
                    )
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isSelected
                    ? Color.white.opacity(0.18)
                    : Color.white.opacity(0.06)
            )
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Candidate \(slot): \(candidate.title)")
    }

    private func filteredRows(for display: DisplayB) -> [DisplayRow] {
        display.rows.filter { row in
            let hasKeyword = normalizedText(row.keyword) != nil
            let hasStarter = normalizedText(row.starter) != nil
            return hasKeyword || hasStarter
        }
    }

    private func normalizedText(_ text: String?) -> String? {
        guard let text else {
            return nil
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
