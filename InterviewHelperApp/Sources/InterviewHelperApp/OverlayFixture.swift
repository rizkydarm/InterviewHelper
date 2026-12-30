import Foundation
import NoteCore

enum OverlayFixture {
    static let sampleMarkdown: String = """
    ## 月面図書館での工夫
    Q: 月面図書館ではどんな工夫をしましたか？
    Keywords: 返却箱, 色分け
    - 無重力でも本が飛び出さないように…
    - 返却先が一目で分かるように…
    ---
    返却箱に柔らかいふたを付けました。さらに、棚ごとに箱を色分けしました。

    ## 軌道植物園の自動化
    Keywords: 水分センサー, 定期通知
    - 乾燥に早く気づける仕組みを…
    - 当番の負担を減らす通知を…
    ---
    鉢ごとに水分センサーを配置し、閾値を下回ったら自動で通知する仕組みを作りました。

    ## 深海気象局での連携
    Q: 他部署との連携で意識したことは何ですか？
    - 観測データの形式を事前にそろえて…
    - 緊急時の連絡手順を紙にも残して…
    ---
    通信が不安定な時間帯でも誤解が起きないよう、共有フォーマットと手順書を先に合意しました。

    ## 銀河郵便の配達改善
    Q: 配達ミスを減らすために何を取り組みましたか？
    Keywords: 二重確認, 仕分け表
    - 出発前に星域コードを声出し確認して…
    - 似た惑星名を色付きの仕分け表で分けて…

    ## 砂漠天文台の夜間当番
    Q: 砂嵐の日に機材をどう守りましたか？
    Keywords: 防塵カバー、予備電源、点検記録
    - 観測開始前に防塵カバーの密着を確認して…
    - 停電に備えて予備電源の残量を記録して…
    - 翌朝の点検記録をチームで共有して…
    ---
    砂嵐警報が出た日は防塵カバーを二重にし、予備電源の残量と点検記録を必ず翌朝に引き継ぎました。
    """

    static let sampleNotes: [Note] = MarkdownNoteParser.parse(sampleMarkdown).notes

    static let defaultSample: DisplayB = makeDefaultSample(includeTranscript: true)

    static let defaultTranscript: String = "砂嵐の日に機材を守るため、どんな対応をしましたか？"

    static func sample(includeTranscript: Bool) -> DisplayB {
        if includeTranscript {
            return defaultSample
        }
        return makeDefaultSample(includeTranscript: false)
    }

    static func sampleDisplay(
        for note: Note,
        transcript: String?,
        source: DisplaySource,
        candidates: [Candidate]
    ) -> DisplayB {
        let rows: [DisplayRow] = note.points.enumerated().compactMap { index, point in
            let keyword = normalizedOptional(point.keyword)
            let starter = normalizedOptional(point.starter)
            guard keyword != nil || starter != nil else {
                return nil
            }
            return DisplayRow(
                number: index + 1,
                keyword: keyword,
                starter: starter
            )
        }

        return DisplayB(
            id: note.id,
            title: note.title,
            transcript: transcript,
            rows: rows,
            source: source,
            candidates: Array(candidates.prefix(3))
        )
    }

    static func initialState(
        isTranscriptVisible: Bool = true,
        textSize: OverlayTextSize = .small
    ) -> OverlayState {
        let notes = sampleNotes
        guard let primary = notes.last else {
            return OverlayState(
                content: .empty(transcript: nil, noHit: false),
                search: nil,
                isRunning: false,
                isTranscriptVisible: isTranscriptVisible,
                textSize: textSize,
                audioStatus: nil,
                acpStatus: nil,
                importMessages: []
            )
        }

        let orderedCandidates = buildDefaultCandidates(primary: primary, from: notes)
        let display = sampleDisplay(
            for: primary,
            transcript: isTranscriptVisible ? defaultTranscript : nil,
            source: .fixture,
            candidates: orderedCandidates
        )

        return OverlayState(
            content: .selected(display, fullAnswer: primary.fullAnswer, expanded: false),
            search: nil,
            isRunning: false,
            isTranscriptVisible: isTranscriptVisible,
            textSize: textSize,
            audioStatus: nil,
            acpStatus: nil,
            importMessages: []
        )
    }

    private static func buildDefaultCandidates(primary: Note, from notes: [Note]) -> [Candidate] {
        var result: [Candidate] = [Candidate(id: primary.id, title: primary.title)]
        let preferredExtras = notes.filter { $0.id != primary.id && ($0.fullAnswer == nil || $0.question == nil) }
        for note in preferredExtras where result.count < 3 {
            result.append(Candidate(id: note.id, title: note.title))
        }
        for note in notes where result.count < 3 && !result.contains(where: { $0.id == note.id }) {
            result.append(Candidate(id: note.id, title: note.title))
        }
        return Array(result.prefix(3))
    }

    private static func normalizedOptional(_ value: String?) -> String? {
        guard let value else {
            return nil
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func makeDefaultSample(includeTranscript: Bool) -> DisplayB {
        if let primary = sampleNotes.last {
            return sampleDisplay(
                for: primary,
                transcript: includeTranscript ? defaultTranscript : nil,
                source: .fixture,
                candidates: buildDefaultCandidates(primary: primary, from: sampleNotes)
            )
        }

        guard let noteID = NoteID(rawValue: "n001") else {
            preconditionFailure("Static fixture NoteID must remain valid.")
        }

        return DisplayB(
            id: noteID,
            title: "砂漠天文台の夜間当番",
            transcript: includeTranscript ? defaultTranscript : nil,
            rows: [
                DisplayRow(
                    number: 1,
                    keyword: "防塵カバー",
                    starter: "観測開始前に防塵カバーの密着を確認して…"
                ),
                DisplayRow(
                    number: 2,
                    keyword: "予備電源",
                    starter: "停電に備えて予備電源の残量を記録して…"
                ),
                DisplayRow(
                    number: 3,
                    keyword: "点検記録",
                    starter: "翌朝の点検記録をチームで共有して…"
                ),
            ],
            source: .fixture,
            candidates: []
        )
    }
}
