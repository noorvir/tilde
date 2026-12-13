import AppKit
import ApplicationServices
import os

/// Which page a window shows: its web address, or else its title. It tells pages apart in
/// browsers (also when a page changes its address without loading) and in most apps.
struct PageIdentity: Equatable, Sendable, Codable {
    /// The address without its fragment; nil outside web content.
    var url: String?
    var title: String?

    /// Whether this is the same page: true or false when the identities can tell, nil when
    /// they cannot, such as in the Simulator, whose window title never changes.
    func isSamePage(as other: PageIdentity) -> Bool? {
        if let url, let otherURL = other.url {
            return url == otherURL
        }
        if let title, let otherTitle = other.title, title != otherTitle {
            return false
        }
        return nil
    }

    private enum WebAreaCache: @unchecked Sendable {
        case noWebArea
        case area(AXUIElement)
    }

    private static let askedApps = OSAllocatedUnfairLock(initialState: Set<pid_t>())
    /// Per-window cache keyed by CFHash + pid so native windows avoid 600-node BFS on every 1 Hz check.
    private static let webAreas = OSAllocatedUnfairLock(initialState: [WindowKey: WebAreaCache]())

    private struct WindowKey: Hashable, Sendable {
        let pid: pid_t
        let hash: CFHashCode
    }

    /// Chromium browsers and Electron apps describe web content only when asked, and it takes
    /// them a moment: ask once per running process when a session starts.
    static func askAppsToDescribeWebContent() {
        guard AXIsProcessTrusted() else {
            return
        }
        let own = ProcessInfo.processInfo.processIdentifier
        let pids = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != own }
            .map(\.processIdentifier)
        let unasked = askedApps.withLock { asked in
            pids.filter { asked.insert($0).inserted }
        }
        guard !unasked.isEmpty else {
            return
        }
        Task.detached {
            for pid in unasked {
                let app = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(app, 0.25)
                AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            }
        }
    }

    /// Reads a window's page through Accessibility. Call off the main thread: it waits for
    /// the other app.
    static func read(pid: pid_t, windowFrame: CGRect) -> PageIdentity? {
        // AX on our own process runs AppKit/WKWebView accessibility on this background thread, which crashes WebKit.
        guard pid != ProcessInfo.processInfo.processIdentifier, AXIsProcessTrusted() else {
            return nil
        }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        // The app may have opened after the session started. Asked once: it is not free.
        if askedApps.withLock({ $0.insert(pid).inserted }) {
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
        let windows: [AXUIElement] = app.attribute(kAXWindowsAttribute) ?? []
        guard let window = windows.first(where: { $0.frame.map { $0.insetBy(dx: -2, dy: -2).contains(windowFrame.insetBy(dx: 2, dy: 2)) } ?? false }) else {
            return nil
        }
        let title: String? = window.attribute(kAXTitleAttribute)
        let url = cachedWebAddress(in: window, pid: pid)
        return PageIdentity(url: url, title: title)
    }

    private static func cachedWebAddress(in window: AXUIElement, pid: pid_t) -> String? {
        let key = WindowKey(pid: pid, hash: CFHash(window))
        if let cached = webAreas.withLock({ $0[key] }) {
            switch cached {
            case .noWebArea:
                return nil
            case .area(let area):
                if let url = url(of: area) {
                    return url
                }
            }
        }
        if let found = findWebArea(in: window) {
            webAreas.withLock { cache in
                if cache.count > 128 {
                    cache.removeAll(keepingCapacity: true)
                }
                cache[key] = .area(found.area)
            }
            return found.url
        }
        webAreas.withLock { cache in
            if cache.count > 128 {
                cache.removeAll(keepingCapacity: true)
            }
            cache[key] = .noWebArea
        }
        return nil
    }

    private static func url(of element: AXUIElement) -> String? {
        if let url: URL = element.attribute("AXURL") {
            return withoutFragment(url.absoluteString)
        }
        if let text: String = element.attribute("AXURL") {
            return withoutFragment(text)
        }
        return nil
    }

    /// The first web area and its address, breadth first, within a budget.
    private static func findWebArea(in window: AXUIElement) -> (area: AXUIElement, url: String)? {
        var queue = [window]
        var head = 0
        var visited = 0
        while head < queue.count, visited < 600 {
            let element = queue[head]
            head += 1
            visited += 1
            let attrs = element.attributes([kAXRoleAttribute, kAXChildrenAttribute])
            let role: String? = attrs[kAXRoleAttribute].flatMap(AXUIElement.cast)
            if role == "AXWebArea", let address = url(of: element) {
                return (element, address)
            }
            if let children: [AXUIElement] = attrs[kAXChildrenAttribute].flatMap(AXUIElement.cast) {
                queue.append(contentsOf: children)
            }
        }
        return nil
    }

    /// A plain fragment is a place on the page; `#/` and `#!` are routes of a single page app.
    static func withoutFragment(_ address: String) -> String {
        guard let hash = address.firstIndex(of: "#") else {
            return address
        }
        let fragment = address[address.index(after: hash)...]
        return fragment.hasPrefix("/") || fragment.hasPrefix("!") ? address : String(address[..<hash])
    }
}
