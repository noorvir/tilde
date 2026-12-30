import AppKit
import os

/// Single shared rule deciding whether Tilde takes a right-click at a Quartz point.
/// Tilde takes a right-click only when the pointer is over a Tilde-owned element; everywhere else,
/// right-clicks pass through to the app, menu bar, or system window beneath.
struct RightClickHit: Equatable {
    var isOverTildeChrome = false
    var isOverTildeWindow = false
    var isOverNoteMarker = false
    var isOverNoteCard = false
    var isOverCanvasItem = false

    var takesRightClick: Bool {
        isOverTildeChrome || isOverTildeWindow || isOverNoteMarker || isOverNoteCard || isOverCanvasItem
    }
}

/// Concise `os.Logger` diagnostics for discrete clicks taken by Tilde overlay/canvas windows.
/// Never called on mouse-move.
enum InputLog {
    static let log = Logger(subsystem: "dev.tilde.app", category: "input")

    static func clickTaken(window: String, event: NSEvent, mode: String) {
        let button = buttonName(for: event)
        log.notice("click taken window=\(window, privacy: .public) button=\(button, privacy: .public) mode=\(mode, privacy: .public)")
    }

    static func buttonName(for event: NSEvent) -> String {
        switch event.type {
        case .leftMouseDown: "left"
        case .rightMouseDown: "right"
        default: "other(\(event.buttonNumber))"
        }
    }
}

/// Whether a window of the session takes the mouse where the pointer is: the drawing canvas only
/// where it has something to take a press, and no window of the session over Tilde's own windows,
/// such as Settings. Anywhere else the pointer goes to the window behind. The window server sends
/// a click to a window before the window can look at it, so the window decides at each place that
/// the pointer moves to, and takes or ignores the mouse from there.
@MainActor
final class PointerPassThrough {
    private final class WeakBox {
        weak var value: PointerPassThrough?
        init(_ value: PointerPassThrough) { self.value = value }
    }

    /// Tag placed in `eventSourceUserData` on re-posted right-clicks so Tilde never loops.
    static let repostedRightClickMarker: Int64 = 0x544C_4445_5243 // "TLDERC"
    private static var instances: [WeakBox] = []
    private(set) static var isPassingRightClickThrough = false
    private static let rightClickMonitors = EventMonitorBag()
    private static let rightClickTimeout = Countdown()
    /// Injectable seam for re-posting a passed-through right-mouse-down to the window server.
    static var postRightMouseDown: (_ point: CGPoint, _ flags: CGEventFlags, _ clickCount: Int64) -> Void = defaultPostRightMouseDown

    weak var window: NSWindow?
    /// The window is on screen to take the pointer: shown, and not paused. Without it, the window
    /// ignores the mouse.
    var isActive = false {
        didSet {
            update()
        }
    }
    /// Whether the window takes a press at a Quartz point.
    var takesPointer: (CGPoint) async -> Bool = { _ in true }
    /// Optional synchronous fast path to avoid allocating a Task on every mouse move; returning
    /// `nil` falls back to the async `takesPointer` check.
    var takesPointerSync: ((CGPoint) -> Bool?)?
    /// The pointer went through the window to the one behind. `isPress`: it pressed there.
    var onWentThrough: (_ isPress: Bool) -> Void = { _ in }
    /// The window takes the pointer again, at a Quartz point. The move that brought the pointer
    /// there went to the window behind.
    var onCameBack: (CGPoint) -> Void = { _ in }

    private let monitors = EventMonitorBag()
    /// The answer under way for the pointer's place.
    private var check: Task<Void, Never>?
    /// The newest place that came meanwhile, to check next.
    private var nextPoint: CGPoint?

    init() {
        Self.instances.removeAll { $0.value == nil }
        Self.instances.append(WeakBox(self))
    }

    static func isRepostedRightClick(_ event: NSEvent) -> Bool {
        event.cgEvent?.getIntegerValueField(.eventSourceUserData) == repostedRightClickMarker
    }

    /// Passes a right-click through every active annotation surface to the app, menu bar, or
    /// system window beneath by temporarily setting `ignoresMouseEvents = true` and re-posting a
    /// fresh `rightMouseDown` for the window server to hit-test from scratch.
    static func passThroughRightClick(_ event: NSEvent, at point: CGPoint) {
        guard !isRepostedRightClick(event) else {
            return
        }
        isPassingRightClickThrough = true
        instances.removeAll { $0.value == nil }
        for box in instances {
            if let window = box.value?.window, !window.ignoresMouseEvents {
                window.ignoresMouseEvents = true
            }
        }
        for window in NSApp?.windows ?? [] where window is AnnotationSurface {
            if !window.ignoresMouseEvents {
                window.ignoresMouseEvents = true
            }
        }
        watchRightClickRelease()
        let flags = event.cgEvent?.flags ?? []
        let clickCount = Int64(max(1, event.clickCount))
        postRightMouseDown(point, flags, clickCount)
    }

