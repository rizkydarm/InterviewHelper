import Foundation
import XCTest
import NoteCore

@available(macOS 13.0, *)
final class MatchDecisionTests: XCTestCase {
    private func assertSendableAndEquatable<T: Sendable & Equatable>(_: T.Type) {}

    private func makeSelection(
        matched: String = "n001",
        alternatives: [String] = ["n002"],
        confidence: Double = 0.88,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> MatchSelection {
        let allRaw = [matched] + alternatives
        let allowed = Set(try allRaw.map { raw in
            try XCTUnwrap(NoteID(rawValue: raw), "Invalid NoteID \(raw)", file: file, line: line)
        })
        let altsJSON = alternatives.map { "\"\($0)\"" }.joined(separator: ",")
        let json = "{\"matched_id\":\"\(matched)\",\"alternatives\":[\(altsJSON)],\"confidence\":\(confidence)}"
        return try MatchResponseParser.parse(json, allowedIDs: allowed)
    }

    func testPublicTypeConformances() {
        assertSendableAndEquatable(MatchToken.self)
        assertSendableAndEquatable(MatchEvent.self)
        assertSendableAndEquatable(MatchDecision.self)
        XCTAssertEqual(MatchDecision.liveDeadlineDuration, .seconds(3))
    }

    func testValidatedJustBeforeDeadlineWinsAndTerminalRemainsImmutable() throws {
        let origin = ContinuousClock().now
        let deadline = origin.advanced(by: .seconds(3))
        let justBefore = origin.advanced(by: .nanoseconds(2_999_999_999))
        let token = MatchToken(interview: 1, question: 1, revision: 1)
        let selection = try makeSelection()

        let decided = MatchDecision.pending.applying(
            .validated(selection),
            token: token,
            active: token,
            now: justBefore,
            deadline: deadline
        )
        XCTAssertEqual(decided, .agy(selection))
        XCTAssertTrue(decided.isTerminal)

        // Subsequent expiry, failure, or invalidation cannot mutate a terminal decision.
        XCTAssertEqual(
            decided.applying(.expiry, token: token, active: token, now: deadline, deadline: deadline),
            .agy(selection)
        )
        XCTAssertEqual(
            decided.applying(.failed, token: token, active: token, now: justBefore, deadline: deadline),
            .agy(selection)
        )
        XCTAssertEqual(
            decided.applying(.invalidate, token: token, active: token, now: justBefore, deadline: deadline),
            .agy(selection)
        )
    }

    func testExactDeadlineBoundaryValidatedFirstWins() throws {
        let origin = ContinuousClock().now
        let deadline = origin.advanced(by: .seconds(3))
        let token = MatchToken(interview: 1, question: 2, revision: 1)
        let selection = try makeSelection(matched: "n002", alternatives: ["n003"])

        let first = MatchDecision.pending.applying(
            .validated(selection),
            token: token,
            active: token,
            now: deadline,
            deadline: deadline
        )
        XCTAssertEqual(first, .agy(selection))

        let afterExpiry = first.applying(
            .expiry,
            token: token,
            active: token,
            now: deadline,
            deadline: deadline
        )
        XCTAssertEqual(afterExpiry, .agy(selection))
    }

    func testExactDeadlineBoundaryExpiryFirstWins() throws {
        let origin = ContinuousClock().now
        let deadline = origin.advanced(by: .seconds(3))
        let token = MatchToken(interview: 1, question: 3, revision: 1)
        let selection = try makeSelection(matched: "n001", alternatives: [])

        let first = MatchDecision.pending.applying(
            .expiry,
            token: token,
            active: token,
            now: deadline,
            deadline: deadline
        )
        XCTAssertEqual(first, .local)
        XCTAssertTrue(first.isTerminal)

        let afterLateValidation = first.applying(
            .validated(selection),
            token: token,
            active: token,
            now: deadline,
            deadline: deadline
        )
        XCTAssertEqual(afterLateValidation, .local)
    }

    func testValidatedJustAfterDeadlineChoosesLocalEvenWithoutTimerEvent() throws {
        let origin = ContinuousClock().now
        let deadline = origin.advanced(by: .seconds(3))
        let justAfter = origin.advanced(by: .nanoseconds(3_000_000_001))
        let token = MatchToken(interview: 1, question: 4, revision: 1)
        let selection = try makeSelection()

        // Timer has not fired yet, but validated selection registers at now > deadline.
        let decided = MatchDecision.pending.applying(
            .validated(selection),
            token: token,
            active: token,
            now: justAfter,
            deadline: deadline
        )
        XCTAssertEqual(decided, .local)

        // Delayed timer arriving later keeps .local (fallback once).
        let afterDelayedTimer = decided.applying(
            .expiry,
            token: token,
            active: token,
            now: deadline.advanced(by: .seconds(2)),
            deadline: deadline
        )
        XCTAssertEqual(afterDelayedTimer, .local)
    }

    func testDelayedExpiryAfterDeadlineChoosesLocal() {
        let origin = ContinuousClock().now
        let deadline = origin.advanced(by: .seconds(3))
        let delayed = deadline.advanced(by: .milliseconds(450))
        let token = MatchToken(interview: 2, question: 1, revision: 1)

        let decided = MatchDecision.pending.applying(
            .expiry,
            token: token,
            active: token,
            now: delayed,
            deadline: deadline
        )
        XCTAssertEqual(decided, .local)
    }

    func testEarlyWakeExpiryBeforeDeadlineRemainsPendingSoValidResultCanStillWin() throws {
        let origin = ContinuousClock().now
        let deadline = origin.advanced(by: .seconds(3))
        let earlyWake = origin.advanced(by: .milliseconds(2950))
        let token = MatchToken(interview: 1, question: 5, revision: 1)
        let selection = try makeSelection()

        let afterEarlyWake = MatchDecision.pending.applying(
            .expiry,
            token: token,
            active: token,
            now: earlyWake,
            deadline: deadline
        )
        XCTAssertEqual(afterEarlyWake, .pending)
        XCTAssertFalse(afterEarlyWake.isTerminal)

        let afterValidation = afterEarlyWake.applying(
            .validated(selection),
            token: token,
            active: token,
            now: origin.advanced(by: .milliseconds(2990)),
            deadline: deadline
        )
        XCTAssertEqual(afterValidation, .agy(selection))
    }

    func testFailureImmediatelyChoosesLocalAndIgnoresSubsequentEvents() throws {
        let origin = ContinuousClock().now
        let deadline = origin.advanced(by: .seconds(3))
        let early = origin.advanced(by: .milliseconds(120))
        let token = MatchToken(interview: 1, question: 6, revision: 1)
        let selection = try makeSelection()

        let failed = MatchDecision.pending.applying(
            .failed,
            token: token,
            active: token,
            now: early,
            deadline: deadline
        )
        XCTAssertEqual(failed, .local)

        XCTAssertEqual(
            failed.applying(.validated(selection), token: token, active: token, now: early, deadline: deadline),
            .local
        )
        XCTAssertEqual(
            failed.applying(.expiry, token: token, active: token, now: deadline, deadline: deadline),
            .local
        )
        XCTAssertEqual(
            failed.applying(.invalidate, token: token, active: token, now: early, deadline: deadline),
            .local
        )
    }

    func testInvalidateDiscardsBeforeAtAndAfterDeadline() throws {
        let origin = ContinuousClock().now
        let deadline = origin.advanced(by: .seconds(3))
        let token = MatchToken(interview: 1, question: 7, revision: 1)
        let selection = try makeSelection()

        for instant in [
            origin.advanced(by: .milliseconds(500)),
            deadline,
            deadline.advanced(by: .seconds(1)),
        ] {
            let discarded = MatchDecision.pending.applying(
                .invalidate,
                token: token,
                active: token,
                now: instant,
                deadline: deadline
            )
            XCTAssertEqual(discarded, .discarded)
            XCTAssertTrue(discarded.isTerminal)

            XCTAssertEqual(
                discarded.applying(.validated(selection), token: token, active: token, now: origin, deadline: deadline),
                .discarded
            )
            XCTAssertEqual(
                discarded.applying(.failed, token: token, active: token, now: origin, deadline: deadline),
                .discarded
            )
            XCTAssertEqual(
                discarded.applying(.expiry, token: token, active: token, now: deadline, deadline: deadline),
                .discarded
            )
        }
    }

    func testStaleInterviewQuestionRevisionOrNilActiveAreRejected() throws {
        let origin = ContinuousClock().now
        let deadline = origin.advanced(by: .seconds(3))
        let now = origin.advanced(by: .seconds(1))
        let active = MatchToken(interview: 2, question: 10, revision: 4)
        let selection = try makeSelection()

        let staleTokens: [MatchToken] = [
            MatchToken(interview: 1, question: 10, revision: 4), // prior interview
            MatchToken(interview: 2, question: 9, revision: 4),  // prior question
            MatchToken(interview: 2, question: 10, revision: 3), // prior import revision (reused NoteID)
            MatchToken(interview: 3, question: 11, revision: 5), // mismatched future token
        ]

        let events: [MatchEvent] = [
            .validated(selection),
            .failed,
            .expiry,
            .invalidate,
        ]

        for stale in staleTokens {
            for event in events {
                let result = MatchDecision.pending.applying(
                    event,
                    token: stale,
                    active: active,
                    now: now,
                    deadline: deadline
                )
                XCTAssertEqual(result, .pending, "Stale token \(stale) must be ignored for \(event)")
            }
        }

        // Nil active token (e.g. stopped / cleared) ignores every event.
        for event in events {
            let result = MatchDecision.pending.applying(
                event,
                token: active,
                active: nil,
                now: deadline,
                deadline: deadline
            )
            XCTAssertEqual(result, .pending, "Nil active must ignore \(event)")
        }
    }
}
