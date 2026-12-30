import AppKit
import SwiftUI

@MainActor
final class OverlayPanelController {
    private var panel: OverlayPanel?
    private var hostingView: NSHostingView<OverlayView>?
    private var hasInitialPlacement = false

    var isVisible: Bool {
        panel?.isVisible ?? false
    }

    func show(display: DisplayB, textSize: OverlayTextSize) {
        let panel = ensurePanel(display: display, textSize: textSize)
        updateContent(
            display: display,
            textSize: textSize,
            preserveTopLeft: hasInitialPlacement
        )

        if !hasInitialPlacement {
            positionInitially(panel)
            hasInitialPlacement = true
        }

        panel.orderFrontRegardless()
    }

    func hide() {
        panel?.orderOut(nil)
    }

    func update(display: DisplayB, textSize: OverlayTextSize) {
        guard panel != nil else {
            return
        }
        updateContent(
            display: display,
            textSize: textSize,
            preserveTopLeft: hasInitialPlacement
        )
    }

    private func ensurePanel(display: DisplayB, textSize: OverlayTextSize) -> OverlayPanel {
        if let panel {
            return panel
        }

        let initialRect = NSRect(x: 0, y: 0, width: textSize.panelWidth, height: 180)
        let panel = OverlayPanel(contentRect: initialRect)
        let hostingView = NSHostingView(
            rootView: OverlayView(display: display, textSize: textSize)
        )
        panel.contentView = hostingView

        self.panel = panel
        self.hostingView = hostingView
        return panel
    }

    private func updateContent(
        display: DisplayB,
        textSize: OverlayTextSize,
        preserveTopLeft: Bool
    ) {
        guard let panel, let hostingView else {
            return
        }

        hostingView.rootView = OverlayView(display: display, textSize: textSize)
        hostingView.layoutSubtreeIfNeeded()

        let fittingSize = hostingView.fittingSize
        let targetWidth = max(textSize.panelWidth, fittingSize.width)
        let targetHeight = min(max(fittingSize.height, 72), 520)
        let targetSize = NSSize(width: targetWidth.rounded(), height: targetHeight.rounded())

        if preserveTopLeft {
            let currentFrame = panel.frame
            let updatedFrame = NSRect(
                x: currentFrame.origin.x,
                y: currentFrame.maxY - targetSize.height,
                width: targetSize.width,
                height: targetSize.height
            )
            panel.setFrame(updatedFrame, display: true)
        } else {
            panel.setContentSize(targetSize)
        }
    }

    private func positionInitially(_ panel: OverlayPanel) {
        let size = panel.frame.size
        if let visibleFrame = NSScreen.main?.visibleFrame {
            let originX = visibleFrame.midX - (size.width / 2)
            let originY = visibleFrame.maxY - size.height - 24
            panel.setFrameOrigin(NSPoint(x: originX.rounded(), y: originY.rounded()))
        } else {
            panel.setFrameOrigin(NSPoint(x: 200, y: 600))
        }
    }
}
