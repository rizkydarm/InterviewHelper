import SwiftUI

struct OverlayView: View {
    let display: DisplayB
    let textSize: OverlayTextSize

    private var visibleTranscript: String? {
        guard let transcript = display.transcript, !transcript.isEmpty else {
            return nil
        }
        return transcript
    }

    private var visibleRows: [DisplayRow] {
        display.rows.filter { row in
            let hasKeyword = row.keyword.map { !$0.isEmpty } ?? false
            let hasStarter = row.starter.map { !$0.isEmpty } ?? false
            return hasKeyword || hasStarter
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(display.title)
                        .font(.system(size: textSize.titlePointSize, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)

                    Spacer(minLength: 4)

                    if let sourceLabel = display.source.quietLabel {
                        Text(sourceLabel)
                            .font(.system(size: textSize.sourcePointSize, weight: .medium))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }

                if let transcript = visibleTranscript {
                    Text(transcript)
                        .font(.system(size: textSize.transcriptPointSize, weight: .regular))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .lineSpacing(textSize.lineSpacing)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if !visibleRows.isEmpty {
                Rectangle()
                    .fill(Color.primary.opacity(0.08))
                    .frame(height: 1)

                VStack(alignment: .leading, spacing: 6) {
                    ForEach(visibleRows) { row in
                        OverlayRowView(row: row, textSize: textSize)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(width: textSize.panelWidth, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
        }
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .gesture(WindowDragGesture())
        .accessibilityElement(children: .contain)
    }
}
