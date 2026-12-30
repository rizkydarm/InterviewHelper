import AppKit
import SwiftUI

@MainActor
final class OverlayPanelController: NSObject, NSWindowDelegate {
    private var panel: OverlayPanel?
    private var hostingView: OverlayHostingView?
    private var hasInitialPlacement = false
    private var lastReportedVisibility = false

    var onVisibilityChange: ((Bool) -> Void)?
    var onAction: ((OverlayAction) -> Void)?

    override init() {
        super.init()
        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(handleScreenParametersChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handleApplicationVisibilityChanged(_:)),
            name: NSApplication.didHideNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handleApplicationVisibilityChanged(_:)),
            name: NSApplication.didUnhideNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    var isVisible: Bool {
        panel?.isVisible ?? false
    }

    var panelFrame: NSRect? {
        panel?.frame
    }

    func show(display: DisplayB, textSize: OverlayTextSize) {
        show(
            content: .selected(display, fullAnswer: nil, expanded: false),
            textSize: textSize
        )
    }

    func show(
        content: OverlayContent,
        textSize: OverlayTextSize,
        isRunning: Bool = false,
        audioStatus: String? = nil,
        acpStatus: String? = nil,
        importMessages: [String] = []
    ) {
        let panel = ensurePanel(
            content: content,
            textSize: textSize,
            isRunning: isRunning,
            audioStatus: audioStatus,
            acpStatus: acpStatus,
            importMessages: importMessages
        )
        updateContent(
            content: content,
            textSize: textSize,
            isRunning: isRunning,
            audioStatus: audioStatus,
            acpStatus: acpStatus,
            importMessages: importMessages,
            preserveTopLeft: hasInitialPlacement
        )

        if !hasInitialPlacement {
            positionInitially(panel)
            hasInitialPlacement = true
        }

        panel.orderFrontRegardless()
        syncVisibility()
    }

    func hide() {
        panel?.orderOut(nil)
        syncVisibility()
    }

    func update(display: DisplayB, textSize: OverlayTextSize) {
        update(
            content: .selected(display, fullAnswer: nil, expanded: false),
            textSize: textSize
        )
    }

    func update(
        content: OverlayContent,
        textSize: OverlayTextSize,
        isRunning: Bool = false,
        audioStatus: String? = nil,
        acpStatus: String? = nil,
        importMessages: [String] = []
    ) {
        guard panel != nil else {
            return
        }
        updateContent(
            content: content,
            textSize: textSize,
            isRunning: isRunning,
            audioStatus: audioStatus,
            acpStatus: acpStatus,
            importMessages: importMessages,
            preserveTopLeft: hasInitialPlacement
        )
    }

    func windowWillClose(_ notification: Notification) {
        reportVisibility(false)
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        syncVisibility()
    }

    private func ensurePanel(
        content: OverlayContent,
        textSize: OverlayTextSize,
        isRunning: Bool,
        audioStatus: String?,
        acpStatus: String?,
        importMessages: [String]
    ) -> OverlayPanel {
        if let panel {
            return panel
        }

        let initialRect = NSRect(x: 0, y: 0, width: textSize.panelWidth, height: 180)
        let panel = OverlayPanel(contentRect: initialRect)
        // Restrict dragging to the explicit non-interactive WindowDragGesture
        // region in OverlayView so candidate and search buttons receive clicks (issue #24).
        panel.isMovableByWindowBackground = false

        let hostingView = OverlayHostingView(
            rootView: makeRootView(
                content: content,
                textSize: textSize,
                isRunning: isRunning,
                audioStatus: audioStatus,
                acpStatus: acpStatus,
                importMessages: importMessages
            )
        )
        panel.contentView = hostingView
        panel.delegate = self
        panel.onVisibilityChange = { [weak self] isVisible in
            self?.reportVisibility(isVisible)
        }

        self.panel = panel
        self.hostingView = hostingView
        return panel
    }

    private func makeRootView(
        content: OverlayContent,
        textSize: OverlayTextSize,
        isRunning: Bool,
        audioStatus: String?,
        acpStatus: String?,
        importMessages: [String]
    ) -> OverlayView {
        OverlayView(
            content: content,
            textSize: textSize,
            isRunning: isRunning,
            audioStatus: audioStatus,
            acpStatus: acpStatus,
            importMessages: importMessages,
            onAction: { [weak self] action in
                self?.onAction?(action)
            }
        )
    }