    static func endRightClickPassThrough() {
        guard isPassingRightClickThrough else {
            return
        }
        isPassingRightClickThrough = false
        rightClickMonitors.clear()
        rightClickTimeout.cancel()
        instances.removeAll { $0.value == nil }
        for box in instances {
            if let instance = box.value, instance.isActive {
                instance.update()
            }
        }
    }

    private static func watchRightClickRelease() {
        rightClickMonitors.clear()
        rightClickMonitors.addGlobal(matching: [.rightMouseUp, .mouseMoved]) { event in
            let type = event.type
            MainActor.assumeIsolated {
                if type == .rightMouseUp || (NSEvent.pressedMouseButtons & (1 << 1)) == 0 {
                    endRightClickPassThrough()
                }
            }
        }
        rightClickMonitors.addLocal(matching: [.rightMouseUp, .mouseMoved]) { event in
            let type = event.type
            MainActor.assumeIsolated {
                if type == .rightMouseUp || (NSEvent.pressedMouseButtons & (1 << 1)) == 0 {
                    endRightClickPassThrough()
                }
            }
            return event
        }
        rightClickTimeout.start(2.0) {
            if (NSEvent.pressedMouseButtons & (1 << 1)) == 0 {
                endRightClickPassThrough()
            }
        }
    }

    static func defaultPostRightMouseDown(at point: CGPoint, flags: CGEventFlags, clickCount: Int64) {
        guard let cgEvent = CGEvent(mouseEventSource: nil, mouseType: .rightMouseDown, mouseCursorPosition: point, mouseButton: .right) else {
            return
        }
        cgEvent.flags = flags
        cgEvent.setIntegerValueField(.mouseEventClickState, value: clickCount)
        cgEvent.setIntegerValueField(.eventSourceUserData, value: repostedRightClickMarker)
        cgEvent.post(tap: .cghidEventTap)
    }

    /// Asks `takesPointer` again where the pointer is, such as after a change of what it answers.
    func update() {
        guard isActive else {
            stopWatching()
            if window?.ignoresMouseEvents != true {
                window?.ignoresMouseEvents = true
            }
            return
        }
        startWatching()
        if Self.isPassingRightClickThrough {
            if window?.ignoresMouseEvents != true {
                window?.ignoresMouseEvents = true
            }
            return
        }
        pointerMoved(to: NSEvent.mouseLocation.flipped)
    }

    /// Moves in any app, and the end of a press: a press keeps the window that it started in.
    /// A press in another app is one that went through.
    private func startWatching() {
        guard monitors.isEmpty else {
            return
        }
        monitors.addGlobal(matching: [.mouseMoved, .leftMouseUp, .leftMouseDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
        }
        monitors.addLocal(matching: [.mouseMoved, .leftMouseUp]) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
            return event
        }
    }

    private func stopWatching() {
        monitors.clear()
        check?.cancel()
        check = nil
        nextPoint = nil
    }

    private func handle(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            onWentThrough(true)
            return
        }
        if Self.isPassingRightClickThrough {
            return
        }
        pointerMoved(to: NSEvent.mouseLocation.flipped)
    }

    /// One answer at a time; of the places that come meanwhile, the newest is checked next.
    private func pointerMoved(to point: CGPoint) {
        if Self.isPassingRightClickThrough {
            return
        }
        if let takes = takesPointerSync?(point) {
            check?.cancel()
            check = nil
            nextPoint = nil
            apply(takes: takes)
            return
        }
        guard check == nil else {
            nextPoint = point
            return
        }
        check = Task {
            let takes = await takesPointer(point)
            // Watching stopped meanwhile.
            if Task.isCancelled || Self.isPassingRightClickThrough {
                return
            }
            check = nil
            apply(takes: takes)
            if let next = nextPoint {
                nextPoint = nil
                pointerMoved(to: next)
            }
        }
    }

    private func apply(takes: Bool) {
        if Self.isPassingRightClickThrough {
            if window?.ignoresMouseEvents != true {
                window?.ignoresMouseEvents = true
            }
            return
        }
        let wasTaking = window?.ignoresMouseEvents == false
        let wantsIgnore = !takes
        if window?.ignoresMouseEvents != wantsIgnore {
            window?.ignoresMouseEvents = wantsIgnore
        }
        if wasTaking, !takes {
            onWentThrough(false)
        }
        if !wasTaking, takes {
            onCameBack(NSEvent.mouseLocation.flipped)
        }
    }
}
