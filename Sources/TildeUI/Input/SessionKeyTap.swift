import AppKit
import ApplicationServices
import Carbon.HIToolbox
import os
import TildeCore

private let keysLog = Logger(subsystem: "dev.tilde.app", category: "keys")

/// Where the keyboard is when a key is typed during a session.
enum KeyFocus: String, Equatable, Sendable {
    /// A window of Tilde: its own key handling takes the key.
    case tilde
    /// An element of another app that takes text: a text field or area, a search field, a
    /// combo box, editable web content, or a terminal.
    case text
    /// Anything else in another app, such as a button, a list or a page; also an app that
    /// does not say what has its keyboard.
    case other

    /// What the system and the app in front said about the keyboard.
    struct Answers: Equatable, Sendable {
        /// The app with the keyboard; nil when nothing says which it is.
        var app: App?
        var element = Element.none

        struct App: Equatable, Sendable {
            var pid: pid_t
            var bundle: String?
            var isTilde = false
        }

        /// The app's element with the keyboard.
        enum Element: Equatable, Sendable {
            /// The app has none, such as with a window that holds no control.
            case none
            /// The app did not answer in time, or with an error.
            case unanswered
            case found(Found)
        }

        struct Found: Equatable, Sendable {
            var role: String?
            /// The selection of text can be set: the element has an insertion point.
            var isSelectionSettable = false
            var isValueSettable = false
            /// Inside editable web content, such as a rich text editor.
            var isInEditableContent = false
        }
    }

    /// How long the focused app may take to answer: the key waits for it.
    static let timeout: Float = 0.05
    /// For how long an app's answer stands for one that does not come.
    static let memory: TimeInterval = 5

