import Foundation
import NoteCore

enum OverlayFixture {
    static func sample(includeTranscript: Bool) -> DisplayB {
        guard let noteID = NoteID(rawValue: "n001") else {
            preconditionFailure("Static fixture NoteID must remain valid.")
        }

        return DisplayB(
            id: noteID,
            title: "砂漠天文台の夜間当番",
            transcript: includeTranscript ? "砂嵐の日に機材を守るため、どんな対応をしましたか？" : nil,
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
