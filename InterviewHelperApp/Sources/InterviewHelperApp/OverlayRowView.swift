import SwiftUI

struct OverlayRowView: View {
    let row: DisplayRow
    let textSize: OverlayTextSize

    private var keywordText: String? {
        guard let keyword = row.keyword, !keyword.isEmpty else {
            return nil
        }
        return keyword
    }

    private var starterText: String? {
        guard let starter = row.starter, !starter.isEmpty else {
            return nil
        }
        return starter
    }

    var body: some View {
        if keywordText != nil || starterText != nil {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: "\(row.number)")
                    .font(.system(size: textSize.numberPointSize, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: textSize.numberColumnWidth, alignment: .trailing)

                VStack(alignment: .leading, spacing: 2) {
                    if let keyword = keywordText {
                        Text(keyword)
                            .font(.system(size: textSize.keywordPointSize, weight: .semibold))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let starter = starterText {
                        Text(starter)
                            .font(.system(size: textSize.starterPointSize, weight: .regular))
                            .foregroundStyle(Color.primary.opacity(0.88))
                            .lineSpacing(textSize.lineSpacing)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .accessibilityElement(children: .combine)
        }
    }
}
