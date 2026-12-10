import AppKit
import os

/// The user's app that takes the keyboard when the session gives it away: the one part that
/// knows the last other app in front and how macOS lets Tilde hand the keyboard to it.
@MainActor
final class OtherAppKeyboard {
    /// The last other app that came forward: it takes the keyboard while Tilde itself is in
    /// front.
    private var lastOtherApp: NSRunningApplication?
    /// Counts each time the keyboard changes hands, so a late retry of the one before stops.
    private var turn = 0
    private var observer: NSObjectProtocol?
    private let log = Logger(subsystem: "dev.tilde.app", category: "keys")

    init() {
        // The app in front when Tilde starts sends no notice of it.
        if let front = NSWorkspace.shared.frontmostApplication, front != .current {
            lastOtherApp = front
        }
        observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                if let app, app != .current {
                    self?.lastOtherApp = app
                }
            }
        }
    }

    /// Tilde took the keyboard: a retry that still waits to give it away stops.
    func keyboardTaken() {
        turn += 1
    }

    /// The user's app takes the keyboard from Tilde's key window. Tilde has it in one of two
    /// ways, and macOS gives it back in a different way for each:
    /// - A key panel over the app in front, as at a session's start: Tilde steps back. A
    ///   request to bring that app forward does nothing, as it is in front already.
    /// - Tilde itself in front, as after a click on the HUD or the start shortcut: the last
    ///   other app comes forward, which macOS allows only once Tilde yields to it.
    /// The way that fits is tried first, and the other one if a window of Tilde still has the
    /// keyboard after it.
    func giveKeyboard() {
        // A window of Tilde that is not the session's has the keyboard, such as Tilde's
        // browser or Settings: it keeps it, and no other app comes in front of it.
        if let key = NSApp.keyWindow, !(key is FloatingPanel) {
            return
        }
        turn += 1
        let front = NSWorkspace.shared.frontmostApplication
        let isOtherAppInFront = front.map { $0 != .current && $0.isActive } ?? false
        let other = lastOtherApp.flatMap { $0.isTerminated ? nil : $0 } ?? (front == .current ? nil : front) ?? Self.appOfTopWindow()
        let ways: [Way] = isOtherAppInFront ? [.stepBack, .bringForward] : [.bringForward, .stepBack]
        give(ways, to: other)
    }

    /// The app of the window on top of the others, apart from Tilde's: for when no app came
    /// forward since Tilde started.
    private static func appOfTopWindow() -> NSRunningApplication? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]] ?? []
        for window in windows where window[kCGWindowLayer] as? Int == 0 {
            if let pid = window[kCGWindowOwnerPID] as? pid_t, pid != getpid(), let app = NSRunningApplication(processIdentifier: pid) {
                return app
            }
        }
        return nil
    }

    /// Tilde has a key window, or is the app in front with none, as after its comment box,
    /// which brought it forward, left the screen: then no app has the keyboard.
    private var hasKeyboardStill: Bool {
        NSApp.keyWindow != nil || NSWorkspace.shared.frontmostApplication == .current
    }

    private enum Way: String {
        case stepBack, bringForward
    }

    private func give(_ ways: [Way], to other: NSRunningApplication?) {
        guard let way = ways.first, hasKeyboardStill else {
            return
        }
        let turn = turn
        traceFront("give \(way.rawValue)")
        switch way {
        case .stepBack:
            NSApp.deactivate()
        case .bringForward:
            if let other {
                NSApp.yieldActivation(to: other)
                other.activate()
            }
        }
        // macOS takes the keyboard away a moment later, or not at all.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            MainActor.assumeIsolated {
                // Not once the keyboard changed hands again.
                guard let self, self.turn == turn else {
                    return
                }
                let isGiven = !self.hasKeyboardStill
                self.log.notice("keyboard given back by \(way.rawValue, privacy: .public) to \(other?.bundleIdentifier ?? "the app in front", privacy: .public): \(isGiven)")
                self.give(isGiven ? [] : Array(ways.dropFirst()), to: other)
            }
        }
    }
}