    private func updateContent(
        content: OverlayContent,
        textSize: OverlayTextSize,
        isRunning: Bool,
        audioStatus: String?,
        acpStatus: String?,
        importMessages: [String],
        preserveTopLeft: Bool
    ) {
        guard let panel, let hostingView else {
            return
        }

        hostingView.rootView = makeRootView(
            content: content,
            textSize: textSize,
            isRunning: isRunning,
            audioStatus: audioStatus,
            acpStatus: acpStatus,
            importMessages: importMessages
        )
        hostingView.layoutSubtreeIfNeeded()

        let fittingSize = hostingView.fittingSize
        let targetWidth = max(textSize.panelWidth, fittingSize.width)
        let targetHeight = min(max(fittingSize.height, 84), 560)
        let targetSize = NSSize(width: targetWidth.rounded(), height: targetHeight.rounded())

        if preserveTopLeft {
            let currentFrame = panel.frame
            let updatedFrame = NSRect(
                x: currentFrame.origin.x,
                y: currentFrame.maxY - targetSize.height,
                width: targetSize.width,
                height: targetSize.height
            )
            let clamped = clampedFrame(for: updatedFrame, preferredScreen: panel.screen)
            panel.setFrame(clamped, display: panel.isVisible)
        } else {
            panel.setContentSize(targetSize)
        }
    }

    private func positionInitially(_ panel: OverlayPanel) {
        let size = panel.frame.size
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let visibleFrame = screen.visibleFrame
            let proposedFrame = NSRect(
                x: (visibleFrame.midX - (size.width / 2)).rounded(),
                y: (visibleFrame.maxY - size.height - 24).rounded(),
                width: size.width,
                height: size.height
            )
            let clamped = clampedFrame(for: proposedFrame, within: visibleFrame)
            panel.setFrameOrigin(clamped.origin)
        } else {
            panel.setFrameOrigin(NSPoint(x: 200, y: 600))
        }
    }

    @objc private func handleScreenParametersChanged(_ notification: Notification) {
        guard let panel, hasInitialPlacement else {
            return
        }
        let clamped = clampedFrame(for: panel.frame, preferredScreen: panel.screen)
        if clamped != panel.frame {
            panel.setFrame(clamped, display: panel.isVisible)
        }
    }

    @objc private func handleApplicationVisibilityChanged(_ notification: Notification) {
        syncVisibility()
    }

    @discardableResult
    func syncVisibility() -> Bool {
        let actualVisibility = isVisible
        reportVisibility(actualVisibility)
        return actualVisibility
    }

    private func reportVisibility(_ isVisible: Bool) {
        guard lastReportedVisibility != isVisible else {
            return
        }
        lastReportedVisibility = isVisible
        onVisibilityChange?(isVisible)
    }

    private func clampedFrame(for frame: NSRect, preferredScreen: NSScreen?) -> NSRect {
        guard let screen = targetScreen(for: frame, preferredScreen: preferredScreen) else {
            return frame
        }
        return clampedFrame(for: frame, within: screen.visibleFrame)
    }

    private func targetScreen(for frame: NSRect, preferredScreen: NSScreen?) -> NSScreen? {
        let screens = NSScreen.screens
        guard !screens.isEmpty else {
            return preferredScreen ?? NSScreen.main
        }

        var bestScreen: NSScreen?
        var bestIntersectionArea: CGFloat = 0

        for screen in screens {
            let intersection = frame.intersection(screen.visibleFrame)
            if !intersection.isNull {
                let area = intersection.width * intersection.height
                if area > bestIntersectionArea {
                    bestIntersectionArea = area
                    bestScreen = screen
                }
            }
        }

        if let bestScreen {
            return bestScreen
        }

        if let preferredScreen, screens.contains(preferredScreen) {
            return preferredScreen
        }

        return NSScreen.main ?? screens.first
    }

    private func clampedFrame(for frame: NSRect, within visibleFrame: NSRect) -> NSRect {
        let minX = visibleFrame.minX
        let maxX = max(minX, visibleFrame.maxX - frame.width)
        let clampedX = min(max(frame.origin.x, minX), maxX)

        let clampedY: CGFloat
        if frame.height > visibleFrame.height {
            // Pin the top edge below the menu bar so the title and transcript
            // are never clipped above the visible frame.
            clampedY = visibleFrame.maxY - frame.height
        } else {
            let minY = visibleFrame.minY
            let maxY = visibleFrame.maxY - frame.height
            clampedY = min(max(frame.origin.y, minY), maxY)
        }

        return NSRect(
            x: clampedX.rounded(),
            y: clampedY.rounded(),
            width: frame.width,
            height: frame.height
        )
    }
}
