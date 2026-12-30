import AppKit

@MainActor
final class OverlayPanel: NSPanel {
    var onVisibilityChange: ((Bool) -> Void)?

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        // .statusBar sits above normal windows and Zoom's own .floating
        // controls/thumbnails in both windowed and native full-screen Spaces,
        // while staying below .popUpMenu (so MenuBarExtra/system menus appear
        // above the overlay) and below .screenSaver.
        level = .statusBar
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isMovable = true
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    }

    override var canBecomeKey: Bool {
        false
    }

    override var canBecomeMain: Bool {
        false
    }

    override func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
        super.order(place, relativeTo: otherWin)
        onVisibilityChange?(isVisible)
    }

    override func orderFront(_ sender: Any?) {
        super.orderFront(sender)
        onVisibilityChange?(isVisible)
    }

    override func orderFrontRegardless() {
        super.orderFrontRegardless()
        onVisibilityChange?(isVisible)
    }

    override func orderOut(_ sender: Any?) {
        super.orderOut(sender)
        onVisibilityChange?(isVisible)
    }

    override func close() {
        super.close()
        onVisibilityChange?(isVisible)
    }
}
