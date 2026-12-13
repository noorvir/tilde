import TildeCore
import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI
import WebKit

/// High-frequency scroll/hover overlay state for Tilde's browser so scrolling only redraws
/// `ConnectorLines` instead of invalidating the full browser window view hierarchy.
@MainActor
final class BrowserOverlayState: ObservableObject {
    @Published var anchorRects: [UUID: CGRect] = [:]
    @Published var selectedNote: UUID?
    @Published var hoveredNote: UUID?
    @Published var flashedNote: UUID?
}

/// Low-frequency note card metadata (which notes exist on the page and which is selected) so
/// `NotesPanel` never re-evaluates on scroll ticks when only coordinates change.
@MainActor
final class BrowserNoteMeta: ObservableObject {
    @Published var foundAnchors: Set<UUID> = []
    @Published var selectedNote: UUID?
}

/// Tilde's built-in browser. Pages opened here give full DOM and React data when annotated.
/// Its window has tabs; "the page" is the active tab's everywhere below.
@MainActor
final class BrowserController: NSObject, ObservableObject, NSWindowDelegate {
    @Published private(set) var tabs = BrowserTabs() {
        didSet {
            if tabs.active != oldValue.active {
                activeTabChanged()
            }
        }
    }
    @Published var address = ""
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published private(set) var isLoading = false
    /// The current page without its fragment.
    @Published private(set) var pageURL: String?
    let overlay = BrowserOverlayState()
    let noteMeta = BrowserNoteMeta()

    /// Where each annotation on the current page is, in web view points from the top left.
    /// Annotations on other pages, or not found on this one, have no entry.
    private(set) var anchorRects: [UUID: CGRect] {
        get { overlay.anchorRects }
        set {
            overlay.anchorRects = newValue
            let found = Set(newValue.keys)
            if noteMeta.foundAnchors != found {
                noteMeta.foundAnchors = found
            }
        }
    }
    /// Changes when ⌘L asks the toolbar to focus and select the address field.
    @Published private(set) var addressFocusRequest = 0
    /// Whether the notes panel is open beside the page.
    @Published var showsNotes = true
    /// The bar that offers to import logins was closed; until Tilde quits.
    @Published var hidesLoginImport = false
    #if DEBUG
    private var pageFrameForTesting: CGRect?
    #endif
    /// The note whose element the page highlights.
    var selectedNote: UUID? {
        get { overlay.selectedNote }
        set {
            if overlay.selectedNote != newValue {
                overlay.selectedNote = newValue
                noteMeta.selectedNote = newValue
            }
        }
    }
    /// The note whose card is under the pointer.
    var hoveredNote: UUID? {
        get { overlay.hoveredNote }
        set {
            if overlay.hoveredNote != newValue {
                overlay.hoveredNote = newValue
            }
        }
    }
    /// The note whose outline flashes after Tilde scrolled to it.
    private(set) var flashedNote: UUID? {
        get { overlay.flashedNote }
        set {
            if overlay.flashedNote != newValue {
                overlay.flashedNote = newValue
            }
        }
    }
    /// A note to scroll to once its page has loaded and its element is found.
    private var pendingReveal: UUID?

    /// The session's annotations, which the notes panel lists. Set by the controller.
    weak var controller: AnnotationController?
    /// The annotations to find on each page; set when the drafts change.
    var anchors: [UUID: PageAnchor] = [:] {
        didSet {
            if anchors != oldValue {
                resolveAnchors()
            }
        }
    }

    /// The active tab's web view, made when the browser first needs it.
    var webView: WKWebView {
        let webView = pages.webView(for: tabs.active)
        if webView !== observed {
            observe(webView)
        }
        return webView
    }
    /// Holds the active tab's web view in the window, so that what follows the page's frame
    /// follows one view whatever the tab.
    let pageView = NSView()
    private(set) var window: NSWindow?
    private lazy var pages = makePages()
    private weak var observed: WKWebView?
    private var observations: [AnyCancellable] = []
    private var isResolving = false
    private var resolvesAgain = false
    private var resolveWatchdog: Task<Void, Never>?
    private static let jsonDecoder = JSONDecoder()

