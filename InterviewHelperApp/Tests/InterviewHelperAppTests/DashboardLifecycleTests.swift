import AppKit
import XCTest
@testable import InterviewHelperApp

final class DashboardLifecycleTests: XCTestCase {
    @MainActor
    func testClosingLastWindowKeepsAppRunning() {
        let delegate = AppDelegate()

        XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(.shared))
    }
}
