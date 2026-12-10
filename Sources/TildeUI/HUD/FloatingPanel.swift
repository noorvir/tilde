import AppKit
import Carbon.HIToolbox

/// A window that annotates the screen: the overlay or the drawing canvas. A press there that
/// only closes the notes list starts no note or drawing.
protocol AnnotationSurface: NSWindow {}

/// Borderless panel that can take keyboard focus without activating other windows.
///
/// While one of its text views has the keyboard, Tilde is the app in front, as with any text
/// field on the Mac: dictation and paste tools look for the focused element in the app in
/// front. The app that was in front before gets it back when the text view lets go.
///
/// It is the end of its keys' way. A key that nothing in it used, such as Return on the
/// overlay or on the canvas's page, comes here as the key, and from a text field or a web view
/// also as the key's command, such as `insertNewline:`. Neither does anything here, and neither
/// plays the alert sound that a window plays for them.
class FloatingPanel: NSPanel {
    private var returnApp: NSRunningApplication?
    /// A panel gives the front place back to the user's app and takes the keyboard again:
    /// until that ends, a moment with no key window does not mean that the keyboard left.
    private static var handBacks = 0
    static var isHandingBack: Bool { handBacks > 0 }
    /// Called when a hand-back ends, to read then whether Tilde has the keyboard.
    static var onHandBackEnd: (() -> Void)?

    /// False while the session is inactive: the user's app has the screen and the keyboard.
    /// Each panel obeys this itself, so that nothing of the session, also nothing added
    /// later, can show, take the keyboard or take the mouse then. Only the HUD, which is no
    /// `FloatingPanel`, stays in use, to make the session active again.
    static var isSessionActive = true {
        didSet {
            guard isSessionActive != oldValue else {
                return
            }
            for case let panel as FloatingPanel in NSApp.windows {
                panel.sessionActiveChanged()
            }
        }
    }

    /// Whether the panel stays on screen while the session is inactive, with no keyboard and
    /// no mouse: the overlay, for the markers of the saved notes.
    var staysWhileInactive: Bool { false }
    /// On screen when the session is active again.
    private var isShownWhenActive = false
    private var ignoresMouseWhenActive = false

    override var canBecomeKey: Bool { Self.isSessionActive }

    override var ignoresMouseEvents: Bool {
        get { super.ignoresMouseEvents }
        set {
            ignoresMouseWhenActive = newValue
            super.ignoresMouseEvents = newValue || !Self.isSessionActive
        }
    }

    private func sessionActiveChanged() {
        super.ignoresMouseEvents = ignoresMouseWhenActive || !Self.isSessionActive
        contentView?.needsDisplay = true
        if Self.isSessionActive {
            if isShownWhenActive {
                isShownWhenActive = false
                super.orderFrontRegardless()
            }
        } else if isVisible, !staysWhileInactive {
            isShownWhenActive = true
            super.orderOut(nil)
            updateActivation()
        }
    }

    /// Whether the panel can go on screen now; if not, notes that it does when the session
    /// is active.
    private func showsNowOrWaits() -> Bool {
        if Self.isSessionActive || staysWhileInactive {
            return true
        }
        isShownWhenActive = true
        return false
    }

    override func orderFront(_ sender: Any?) {
        if showsNowOrWaits() {
            super.orderFront(sender)
        }
    }

    override func orderFrontRegardless() {
        if showsNowOrWaits() {
            super.orderFrontRegardless()
        }
    }

    override func makeKeyAndOrderFront(_ sender: Any?) {
        if showsNowOrWaits() {
            super.makeKeyAndOrderFront(sender)
        }
    }

    override func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
        if place == .out || showsNowOrWaits() {
            super.order(place, relativeTo: otherWin)
        }
    }

    override func makeKey() {
        if Self.isSessionActive {
            super.makeKey()
        }
    }

    override func keyDown(with event: NSEvent) {}

    override func doCommand(by selector: Selector) {
        _ = tryToPerform(selector, with: nil)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, insertNewlineOnShiftReturn(event, in: self) {
            return
        }
        super.sendEvent(event)
    }

    @discardableResult
    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        let made = super.makeFirstResponder(responder)
        updateActivation()
        return made
    }

    override func becomeKey() {
        super.becomeKey()
        updateActivation()
    }

    override func orderOut(_ sender: Any?) {
        isShownWhenActive = false
        super.orderOut(sender)
        updateActivation()
    }

    /// `NSApp.isActive` is already true while a non-activating panel has the keyboard, so the
    /// app in front is what tells whether Tilde is in front.
    private func updateActivation() {
        let isEditing = isVisible && firstResponder is NSTextView
        let own = NSRunningApplication.current.processIdentifier
        if isEditing {
            guard isKeyWindow, let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != own else {
                return
            }
            returnApp = front
            traceFront("panel editing activate")
            NSApp.activate()
            return
        }

        guard let returnApp else {
            return
        }
        self.returnApp = nil
        // As before the text view had it, a panel of Tilde keeps the keyboard while that app is
        // in front: the one the caller makes key in this turn, such as the overlay after the
        // comment box. The app's activation takes the keyboard when it lands, a moment later, so
        // that panel takes it back then.
        Task { @MainActor in
            // The user or Tilde went to another app meanwhile: that app keeps the keyboard.
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == own else {
                return
            }
            // A window of Tilde that is not the session's took the keyboard meanwhile, such as
            // Tilde's browser, which opened in this turn: Tilde stays in front with it.
            if let key = NSApp.keyWindow, !(key is FloatingPanel) {
                return
            }
            // No window of Tilde is key for a moment here, and the keyboard has not left.
            Self.handBacks += 1
            defer {
                Self.handBacks -= 1
                Self.onHandBackEnd?()
            }
            traceFront("panel hand-back")
            let keyWindow = NSApp.keyWindow
            NSApp.yieldActivation(to: returnApp)
            returnApp.activate()
            // The other app comes forward a moment later. A window of Tilde that is not the
            // session's can open before that, such as Tilde's browser from the HUD's offer:
            // Tilde then comes forward again with it, as that window is what the user asked for.
            var opened: NSWindow?
            for _ in 0..<40 {
                if let key = NSApp.keyWindow, !(key is FloatingPanel) {
                    opened = key
                }
                let isOtherAppInFront = NSWorkspace.shared.frontmostApplication?.processIdentifier != own
                if opened == nil ? keyWindow?.isKeyWindow != true : isOtherAppInFront {
                    break
                }
                try? await Task.sleep(for: .milliseconds(25))
            }
            if let opened {
                if opened.isVisible {
                    NSApp.activate(ignoringOtherApps: true)
                    opened.makeKeyAndOrderFront(nil)
                }
                return
            }
            if let keyWindow, !keyWindow.isKeyWindow, keyWindow.isVisible {
                keyWindow.makeKey()
            }
        }
    }
}

/// Shift-Return and Option-Return add a line in a text field of a panel, as in chat apps; a
/// SwiftUI field would take Shift-Return as Return and submit. Returns whether it did.
func insertNewlineOnShiftReturn(_ event: NSEvent, in window: NSWindow) -> Bool {
    let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
    guard [kVK_Return, kVK_ANSI_KeypadEnter].contains(Int(event.keyCode)), modifiers == .shift || modifiers == .option, let editor = window.firstResponder as? NSTextView else {
        return false
    }
    editor.insertNewlineIgnoringFieldEditor(nil)
    return true
}