    private static let textRoles: Set<String> = [kAXTextFieldRole, kAXTextAreaRole, "AXSearchField", kAXComboBoxRole]
    /// Controls whose value can be set and is no text.
    private static let valueRoles: Set<String> = [
        kAXCheckBoxRole, kAXRadioButtonRole, kAXSliderRole, kAXScrollBarRole, kAXPopUpButtonRole, kAXMenuButtonRole, kAXIncrementorRole,
        kAXValueIndicatorRole, kAXSplitterRole, kAXButtonRole, kAXDisclosureTriangleRole, kAXLevelIndicatorRole, kAXColorWellRole,
        kAXMenuItemRole, kAXTabGroupRole, kAXRowRole, kAXCellRole, kAXDateFieldRole, "AXSwitch", "AXToggle",
    ]
    /// Terminals whose text view may have no accessibility role of text.
    private static let terminals: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "net.kovidgoyal.kitty", "org.alacritty",
        "com.github.wez.wezterm", "dev.warp.Warp-Stable", "co.zeit.hyper",
    ]

    /// The session takes its single keys unless the answers say that text is typed: only a
    /// text input, a terminal or a window of Tilde keeps a key. `remembered`: what the same
    /// app's last answer said, when it is new enough; it stands for an answer that did not come.
    static func kind(of answers: Answers, remembered: KeyFocus? = nil) -> KeyFocus {
        guard let app = answers.app else {
            return .other
        }
        if app.isTilde {
            return .tilde
        }
        if let bundle = app.bundle, terminals.contains(bundle) {
            return .text
        }
        switch answers.element {
        case .none:
            return .other
        case .unanswered:
            return remembered == .text ? .text : .other
        case .found(let found):
            if let role = found.role, textRoles.contains(role) {
                return .text
            }
            if found.isSelectionSettable || found.isInEditableContent {
                return .text
            }
            // A text view of the app's own kind; a checkbox or a slider also has a value to set.
            if found.isValueSettable, !valueRoles.contains(found.role ?? "") {
                return .text
            }
            return .other
        }
    }

    /// What Tilde itself knows of the keyboard, for when the system does not say which app
    /// has it: after an app came forward with no click, the system gives an error.
    struct Front: Equatable, Sendable {
        /// A window of Tilde is the key window.
        var isTildeKey = false
        /// The app in front.
        var pid: pid_t?
    }

    /// The apps asked to build their tree of elements.
    private static let askedForTree = OSAllocatedUnfairLock(initialState: Set<pid_t>())
    /// Browsers made from Chromium, by the start of their bundle ID. They name no focused
    /// element in a page, also in its text fields, until they are asked for the tree of the
    /// page's elements as an assistive app asks.
    private static let chromiumBrowsers = [
        "com.google.Chrome", "org.chromium.Chromium", "com.microsoft.edgemac", "com.brave.Browser", "company.thebrowser.",
        "com.vivaldi.Vivaldi", "com.operasoftware.Opera", "ai.perplexity.comet", "com.openai.atlas",
    ]

    /// Asks an app to build its tree of elements, which Electron apps and Chromium browsers
    /// build only when asked. It takes them about a second: call when the app comes forward,
    /// before a key is typed there. An app that is still starting does not take it, and is
    /// asked again at the next call.
    static func askForTree(of pid: pid_t, bundle: String?) {
        guard pid != getpid(), !askedForTree.withLock({ $0.contains(pid) }) else {
            return
        }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeout)
        var error = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        if let bundle, chromiumBrowsers.contains(where: bundle.hasPrefix) {
            error = AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        }
        // An app of another kind has no such setting, and Chrome builds its tree but says
        // "not implemented". Any other error is of an app that is still starting.
        if error == .success || error == .attributeUnsupported || error == .notImplemented {
            askedForTree.withLock { _ = $0.insert(pid) }
        }
        if error != .attributeUnsupported {
            keysLog.notice("asked \(bundle ?? "unknown", privacy: .public) for its elements: \(error.rawValue)")
        }
    }
    /// The last answer that came, of one app.
    private static let lastAnswer = OSAllocatedUnfairLock<(pid: pid_t, kind: KeyFocus, time: TimeInterval)?>(initialState: nil)

    /// The system's keyboard focus now, logged with what gave it; never the key. Each call to
    /// the focused app waits at most `timeout`. Call on one thread only, the session key tap's.
    static func current(front: Front) -> KeyFocus {
        let start = ProcessInfo.processInfo.systemUptime
        let (answers, source) = read(front: front)
        let now = ProcessInfo.processInfo.systemUptime
        let pid = answers.app?.pid
        let last = lastAnswer.withLock { $0 }
        var remembered: KeyFocus?
        if let last, last.pid == pid, now - last.time <= memory {
            remembered = last.kind
        }
        let kind = kind(of: answers, remembered: remembered)
        if let pid, answers.element != .unanswered {
            lastAnswer.withLock { $0 = (pid, kind, now) }
        }

        var element = "none"
        switch answers.element {
        case .none: break
        case .unanswered: element = "no answer"
        case .found(let found): element = found.role ?? "no role"
        }
        let bundle = answers.app?.bundle ?? "unknown"
        keysLog.notice("key focus \(kind.rawValue, privacy: .public): app \(bundle, privacy: .public) from \(source, privacy: .public), element \(element, privacy: .public), \((now - start) * 1000, format: .fixed(precision: 1)) ms")
        return kind
    }

    /// Asks the system for the app with the keyboard, and that app for its element. `source`:
    /// what named the app.
    private static func read(front: Front) -> (answers: Answers, source: String) {
        let system = AXUIElementCreateSystemWide()
        var appValue: CFTypeRef?
        let appError = AXUIElementCopyAttributeValue(system, kAXFocusedApplicationAttribute as CFString, &appValue)
        var pid: pid_t = 0
        var source = "system"
        if appError == .success, let appValue, CFGetTypeID(appValue) == AXUIElementGetTypeID() {
            AXUIElementGetPid(appValue as! AXUIElement, &pid)
        } else if front.isTildeKey {
            pid = getpid()
            source = "key window, system error \(appError.rawValue)"
        } else if let frontPID = front.pid {
            pid = frontPID
            source = "app in front, system error \(appError.rawValue)"
        } else {
            return (Answers(), "nothing, system error \(appError.rawValue)")
        }
        var answers = Answers(app: Answers.App(pid: pid, bundle: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier, isTilde: pid == getpid()))
        if kind(of: answers) != .other {
            return (answers, source)
        }

        askForTree(of: pid, bundle: answers.app?.bundle)
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeout)
        var elementValue: CFTypeRef?
        let elementError = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &elementValue)
        if elementError == .noValue || elementError == .attributeUnsupported {
            return (answers, source)
        }
        guard elementError == .success, let elementValue, CFGetTypeID(elementValue) == AXUIElementGetTypeID() else {
            answers.element = .unanswered
            return (answers, source)
        }
        let element = elementValue as! AXUIElement
        AXUIElementSetMessagingTimeout(element, timeout)

        var found = Answers.Found()
        var role: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .cannotComplete {
            answers.element = .unanswered
            return (answers, source)
        }
        found.role = role as? String
        var isSettable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(element, kAXSelectedTextRangeAttribute as CFString, &isSettable) == .success {
            found.isSelectionSettable = isSettable.boolValue
        }
        isSettable = false
        if AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &isSettable) == .success {
            found.isValueSettable = isSettable.boolValue
        }
        var editable: CFTypeRef?
        found.isInEditableContent = AXUIElementCopyAttributeValue(element, "AXEditableAncestor" as CFString, &editable) == .success
        answers.element = .found(found)
        return (answers, source)
    }
}