    private func makePages() -> BrowserPages {
        let pages = BrowserPages()
        pages.onChange = { [weak self] id in
            if let self, id == self.tabs.active {
                self.resolveAnchors()
                self.controller?.hoverPicker.scrolled()
            }
        }
        pages.onRects = { [weak self] id, json in
            if let self, id == self.tabs.active {
                self.applyResolvedAnchors(json)
                self.controller?.hoverPicker.scrolled()
            }
        }
        pages.onScroll = { [weak self] id in
            if let self, id == self.tabs.active, self.controller?.hover != nil {
                self.controller?.hoverPicker.scrolled()
            }
        }
        pages.onTitleChange = { [weak self] in self?.objectWillChange.send() }
        pages.onOpen = { [weak self] opener, configuration, inFront in
            guard let self else {
                return nil
            }
            // The tab has its view before it is active, so that it keeps WebKit's configuration.
            var tabs = self.tabs
            let id = tabs.open(after: opener, inFront: inFront)
            let webView = pages.webView(for: id, configuration: configuration)
            self.tabs = tabs
            return webView
        }
        pages.onClose = { [weak self] id in self?.closeTab(id) }
        return pages
    }

    /// The page state is this web view's from now on.
    private func observe(_ webView: WKWebView) {
        observed = webView
        observations = [
            webView.publisher(for: \.url).sink { [weak self] url in
                // A blank tab has no address.
                self?.address = url == BrowserPages.blank ? "" : url?.absoluteString ?? ""
                self?.pageURL = PageAnchor.pageURL(url)
                self?.resolveAnchors()
            },
            webView.publisher(for: \.canGoBack).sink { [weak self] value in self?.canGoBack = value },
            webView.publisher(for: \.canGoForward).sink { [weak self] value in self?.canGoForward = value },
            webView.publisher(for: \.isLoading).sink { [weak self] value in
                self?.isLoading = value
                if !value {
                    self?.resolveAnchors()
                }
            },
            webView.publisher(for: \.title).sink { [weak self] title in self?.window?.title = title ?? "Tilde Browser" },
        ]
    }

    /// Another tab is the active one: its page is in the window and is the page that the rest
    /// of Tilde reads, at once.
    private func activeTabChanged() {
        // The places of the notes on the tab before are not places on this page.
        if !anchorRects.isEmpty {
            anchorRects = [:]
        }
        showPage()
        controller?.refreshHover()
    }

    /// Prevents `tabs.didSet` from reloading a parked page right before `show(_:on:)` loads a new URL.
    private var suppressesUnpark = false

    /// Puts the active tab's web view in the window.
    private func showPage() {
        if !suppressesUnpark {
            pages.unpark(tabs.active)
        }
        let webView = self.webView
        guard webView.superview !== pageView else {
            return
        }
        let hadKeyboard = (window?.firstResponder as? NSView)?.isDescendant(of: pageView) == true
        for view in pageView.subviews {
            view.removeFromSuperview()
        }
        webView.frame = pageView.bounds
        webView.autoresizingMask = [.width, .height]
        pageView.addSubview(webView)
        if hadKeyboard {
            window?.makeFirstResponder(webView)
        }
    }

    /// The page's frame on screen, in AppKit coordinates, while the window is open.
    var pageFrame: CGRect? {
        #if DEBUG
        if let pageFrameForTesting {
            return pageFrameForTesting
        }
        #endif
        // No visible browser window or live web view: never trigger lazy WebView creation here.
        guard let window, window.isVisible, let webView = observed, webView.window === window else {
            return nil
        }
        return window.convertToScreen(webView.convert(webView.bounds, to: nil))
    }

    /// The height of the row of tabs: the window's title bar, so that the traffic lights
    /// centre on the tabs whatever height macOS gives the bar. A window in full screen has no
    /// title bar, and the row keeps its usual height.
    var tabRowHeight: CGFloat {
        guard let window, window.contentLayoutRect.maxY < window.frame.height else {
            return BrowserMetrics.tabRowHeight
        }
        return window.frame.height - window.contentLayoutRect.maxY
    }

