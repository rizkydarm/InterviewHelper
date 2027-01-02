import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let coordinator: OverlayCoordinator
    let matchCoordinator: MatchCoordinator

    weak var dashboardWindow: NSWindow?
    var openDashboardWindow: (() -> Void)?

    private var isTerminating = false
    private var hasCompletedShutdown = false

    override init() {
        let overlayCoordinator = OverlayCoordinator()
        let model = TinyASRModelProvisioning.bundled()
        let locator: any TinyASRAssetLocator
        if let model {
            locator = model
        } else {
            locator = FileSystemTinyASRAssetLocator(missingReason: TinyASRModelProvisioning.unavailableMessage)
        }
        let tinyASR = TinyASRSTTProvider(assetLocator: locator)
        self.coordinator = overlayCoordinator
        self.matchCoordinator = MatchCoordinator(
            transport: ACPClient(),
            audio: SystemAudioService(
                experimentalProvider: tinyASR,
                requestCompatibilityConsent: { await OverlayCoordinator.confirmScreenCaptureCompatibility() }
            ),
            store: SQLiteNoteStore(),
            settings: DefaultsSettingsStore(),
            picker: AppImportPicker(),
            surface: overlayCoordinator,
            clock: SystemMatchClock(),
            tinyASRModel: model
        )
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        matchCoordinator.launch()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        showDashboard()
        return false
    }

    func showDashboard(openWindow: (() -> Void)? = nil) {
        NSApp.activate()
        if let dashboardWindow, dashboardWindow.isVisible || dashboardWindow.isMiniaturized {
            dashboardWindow.deminiaturize(nil)
            dashboardWindow.makeKeyAndOrderFront(nil)
        } else {
            (openWindow ?? openDashboardWindow)?()
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if hasCompletedShutdown {
            return .terminateNow
        }
        guard !isTerminating else {
            return .terminateLater
        }
        isTerminating = true

        Task { @MainActor [weak self] in
            guard let self else {
                NSApplication.shared.reply(toApplicationShouldTerminate: true)
                return
            }
            await self.matchCoordinator.shutdown()
            self.hasCompletedShutdown = true
            NSApplication.shared.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