/// While a session is on screen, the session's single keys also work after a click in another
/// app gave that app the keyboard. Every key down passes through `onKey` on the tap's own
/// thread, with what Tilde knows of the app in front, so typing never waits for Tilde's main
/// thread; it is dropped when `onKey` returns true. Needs Accessibility; without it, nothing is tapped.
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

    private let onKey: (CGEvent, KeySnapshot, KeyFocus.Front) -> Bool
    private var port: CFMachPort?
    private let typing = OSAllocatedUnfairLock(initialState: false)
    private let snapshotLock = OSAllocatedUnfairLock(initialState: KeySnapshot())
    private let frontLock = OSAllocatedUnfairLock(initialState: KeyFocus.Front())
    private var frontObservers: [(center: NotificationCenter, token: NSObjectProtocol)] = []

    /// The app in front and whether Tilde has the key window, kept on the main thread for the
    /// tap's thread.
    var front: KeyFocus.Front {
        frontLock.withLock { $0 }
    }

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

    init(onKey: @escaping (CGEvent, KeySnapshot, KeyFocus.Front) -> Bool) {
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
            return tap.onKey(event, tap.keySnapshot, tap.front) ? nil : Unmanaged.passUnretained(event)
        }
        let mask = CGEventMask(1) << CGEventMask(CGEventType.keyDown.rawValue)
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            return
        }
        self.port = port
        watchFront()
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

    private func watchFront() {
        let read: @Sendable (Notification) -> Void = { [weak self] _ in
            // A window that resigns is still the key window while its notification is sent.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let app = NSWorkspace.shared.frontmostApplication
                    let front = KeyFocus.Front(isTildeKey: NSApp.keyWindow != nil, pid: app?.processIdentifier)
                    self?.frontLock.withLock { $0 = front }
                    if let app {
                        let pid = app.processIdentifier
                        let bundle = app.bundleIdentifier
                        // Not on the main thread: the app may take the whole time to answer.
                        // Again later, for an app that came forward as it started.
                        for delay in [0, 1, 3] {
                            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .seconds(delay)) {
                                KeyFocus.askForTree(of: pid, bundle: bundle)
                            }
                        }
                    }
                }
            }
        }
        let watched: [(NotificationCenter, Notification.Name)] = [
            (NSWorkspace.shared.notificationCenter, NSWorkspace.didActivateApplicationNotification),
            (.default, NSWindow.didBecomeKeyNotification),
            (.default, NSWindow.didResignKeyNotification),
        ]
        for (center, name) in watched {
            frontObservers.append((center, center.addObserver(forName: name, object: nil, queue: .main, using: read)))
        }
        read(Notification(name: NSWindow.didBecomeKeyNotification))
    }

    func stop() {
        guard let port else {
            return
        }
        for (center, token) in frontObservers {
            center.removeObserver(token)
        }
        frontObservers = []
        CGEvent.tapEnable(tap: port, enable: false)
        CFMachPortInvalidate(port)
        if let loop {
            CFRunLoopStop(loop)
        }
        self.port = nil
        loop = nil
    }
}