    /// The height of what is above the page: the row of tabs and the toolbar.
    var topHeight: CGFloat {
        tabRowHeight + BrowserMetrics.toolbarHeight
    }

    /// The browser window's number while it is on screen.
    var windowNumber: Int? {
        // A hidden window is still the session's: it comes back with the session.
        guard let window, window.isVisible || isHidden else {
            return nil
        }
        return window.windowNumber
    }

    /// Brings the browser's window forward. `url`: a page to show too, in a tab that shows it
    /// already, else in a blank tab, else in a new one; the user's pages stay. `screen`: the
    /// HUD's; a window that opens comes on that screen, below the HUD.
    func show(_ url: URL? = nil, on screen: NSScreen? = nil) {
        let window = self.window ?? makeWindow()
        if let screen, !window.isVisible, window.screen != screen {
            let visible = [screen.visibleFrame]
            window.setFrame(Self.belowHUD(Self.onScreen(window.frame, screens: visible), screens: visible), display: false)
        }

        if let url {
            suppressesUnpark = true
            _ = tabs.show(page: PageAnchor.pageURL(url) ?? url.absoluteString, pages: pages.shown)
            suppressesUnpark = false
            pages.forgetParked(tabs.active)
            webView.load(URLRequest(url: url))
        }
        showPage()
        isHidden = false
        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        // Activation is cooperative since macOS 14 and may be refused; raise the window anyway.
        window.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
    }

    func load(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            return
        }

