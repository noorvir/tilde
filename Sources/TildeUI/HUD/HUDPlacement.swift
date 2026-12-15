import AppKit
import os

private let hudLog = Logger(subsystem: "dev.tilde.app", category: "keys")

/// The session's HUD: its floating panel over the screen, also while the session is limited
/// to Tilde's browser.
@MainActor
final class HUDPlacement: ObservableObject {
    /// Whether the HUD pill is open. HUDPanel animates it, so the pill grows out of its centre
    /// when it appears and collapses into it before the panel hides.
    @Published var isShown = false
    /// The session is limited to Tilde's browser.
    @Published private(set) var isInBrowser = false
    /// The display the floating HUD is on, which its panel keeps up to date as it is placed
    /// and dragged.
    @Published var display: CGDirectDisplayID?
    /// The list of notes shows under the floating HUD.
    @Published var showsList = false
    /// The list and its button, in the panel's SwiftUI space; the list's is zero while it does
    /// not show. A press outside both closes the list.
    var listFrame: CGRect = .zero
    var listButtonFrame: CGRect = .zero

    private let browser: BrowserController
    private let makePanel: () -> HUDPanel
    private lazy var panel = makePanel()

    /// Where the camera bubble and the preview open: the screen that shows the HUD, else the one
    /// with the pointer.
    var screen: NSScreen? {
        var shown: NSScreen?
        if isShown, let display {
            shown = NSScreen.screens.first { $0.displayID == display }
        }
        let pointer = NSEvent.mouseLocation
        return shown ?? NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main
    }

    /// Visible HUD chrome (pill and accessory bar) in AppKit screen coordinates, when shown.
    var visibleChromeRect: NSRect? {
        isShown ? panel.visibleChromeRect : nil
    }

    init(browser: BrowserController, makePanel: @escaping () -> HUDPanel) {
        self.browser = browser
        self.makePanel = makePanel
    }

    /// Shows the HUD. `inBrowser`: the session is limited to Tilde's browser.
    func place(inBrowser: Bool, isPicking: Bool) {
        isInBrowser = inBrowser
        if !isShown {
            panel.show()
        }
        if isPicking {
            panel.fitPicker()
        } else {
            panel.endPicking()
        }
    }

    /// Brings the HUD forward where it is.
    func show() {
        if isInBrowser {
            browser.show()
        }
        panel.show()
    }

    /// Shows the floating panel alone, without the browser.
    func showPanel() {
        panel.show()
    }

    /// Tilde's browser closes.
    func leaveBrowser() {
        isInBrowser = false
    }

    func hide() {
        isInBrowser = false
        panel.hide()
    }

    /// Forgets the dragged positions and moves the floating HUD back to the top centre.
    func resetPosition() {
        panel.resetPosition()
    }
}

#if DEBUG
extension HUDPlacement {
    /// Sets where the HUD is without showing its panel.
    func setStateForTesting(isInBrowser: Bool) {
        self.isInBrowser = isInBrowser
        isShown = true
    }
}
#endif
