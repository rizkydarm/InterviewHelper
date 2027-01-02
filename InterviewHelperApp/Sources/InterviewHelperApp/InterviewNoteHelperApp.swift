import AppKit
import SwiftUI

@main
struct InterviewNoteHelperApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    static let dashboardID = "dashboard"

    private func recheckAgy() {
        appDelegate.agyConnection.check(cliPath: appDelegate.matchCoordinator.historyCLIPath)
    }

    var body: some Scene {
        WindowGroup("InterviewNoteHelper", id: Self.dashboardID) {
            TabView {
                DashboardView(
                    coordinator: appDelegate.coordinator,
                    history: appDelegate.history,
                    agyConnection: appDelegate.agyConnection,
                    recheckAgy: recheckAgy
                )
                    .tabItem { Label("Dashboard", systemImage: "rectangle.grid.2x2") }
                HistoryView(history: appDelegate.history) {
                    appDelegate.matchCoordinator.historyCLIPath
                }
                .tabItem { Label("History", systemImage: "clock") }
            }
                .background(DashboardWindowReference(appDelegate: appDelegate))
        }
        .defaultSize(width: 560, height: 660)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }

        MenuBarExtra("InterviewNoteHelper", systemImage: "text.quote") {
            OverlayMenuContent(
                coordinator: appDelegate.coordinator,
                agyConnection: appDelegate.agyConnection,
                recheckAgy: recheckAgy
            ) { openWindow in
                appDelegate.showDashboard {
                    openWindow(id: Self.dashboardID)
                }
            }
        }
        .menuBarExtraStyle(.menu)
    }
}

private struct DashboardWindowReference: NSViewRepresentable {
    let appDelegate: AppDelegate

    func makeNSView(context: Context) -> WindowReferenceView {
        let openWindow = context.environment.openWindow
        appDelegate.openDashboardWindow = {
            openWindow(id: InterviewNoteHelperApp.dashboardID)
        }
        let view = WindowReferenceView()
        view.appDelegate = appDelegate
        return view
    }

    func updateNSView(_ nsView: WindowReferenceView, context: Context) {}

    final class WindowReferenceView: NSView {
        weak var appDelegate: AppDelegate?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                appDelegate?.dashboardWindow = window
            }
        }
    }
}
