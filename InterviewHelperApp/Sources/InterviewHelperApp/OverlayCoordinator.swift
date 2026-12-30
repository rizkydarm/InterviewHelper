import Foundation
import Observation

@Observable
@MainActor
final class OverlayCoordinator {
    private(set) var isPanelVisible: Bool = false

    var isTranscriptVisible: Bool = true {
        didSet {
            refreshPanel()
        }
    }

    var textSize: OverlayTextSize = .small {
        didSet {
            refreshPanel()
        }
    }

    @ObservationIgnored
    private let panelController: OverlayPanelController

    convenience init() {
        self.init(panelController: OverlayPanelController())
    }

    init(panelController: OverlayPanelController) {
        self.panelController = panelController
    }

    var display: DisplayB {
        OverlayFixture.sample(includeTranscript: isTranscriptVisible)
    }

    func toggleOverlay() {
        if isPanelVisible {
            hideOverlay()
        } else {
            showOverlay()
        }
    }

    func showOverlay() {
        panelController.show(display: display, textSize: textSize)
        isPanelVisible = true
    }

    func hideOverlay() {
        panelController.hide()
        isPanelVisible = false
    }

    func toggleTranscriptVisibility() {
        isTranscriptVisible.toggle()
    }

    func increaseTextSize() {
        guard let nextSize = textSize.larger else {
            return
        }
        textSize = nextSize
    }

    func decreaseTextSize() {
        guard let previousSize = textSize.smaller else {
            return
        }
        textSize = previousSize
    }

    func resetTextSize() {
        textSize = .small
    }

    private func refreshPanel() {
        panelController.update(display: display, textSize: textSize)
    }
}
