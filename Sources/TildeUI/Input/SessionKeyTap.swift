import AppKit
import ApplicationServices
import Carbon.HIToolbox
import os
import TildeCore

/// Where the keyboard is when a key is typed during a session.
enum KeyFocus: Equatable {
    /// A window of Tilde: its own key handling takes the key.
    case tilde
    /// An element of another app that takes text: a text field or area, a search field, a
    /// combo box, editable web content, or a terminal.
    case text
    /// Anything else in another app, such as a button, a list or a page.
    case other
    /// The app did not answer in time, or could not say.
    case unknown

    /// How long the focused app may take to answer: the key waits for it.
    static let timeout: Float = 0.05

    private static let textRoles: Set<String> = [kAXTextFieldRole, kAXTextAreaRole, "AXSearchField", kAXComboBoxRole]
    /// Terminals whose text view may have no accessibility role of text.
    private static let terminals: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "net.kovidgoyal.kitty", "org.alacritty",
        "com.github.wez.wezterm", "dev.warp.Warp-Stable", "co.zeit.hyper",
    ]

    /// The apps asked to build their tree of elements.
    private static let askedForTree = OSAllocatedUnfairLock(initialState: Set<pid_t>())

    /// The system's keyboard focus now. Each call to the focused app waits at most `timeout`.
    /// Call on one thread only, the session key tap's.
    static func current() -> KeyFocus {
        let system = AXUIElementCreateSystemWide()
        var appValue: CFTypeRef?
        let appError = AXUIElementCopyAttributeValue(system, kAXFocusedApplicationAttribute as CFString, &appValue)
        if appError == .noValue {
            return .other
        }
        guard appError == .success, let appValue, CFGetTypeID(appValue) == AXUIElementGetTypeID() else {
            return .unknown
        }
        let app = appValue as! AXUIElement
        var pid: pid_t = 0
        AXUIElementGetPid(app, &pid)
        if pid == getpid() {
            return .tilde
        }
        if let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier, terminals.contains(bundle) {
            return .text
        }

        AXUIElementSetMessagingTimeout(app, timeout)
        // Chromium and Electron apps build their tree of elements only when asked.
        let processID = pid
        if askedForTree.withLock({ $0.insert(processID).inserted }) {
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
        var elementValue: CFTypeRef?
        let elementError = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &elementValue)
        if elementError == .noValue || elementError == .attributeUnsupported {
            return .other
        }
        guard elementError == .success, let elementValue, CFGetTypeID(elementValue) == AXUIElementGetTypeID() else {
            return .unknown
        }
        let element = elementValue as! AXUIElement
        AXUIElementSetMessagingTimeout(element, timeout)

        var role: CFTypeRef?
        let roleError = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
        if roleError == .cannotComplete {
            return .unknown
        }
        if let role = role as? String, textRoles.contains(role) {
            return .text
        }
        var isSettable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &isSettable) == .success, isSettable.boolValue {
            return .text
        }
        // Editable web content that is not a text field, such as a rich text editor.
        var editable: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, "AXEditableAncestor" as CFString, &editable) == .success {
            return .text
        }
        return .other
    }
}

/// While a session is on screen, the session's single keys also work after a click in another
/// app gave that app the keyboard. Every key down passes through `onKey` on the tap's own
/// thread, so typing never waits for Tilde's main thread; it is dropped when `onKey` returns
/// true. Needs Accessibility; without it, nothing is tapped.
final class SessionKeyTap: @unchecked Sendable {
    /// Immutable snapshot of session key rules read on the tap's thread without blocking main.
    struct KeySnapshot: Sendable {
        var flow = SessionFlow(mode: .idle)
        var isSessionOpen = false
        var wireframesOn = false
        var isCommentOpen = false
        var shortcuts: [ShortcutStore.Action: Shortcut] = [:]
    }

    enum MatchedKey: Sendable {
        case returnInDraw
        case session(SessionKey)
    }