        var candidate = trimmed
        if !trimmed.contains("://") {
            let isLocal = trimmed.hasPrefix("localhost") || trimmed.hasPrefix("127.0.0.1") || trimmed.hasPrefix("0.0.0.0")
            candidate = (isLocal ? "http://" : "https://") + trimmed
            // Words without a domain are a search, as in Safari's address bar.
            if !isLocal, trimmed.contains(" ") || !trimmed.contains(".") {
                var search = URLComponents(string: "https://www.google.com/search")!
                search.queryItems = [URLQueryItem(name: "q", value: trimmed)]
                candidate = search.string ?? candidate
            }
        }
        guard let url = URL(string: candidate) else {
            return
        }
        webView.load(URLRequest(url: url))
    }

    /// Closes the window. Its tabs stay for the next time it opens.
    func close() {
        cancelAnchorResolution()
        if window?.isVisible == true || window?.isMiniaturized == true {
            window?.close()
        } else if isHidden {
            // No window closes, so its pages stop and the Dock policy updates here.
            pages.park()
            NSApp.titledWindowWillClose(window)
        }
        isHidden = false
    }

    /// The window is off the screen while its session is inactive: its pages stay as they are.
    private(set) var isHidden = false

    /// Takes the window off the screen until `show()`, with its pages as they are.
    func hide() {
        guard window?.isVisible == true else {
            return
        }
        isHidden = true
        window?.orderOut(nil)
    }

    /// Adds cookies, such as logins imported from Chrome, to the browser's persistent store.
    func add(_ cookies: [HTTPCookie]) async {
        let store = WKWebsiteDataStore.default().httpCookieStore
        await withTaskGroup(of: Void.self) { group in
            for cookie in cookies {
                group.addTask { @MainActor in
                    await store.setCookie(cookie)
                }
            }
        }
    }

    /// Removes the browser's cookies, logins, cache and other site data.
    func clearData() async {
        await WKWebsiteDataStore.default().removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    }

    // MARK: - Menu and mouse commands

    @objc func goBack(_ sender: Any?) {
        webView.goBack()
    }

    @objc func goForward(_ sender: Any?) {
        webView.goForward()
    }

    @objc func reload(_ sender: Any?) {
        webView.reload()
    }

    @objc func openLocation(_ sender: Any?) {
        addressFocusRequest += 1
    }

    @objc func zoomIn(_ sender: Any?) {
        webView.pageZoom = min(webView.pageZoom + 0.1, 3)
    }

    @objc func zoomOut(_ sender: Any?) {
        webView.pageZoom = max(webView.pageZoom - 0.1, 0.3)
    }

    @objc func actualSize(_ sender: Any?) {
        webView.pageZoom = 1
    }

    @objc func toggleNotes(_ sender: Any?) {
        showsNotes.toggle()
    }

    /// Opens a blank tab, with the keyboard in the address field.
    @objc func newTab(_ sender: Any?) {
        tabs.open()
        // From the overlay on the page, the keyboard goes to the browser's window first.
        window?.makeKey()
        openLocation(nil)
    }

    func selectTab(_ id: BrowserTabs.ID) {
        tabs.select(id)
    }

    /// Closes a tab and its page; the last tab unloads and closes the window.
    func closeTab(_ id: BrowserTabs.ID) {
        guard tabs.ids.count > 1 else {
            pages.remove(id)
            pageURL = nil
            address = ""
            anchorRects = [:]
            close()
            return
        }
        tabs.close(id)
        pages.remove(id)
    }

    /// ⌘W: the active tab in the browser, or else the window in front.
    @objc func closeTabOrWindow(_ sender: Any?) {
        if hasKeyboard {
            closeTab(tabs.active)
        } else {
            NSApp.keyWindow?.performClose(sender)
        }
    }

    /// Whether the keyboard is in the browser: in its window, or in the overlay on its page,
    /// which is a child window of it.
    private var hasKeyboard: Bool {
        guard let window, let key = NSApp.keyWindow else {
            return false
        }
        return key === window || key.parent === window
    }

    @objc func selectNextTab(_ sender: Any?) {
        tabs.step(1)
    }

    @objc func selectPreviousTab(_ sender: Any?) {
        tabs.step(-1)
    }

    /// ⌘1 to ⌘9; the menu item's tag is the digit.
    @objc func selectTabNumber(_ sender: NSMenuItem) {
        tabs.select(number: sender.tag)
    }

    /// Browser commands work while the browser window is in front; the commands of its tabs
    /// also from the overlay on its page. ⌘W closes other windows too.
    @objc func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(closeTabOrWindow(_:)):
            item.title = hasKeyboard ? "Close Tab" : "Close"
            return NSApp.keyWindow != nil
        case #selector(newTab(_:)), #selector(selectNextTab(_:)), #selector(selectPreviousTab(_:)), #selector(selectTabNumber(_:)):
            return hasKeyboard
        default:
            break
        }
        guard window?.isKeyWindow == true else {
            return false
        }
        switch item.action {
        case #selector(goBack(_:)):
            return webView.canGoBack
        case #selector(goForward(_:)):
            return webView.canGoForward
        case #selector(toggleNotes(_:)):
            item.title = showsNotes ? "Hide Notes" : "Show Notes"
            return true
        default:
            return true
        }
    }

    /// The mouse's side buttons go back and forward over the browser window, and ⌘← and ⌘→
    /// do too while no text field has the keyboard. Runs before the overlay sees the event.
    func handle(_ event: NSEvent) -> Bool {
        guard let window, window.isVisible else {
            return false
        }
        switch event.type {
        case .otherMouseDown where window.frame.contains(NSEvent.mouseLocation):
            if event.buttonNumber == 3 {
                webView.goBack()
                return true
            }
            if event.buttonNumber == 4 {
                webView.goForward()
                return true
            }
        case .keyDown where window.isKeyWindow:
            let responder = window.firstResponder
            let isTyping = responder is NSText
            let isInPage = (responder as? NSView)?.isDescendant(of: webView) == true
            if controller?.handleKey(event, in: .browser(isTyping: isTyping, isInPage: isInPage)) == true {
                return true
            }
            // ⌘← and ⌘→, while no text field has the keyboard.
            guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command, !isTyping else {
                return false
            }
            if Int(event.keyCode) == kVK_LeftArrow {
                webView.goBack()
                return true
            }
            if Int(event.keyCode) == kVK_RightArrow {
                webView.goForward()
                return true
            }
        default:
            break
        }
        return false
    }

    func reloadOrStop() {
        if isLoading {
            webView.stopLoading()
        } else {
            webView.reload()
        }
    }

    /// Inspects the DOM element at a Quartz screen point inside the web view.
    func inspect(at point: CGPoint) async -> Picked? {
        guard let window else {
            return nil
        }

        let windowPoint = window.convertPoint(fromScreen: point.flipped)
        let viewPoint = webView.convert(windowPoint, from: nil)
        guard webView.bounds.contains(viewPoint) else {
            return nil
        }

        let x = viewPoint.x
        let y = webView.isFlipped ? viewPoint.y : webView.bounds.height - viewPoint.y
        let result = try? await webView.callAsyncJavaScript(
            "return window.__tilde ? window.__tilde.inspect(x, y) : null",
            arguments: ["x": x, "y": y],
            contentWorld: .page
        )
        guard let json = result as? String,
              let data = json.data(using: .utf8),
              let combined = try? Self.jsonDecoder.decode(InspectedPayload.self, from: data)
        else {
            return nil
        }
        let element = combined.element
        let extras = combined.inspection

        let rect = extras.rect
        let viewRect: CGRect
        if webView.isFlipped {
            viewRect = CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
        } else {
            viewRect = CGRect(x: rect.x, y: webView.bounds.height - rect.y - rect.height, width: rect.width, height: rect.height)
        }
        let visible = viewRect.intersection(webView.bounds)
        let screenRect = window.convertToScreen(webView.convert(visible, to: nil))

        let details = [
            "\(element.tag)  \(Int(rect.width))×\(Int(rect.height))",
            "color  \(extras.color)",
            "font  \(extras.font)",
        ]
        let anchor = PageAnchor(
            url: PageAnchor.pageURL(URL(string: element.url)) ?? element.url, selector: element.selector,
            text: element.text.isEmpty ? nil : String(element.text.prefix(80)),
            documentRect: CGRect(x: rect.x + extras.scrollX, y: rect.y + extras.scrollY, width: rect.width, height: rect.height)
        )
        var picked = Picked(frame: screenRect.flipped, element: .web(element), chip: element.tag, details: details)
        picked.anchor = anchor
        return picked
    }

    /// The anchor of a dragged region (Quartz screen rect) on the current page, or nil when
    /// the region is not over the page.
    func regionAnchor(for rect: CGRect) async -> PageAnchor? {
        guard let window, window.isVisible, let pageURL else {
            return nil
        }
        let viewRect = webView.convert(window.convertFromScreen(rect.flipped), from: nil)
        guard webView.bounds.intersects(viewRect) else {
            return nil
        }
        let top = webView.isFlipped ? viewRect.minY : webView.bounds.height - viewRect.maxY
        let info = try? await webView.callAsyncJavaScript(
            "return window.__tilde ? { scroll: window.__tilde.scroll(), scroller: window.__tilde.scroller(x, y) } : null",
            arguments: ["x": viewRect.midX, "y": top + viewRect.height / 2],
            contentWorld: .page
        ) as? [String: Any]
        let offsets = info?["scroll"] as? [Double] ?? [0, 0]
        let documentRect = CGRect(x: viewRect.minX + offsets[0], y: top + offsets[1], width: viewRect.width, height: viewRect.height)
        var anchor = PageAnchor(url: pageURL, selector: nil, text: nil, documentRect: documentRect)
        if let panel = info?["scroller"] as? [String: Any],
           let selector = panel["selector"] as? String, let x = panel["x"] as? Double, let y = panel["y"] as? Double
        {
            anchor.scroller = selector
            anchor.scrollerOffset = CGPoint(x: x, y: y)
        }
        return anchor
    }

    /// Selects a note and shows its element: scrolls to it on the open page, or selects the tab
    /// of its page, or else opens its page, and scrolls once the element is found there (for
    /// up to 3 s).
    func reveal(_ id: UUID) {
        guard let anchor = anchors[id] else {
            return
        }
        selectedNote = id
        guard anchor.url == pageURL else {
            pendingReveal = id
            let shown = pages.shown
            if let tab = tabs.ids.first(where: { shown[$0] == anchor.url }) {
                tabs.select(tab)
                show()
            } else if let url = URL(string: anchor.url) {
                show(url)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                if self?.pendingReveal == id {
                    self?.pendingReveal = nil
                }
            }
            return
        }
        scroll(to: id)
    }

    /// Centres the note's element in the page, smoothly, and flashes its outline.
    private func scroll(to id: UUID) {
        guard let rect = anchorRects[id] else {
            return
        }
        let offset = rect.midY - webView.bounds.height / 2
        if rect.minY < 0 || rect.maxY > webView.bounds.height {
            webView.evaluateJavaScript("window.scrollBy({ top: \(offset), behavior: 'smooth' })")
        }
        flashedNote = id
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
            if self?.flashedNote == id {
                self?.flashedNote = nil
            }
        }
    }

    /// Finds the anchors of the current page in it again. Runs one lookup at a time; changes
    /// during a lookup run one more.
    private var resolveNumber = 0
    /// Highest resolve number whose result (or empty-clear/cancel) was applied; drops older late answers.
    private var appliedResolveNumber = 0
    /// Incremented only on explicit teardown/close so slow (>500 ms) page answers still apply.
    private var resolveCancelGeneration = 0

    private func cancelAnchorResolution() {
        resolveNumber += 1
        appliedResolveNumber = resolveNumber
        resolveCancelGeneration += 1
        resolveWatchdog?.cancel()
        resolveWatchdog = nil
        isResolving = false
        resolvesAgain = false
    }

    func resolveAnchors() {
        guard !isResolving else {
            resolvesAgain = true
            return
        }
        let onPage = anchors.filter { $0.value.url == pageURL }
        guard !onPage.isEmpty else {
            resolveNumber += 1
            appliedResolveNumber = resolveNumber
            if !anchorRects.isEmpty {
                anchorRects = [:]
            }
            if let activeWebView = observed, activeWebView.url != nil, activeWebView.url != BrowserPages.blank {
                Task {
                    _ = try? await activeWebView.callAsyncJavaScript("if (window.__tilde && window.__tilde.setAnchors) window.__tilde.setAnchors([])", arguments: [:], contentWorld: .page)
                }
            }
            return
        }
        guard let activeWebView = observed else {
            return
        }

        isResolving = true
        // A page coming back from memory can leave the question unanswered: ask again.
        resolveNumber += 1
        let number = resolveNumber
        let cancelGen = resolveCancelGeneration
        let expectedPage = pageURL
        resolveWatchdog?.cancel()
        resolveWatchdog = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            if let self, !Task.isCancelled, self.isResolving, self.resolveNumber == number {
                self.isResolving = false
                self.resolveAnchors()
            }
        }
        let list = onPage.map { id, anchor -> [String: Any] in
            let rect = anchor.documentRect
            var entry: [String: Any] = ["id": id.uuidString, "rect": ["x": rect.minX, "y": rect.minY, "width": rect.width, "height": rect.height]]
            entry["selector"] = anchor.selector
            entry["text"] = anchor.text
            entry["scroller"] = anchor.scroller
            entry["scrollerX"] = anchor.scrollerOffset?.x
            entry["scrollerY"] = anchor.scrollerOffset?.y
            return entry
        }
        Task {
            defer {
                if resolveNumber == number {
                    resolveWatchdog?.cancel()
                    resolveWatchdog = nil
                    isResolving = false
                    if resolvesAgain {
                        resolvesAgain = false
                        resolveAnchors()
                    }
                }
            }
            let result = try? await activeWebView.callAsyncJavaScript(
                "return window.__tilde ? (window.__tilde.setAnchors ? window.__tilde.setAnchors(anchors) : window.__tilde.resolve(anchors)) : null",
                arguments: ["anchors": list],
                contentWorld: .page
            )
            // Drop responses after explicit cancel/close, tab switch, navigation, or a newer applied result.
            guard resolveCancelGeneration == cancelGen, number >= appliedResolveNumber,
                  activeWebView === self.observed, pageURL == expectedPage, let json = result as? String
            else {
                return
            }
            appliedResolveNumber = number
            applyResolvedAnchors(json)
        }
    }

    private func applyResolvedAnchors(_ json: String) {
        guard let data = json.data(using: .utf8),
              let rects = try? Self.jsonDecoder.decode([String: Inspection.Rect?].self, from: data)
        else {
            return
        }
        var resolved: [UUID: CGRect] = [:]
        resolved.reserveCapacity(rects.count)
        for (id, rect) in rects {
            if let id = UUID(uuidString: id), let rect {
                resolved[id] = CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
            }
        }
        if resolved != anchorRects {
            anchorRects = resolved
        }
        if let id = pendingReveal, resolved[id] != nil {
            pendingReveal = nil
            scroll(to: id)
        }
    }

    /// Snapshot of the web page under `rect` (Quartz coordinates). Needs no Screen Recording
    /// permission. Returns nil when the rect is outside the visible web view.
    func snapshotImage(of rect: CGRect) async -> (image: CGImage, area: CGRect, scale: CGFloat)? {
        guard let window, window.isVisible else {
            return nil
        }

        let windowRect = window.convertFromScreen(rect.flipped)
        let viewRect = webView.convert(windowRect, from: nil).intersection(webView.bounds)
        guard !viewRect.isNull, viewRect.width >= 1, viewRect.height >= 1 else {
            return nil
        }

        let configuration = WKSnapshotConfiguration()
        configuration.rect = viewRect
        guard let image = try? await webView.takeSnapshot(configuration: configuration),
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else {
            return nil
        }

        let area = window.convertToScreen(webView.convert(viewRect, to: nil)).flipped
        let scale = CGFloat(cgImage.width) / area.width
        return (cgImage, area, scale)
    }

    func snapshot(of rect: CGRect, outline: CGRect?, maxSide: Double = 1600) async -> Data? {
        guard let snap = await snapshotImage(of: rect) else {
            return nil
        }
        let box = outline.map { $0.offsetBy(dx: -snap.area.minX, dy: -snap.area.minY) }
        return await Task.detached(priority: .userInitiated) {
            ScreenCapture.png(from: snap.image, outline: box, scale: snap.scale, maxSide: maxSide)
        }.value
    }

    func windowWillClose(_ notification: Notification) {
        cancelAnchorResolution()
        NSApp.titledWindowWillClose(window)
        // The tabs stay, but their pages stop: nothing plays or runs on.
        pages.park()
    }

    /// Whether the active tab has a page: none before the first, nor in a blank tab.
    var hasPage: Bool {
        pages.shown[tabs.active] != nil
    }

    /// The row of tabs, with what each shows.
    var tabItems: [TabStrip.Item] {
        tabs.ids.map { TabStrip.Item(id: $0, title: pages.title(of: $0)) }
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Tilde Browser"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        // An empty compact toolbar makes the title bar as high as the row of tabs that the
        // content draws there, so the traffic lights centre on the tabs.
        window.toolbar = NSToolbar(identifier: "TildeBrowser")
        window.toolbarStyle = .unifiedCompact
        window.isReleasedWhenClosed = false
        // It opens on the Space that the user is on, where the HUD is.
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.delegate = self
        // The content reads the title bar's height from the window.
        self.window = window
        window.contentView = NSHostingView(rootView: BrowserView(browser: self))
        // The frame the user last left wins, moved onto a screen if its display is gone and
        // below the HUD's home; the first time, the window has its default frame on the pointer's screen.
        let screens = NSScreen.screens.map(\.visibleFrame)
        Self.oldFrameNames.forEach(NSWindow.removeFrame(usingName:))
        if window.setFrameUsingName(Self.frameName) {
            window.setFrame(Self.belowHUD(Self.onScreen(window.frame, screens: screens), screens: screens), display: false)
        } else if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main {
            window.setFrame(Self.defaultFrame(in: screen.visibleFrame), display: false)
        }
        window.minSize = NSSize(width: BrowserMetrics.minWindowWidth, height: 400)
        window.setFrameAutosaveName(Self.frameName)
        return window
    }

    private static let frameName = "TildeBrowserBelowHUD"
    /// Frames saved before the window had its place below the HUD: removed from the settings.
    private static let oldFrameNames = ["TildeBrowser", "TildeBrowserWindow"]

    /// 95% of the width of a screen's visible area (at least the toolbar's width), centred,
    /// from below the HUD's home at the top to the same padding at the bottom as at the sides.
    nonisolated static func defaultFrame(in visible: CGRect) -> CGRect {
        let width = min(max((visible.width * 0.95).rounded(), BrowserMetrics.minWindowWidth), visible.width)
        let padding = ((visible.width - width) / 2).rounded()
        return CGRect(
            x: visible.minX + padding, y: visible.minY + padding, width: width,
            height: visible.height - padding - BrowserMetrics.hudRoom
        )
    }

    /// `frame` with its top below the HUD's home on its screen: a window that would be under
    /// the HUD gets lower at the top, and keeps its bottom.
    nonisolated static func belowHUD(_ frame: CGRect, screens: [CGRect]) -> CGRect {
        guard let screen = screens.first(where: { $0.contains(CGPoint(x: frame.midX, y: frame.midY)) }) else {
            return frame
        }
        let top = screen.maxY - BrowserMetrics.hudRoom
        guard frame.maxY > top else {
            return frame
        }
        let height = max(400, top - frame.minY)
        let y = max(screen.minY, min(frame.minY, top - height))
        return CGRect(x: frame.minX, y: y, width: frame.width, height: height)
    }

    /// `frame`, or, when it is not mostly on a screen, the same size moved and shrunk onto the
    /// screen nearest to it. All rectangles in AppKit screen coordinates.
    nonisolated static func onScreen(_ frame: CGRect, screens: [CGRect]) -> CGRect {
        func overlap(_ screen: CGRect) -> CGFloat {
            let shared = frame.intersection(screen)
            return shared.isNull ? 0 : shared.width * shared.height
        }
        if screens.contains(where: { overlap($0) >= frame.width * frame.height * 0.5 }) {
            return frame
        }
        func distance(_ screen: CGRect) -> CGFloat {
            hypot(screen.midX - frame.midX, screen.midY - frame.midY)
        }
        guard let screen = screens.max(by: { overlap($0) == overlap($1) ? distance($0) > distance($1) : overlap($0) < overlap($1) }) else {
            return frame
        }
        let width = min(frame.width, screen.width)
        let height = min(frame.height, screen.height)
        return CGRect(
            x: min(max(frame.minX, screen.minX), screen.maxX - width),
            y: min(max(frame.minY, screen.minY), screen.maxY - height),
            width: width, height: height
        )
    }

    private struct InspectedPayload: Decodable {
        let element: WebElement
        let inspection: Inspection

        init(from decoder: Decoder) throws {
            element = try WebElement(from: decoder)
            inspection = try Inspection(from: decoder)
        }
    }

    private struct Inspection: Decodable {
        struct Rect: Decodable {
            let x: Double
            let y: Double
            let width: Double
            let height: Double
        }

        let rect: Rect
        let color: String
        let font: String
        let scrollX: Double
        let scrollY: Double
    }
}

#if DEBUG
extension BrowserController {
    /// Sets the current page and the found anchors without loading anything, for snapshot
    /// tests. Debug builds only.
    func setStateForTesting(pageURL: String?, anchorRects: [UUID: CGRect], pageFrame: CGRect? = nil, showsNotes: Bool = true) {
        self.pageURL = pageURL
        self.anchorRects = anchorRects
        pageFrameForTesting = pageFrame
        self.showsNotes = showsNotes
    }
}
#endif

