import SwiftUI

@main
struct InterviewNoteHelperApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra("InterviewNoteHelper", systemImage: "text.quote") {
            OverlayMenuContent(coordinator: appDelegate.coordinator)
        }
        .menuBarExtraStyle(.menu)
    }
}