    private let onKey: (CGEvent, KeySnapshot) -> Bool
    private var port: CFMachPort?
    private let typing = OSAllocatedUnfairLock(initialState: false)
    private let snapshotLock = OSAllocatedUnfairLock(initialState: KeySnapshot())

    /// A text field of Tilde's canvas has the keyboard: every key goes to it, none to `onKey`.
    var isTildeTyping: Bool {
        get { typing.withLock { $0 } }
        set { typing.withLock { $0 = newValue } }
    }

    var keySnapshot: KeySnapshot {
        get { snapshotLock.withLock { $0 } }
        set { snapshotLock.withLock { $0 = newValue } }
    }

    /// Evaluates whether a key-down CGEvent from another app matches a session shortcut.
    static func match(_ event: CGEvent, snapshot: KeySnapshot) -> (matched: MatchedKey, isRepeat: Bool)? {
        guard snapshot.isSessionOpen, snapshot.flow.session?.question == nil else {
            return nil
        }
        let flags = event.flags
        guard flags.intersection([.maskCommand, .maskControl, .maskAlternate]).isEmpty else {
            return nil
        }
        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let isShift = flags.contains(.maskShift)

        let open = snapshot.flow.session
        let isDrawing = open?.isDrawing ?? false
        let isWireframe = snapshot.flow.isWireframe
        let isPaused = open?.activity == .annotating && open?.pauses.isEmpty == false
        if Int(keyCode) == kVK_Return, !isShift, isDrawing, !isWireframe, !isPaused, !snapshot.isCommentOpen {
            return (.returnInDraw, isRepeat)
        }

        var length = 0
        var chars = [UniChar](repeating: 0, count: 4)
        event.keyboardGetUnicodeString(maxStringLength: chars.count, actualStringLength: &length, unicodeString: &chars)
        if length > 0 {
            let character = String(utf16CodeUnits: chars, count: length).lowercased()
            if let key = AnnotationController.wireframeKey(character, flow: snapshot.flow, wireframesOn: snapshot.wireframesOn) {
                return (.session(.wireframe(key)), isRepeat)
            }
        }

        let modifiers: NSEvent.ModifierFlags = isShift ? [.shift] : []
        if let action = ShortcutStore.inAppAction(in: snapshot.shortcuts, keyCode: keyCode, modifiers: modifiers, isDrawing: isDrawing) {
            return (.session(.action(action)), isRepeat)
        }
        return nil
    }
    private var loop: CFRunLoop?

    init(onKey: @escaping (CGEvent, KeySnapshot) -> Bool) {
        self.onKey = onKey
    }

    /// Call on the main thread, as `stop()`.
    func start() {
        guard port == nil else {
            return
        }
        let callback: CGEventTapCallBack = { _, type, event, info in
            let tap = Unmanaged<SessionKeyTap>.fromOpaque(info!).takeUnretainedValue()
            // macOS turns a tap off when it is slow; the next key must reach it again.
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let port = tap.port {
                    CGEvent.tapEnable(tap: port, enable: true)
                }
                return Unmanaged.passUnretained(event)
            }
            if tap.isTildeTyping {
                return Unmanaged.passUnretained(event)
            }
            return tap.onKey(event, tap.keySnapshot) ? nil : Unmanaged.passUnretained(event)
        }
        let mask = CGEventMask(1) << CGEventMask(CGEventType.keyDown.rawValue)
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            return
        }
        self.port = port
        let source = CFMachPortCreateRunLoopSource(nil, port, 0)
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in
            loop = CFRunLoopGetCurrent()
            CFRunLoopAddSource(loop, source, .commonModes)
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "tilde.session-keys"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
    }

    func stop() {
        guard let port else {
            return
        }
        CGEvent.tapEnable(tap: port, enable: false)
        CFMachPortInvalidate(port)
        if let loop {
            CFRunLoopStop(loop)
        }
        self.port = nil
        loop = nil
    }
}
