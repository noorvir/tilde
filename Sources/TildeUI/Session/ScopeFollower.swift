import AppKit

/// Follows a window, such as the one that a session is limited to or that a wireframe is on:
/// it says when the window may have moved or resized, when its app quits, and when another
/// app comes to the front. The window list's reads check the window too, for windows that
/// send no move notifications.
@MainActor
final class ScopeFollower {
    /// Check the window now. `frame`: its frame as the window itself reported it, which can be
    /// ahead of the window list; nil to read it.
    var onCheck: (_ frame: CGRect?) -> Void = { _ in }
    var onAppQuit: () -> Void = {}
    var onFrontApp: (pid_t?) -> Void = { _ in }

    private var windowObserver: WindowObserver?
    nonisolated(unsafe) private var observers: [(center: NotificationCenter, token: NSObjectProtocol)] = []
    private var lastFrame: CGRect?

    deinit {
        for (center, token) in observers {
            center.removeObserver(token)
        }
    }

    /// The window's frame now, from the window itself, where it says so: the window list can be
    /// some frames behind while the window moves, and a check with it would move what follows
    /// the window back. Nil when only the window list knows.
    var frame: CGRect? {
        windowObserver?.frame
    }

    /// Follows `window`; `page` is the view of Tilde's browser page when it is the browser's.
    func start(_ window: ElementPicker.WindowInfo, page: NSView?) {
        stop()
        windowObserver = WindowObserver(window: window) { [weak self] frame in
            self?.windowMoved(to: frame)
        }
        let workspace = NSWorkspace.shared.notificationCenter
        observe(NSWorkspace.didTerminateApplicationNotification, in: workspace) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            if app?.processIdentifier == window.pid {
                self?.onAppQuit()
            }
        }
        observe(NSWorkspace.didActivateApplicationNotification, in: workspace) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            self?.onFrontApp(app?.processIdentifier)
        }
        // The browser's page also moves in its window, such as when the notes panel opens.
        if let page {
            page.postsFrameChangedNotifications = true
            observe(NSView.frameDidChangeNotification, in: .default, object: page) { [weak self] _ in
                self?.onCheck(nil)
            }
        }
    }

    func stop() {
        windowObserver?.invalidate()
        windowObserver = nil
        lastFrame = nil
        for (center, token) in observers {
            center.removeObserver(token)
        }
        observers = []
    }

    /// The window moved, resized, or closed: `WindowObserver` pushes changed frames at 120 Hz on
    /// its own thread; nil signals close/miniaturize so the caller re-checks via the window list.
    private func windowMoved(to frame: CGRect?) {
        if let frame {
            guard frame != lastFrame else {
                return
            }
            lastFrame = frame
            onCheck(frame)
            return
        }
        lastFrame = nil
        onCheck(nil)
    }

    private func observe(_ name: Notification.Name, in center: NotificationCenter, object: Any? = nil, _ handle: @escaping @MainActor (Notification) -> Void) {
        let token = center.addObserver(forName: name, object: object, queue: .main) { note in
            MainActor.assumeIsolated {
                handle(note)
            }
        }
        observers.append((center, token))
    }
}
