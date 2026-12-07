import AppKit
import os

private let hudLog = Logger(subsystem: "dev.tilde.app", category: "keys")

/// Where the session's HUD is: in its floating panel over the screen, or in the toolbar of
/// Tilde's browser while the session is limited to the browser.
@MainActor
final class HUDPlacement: ObservableObject {
    /// Whether the HUD pill is open. HUDPanel animates it, so the pill grows out of its centre
    /// when it appears and collapses into it before the panel hides.
    @Published var isShown = false
    /// The HUD is in the toolbar of Tilde's browser, and the floating HUD is hidden. It stays
    /// there through the Sent confirmation.
    @Published private(set) var isInBrowser = false
    /// The display the floating HUD is on, which its panel keeps up to date as it is placed
    /// and dragged.
    @Published var display: CGDirectDisplayID?
    /// The list of notes shows under the floating HUD.
    @Published var showsList = false
    /// A window of Tilde has the keyboard, so the HUD's keys work; the HUD dims while it has not.
    @Published var hasKeyboard = true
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
        if isInBrowser {
            shown = browser.window?.screen
        } else if isShown, let display {
            shown = NSScreen.screens.first { $0.displayID == display }
        }
        let pointer = NSEvent.mouseLocation
        return shown ?? NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main
    }

    private var keyObservers: [NSObjectProtocol] = []

    init(browser: BrowserController, makePanel: @escaping () -> HUDPanel) {
        self.browser = browser
        self.makePanel = makePanel
        let names: [Notification.Name] = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification, NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification]
        for name in names {
            keyObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                // A window that resigns is still the key window while its notification is sent.
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.readKeyboard()
                    }
                }
            })
        }
    }

    /// Until then a reading that disagrees with `expectKeyboard` waits.
    private var keyboardSettles = Date.distantPast

    /// The session gives the keyboard away or takes it: the HUD shows that at once, before
    /// macOS has changed the app in front, and a reading after that corrects it.
    func expectKeyboard(_ has: Bool) {
        hasKeyboard = has
        keyboardSettles = Date() + 0.5
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.readKeyboard()
        }
    }

    /// Reads whether a window of Tilde has the keyboard. Also after Tilde takes it: a panel
    /// that kept its key status while Tilde was not active sends no notice when it is again.
    func readKeyboard() {
        let key = NSApp.keyWindow
        let has = key != nil
        // The key window changes more than once while the keyboard changes hands.
        if has != hasKeyboard, Date() < keyboardSettles {
            return
        }
        if has != hasKeyboard {
            hudLog.notice("HUD keyboard \(has ? "on" : "off", privacy: .public): key window \(key.map { String(describing: type(of: $0)) } ?? "none", privacy: .public), active \(NSApp.isActive)")
            hasKeyboard = has
        }
    }

    /// Puts the HUD where the session is. `inBrowser`: the session is limited to Tilde's
    /// browser, where the HUD stays in the toolbar and the floating panel shows only the
    /// source picker, under the toolbar, while choosing.
    func place(inBrowser: Bool, isPicking: Bool) {
        isInBrowser = inBrowser
        if inBrowser, isPicking, let frame = browser.window?.frame {
            panel.show(top: NSPoint(x: frame.midX, y: frame.maxY - BrowserMetrics.toolbarHeight + 10))
        } else if inBrowser {
            panel.hide()
        } else if !isShown {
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
        } else {
            panel.show()
        }
    }

    /// Shows the floating panel, also while the pill is in the browser's toolbar: for what
    /// shows under the pill, such as the drawing tools.
    func showPanel() {
        panel.show()
    }

    func hidePanel() {
        panel.hide()
    }

    /// Tilde's browser closes: the HUD floats again. `showing`: it has something to say now,
    /// such as the confirmation after Send.
    func leaveBrowser(showing: Bool) {
        guard isInBrowser else {
            return
        }
        isInBrowser = false
        if showing {
            panel.show()
        }
    }

    func hide() {
        isInBrowser = false
        panel.hide()
    }

    /// Forgets the dragged positions and moves the floating HUD back to the top centre.
    func resetPosition() {
        panel.resetPosition()
    }

    /// Whether an AppKit screen point is over the visible content of the floating HUD.
    func contains(_ point: NSPoint) -> Bool {
        panel.contains(point)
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
