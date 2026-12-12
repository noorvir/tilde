import TildeCore
import AppKit
import Combine
import WebKit

/// The web views of the browser's tabs. A tab gets its view when it first needs one: a web
/// view starts WebKit's processes, and Tilde mostly runs with its browser never opened.
/// All use the default persistent website data store, so logins survive restarts.
@MainActor
final class BrowserPages: NSObject, WKUIDelegate, WKNavigationDelegate {
    /// The page script of a tab said that its page navigated or needs a full anchor sync.
    var onChange: (BrowserTabs.ID) -> Void = { _ in }
    /// The page scrolled or mutated and pushed resolved anchor rects JSON directly.
    var onRects: (BrowserTabs.ID, String) -> Void = { _, _ in }
    /// The page scrolled with no anchor rect changes.
    var onScroll: (BrowserTabs.ID) -> Void = { _ in }
    /// A tab's title or address changed.
    var onTitleChange: () -> Void = {}
    /// A page asks for a tab right of its own, in front or behind it. Returns the view that
    /// `webView(for:configuration:)` made for the new tab.
    var onOpen: (_ opener: BrowserTabs.ID, _ configuration: WKWebViewConfiguration?, _ inFront: Bool) -> WKWebView? = { _, _, _ in nil }
    /// A page closed itself.
    var onClose: (BrowserTabs.ID) -> Void = { _ in }

    /// The page of a blank tab, and of every tab while the window is closed.
    static let blank = URL(string: "about:blank")!

    private struct Page {
        let webView: WKWebView
        let observation: AnyCancellable
    }

    /// What a tab showed when the window closed.
    private struct Parked {
        let url: URL
        let title: String?
    }

    private var pages: [BrowserTabs.ID: Page] = [:]
    private var parked: [BrowserTabs.ID: Parked] = [:]
    private lazy var configuration = makeConfiguration()

    /// The tab's web view, made now when the tab has none. `configuration`: the one WebKit
    /// gives for a page that another page opens.
    func webView(for id: BrowserTabs.ID, configuration: WKWebViewConfiguration? = nil) -> WKWebView {
        if let page = pages[id] {
            return page.webView
        }
        let webView = WKWebView(frame: .zero, configuration: configuration ?? self.configuration)
        webView.isInspectable = true
        webView.allowsBackForwardNavigationGestures = true
        webView.uiDelegate = self
        webView.navigationDelegate = self

        let titles = webView.publisher(for: \.title).map { _ in () }
        let addresses = webView.publisher(for: \.url).map { _ in () }
        let observation = titles.merge(with: addresses).sink { [weak self] in self?.onTitleChange() }
        pages[id] = Page(webView: webView, observation: observation)
        return webView
    }

    /// The page of each tab that shows one, without its fragment. A tab with no entry is blank.
    var shown: [BrowserTabs.ID: String] {
        var shown = pages.compactMapValues { page in
            page.webView.url == Self.blank ? nil : PageAnchor.pageURL(page.webView.url)
        }
        for (id, page) in parked {
            shown[id] = PageAnchor.pageURL(page.url)
        }
        return shown
    }

    /// What the tab shows in the row of tabs.
    func title(of id: BrowserTabs.ID) -> String {
        if let page = parked[id] {
            return BrowserTabs.title(of: page.title, url: page.url)
        }
        let webView = pages[id]?.webView
        return BrowserTabs.title(of: webView?.title, url: webView?.url)
    }

    /// The tab closed: its page goes, and nothing of it plays or runs on.
    func remove(_ id: BrowserTabs.ID) {
        parked[id] = nil
        guard let page = pages.removeValue(forKey: id) else {
            return
        }
        page.webView.pauseAllMediaPlayback()
        page.webView.stopLoading()
        page.webView.removeFromSuperview()
    }

    /// The window closed: every page stops, so nothing of it plays or runs on, and its tab
    /// keeps its address and title for when the window opens again.
    func park() {
        for (id, page) in pages {
            if let url = page.webView.url, url != Self.blank {
                parked[id] = Parked(url: url, title: page.webView.title)
            }
            page.webView.pauseAllMediaPlayback()
            page.webView.stopLoading()
            page.webView.uiDelegate = nil
            page.webView.navigationDelegate = nil
            page.webView.removeFromSuperview()
        }
        pages.removeAll()
    }

    /// The tab comes on screen: the page that it kept loads again.
    func unpark(_ id: BrowserTabs.ID) {
        if let page = parked.removeValue(forKey: id) {
            webView(for: id).load(URLRequest(url: page.url))
        }
    }

    /// The tab gets another page: the one that it kept is not loaded.
    func forgetParked(_ id: BrowserTabs.ID) {
        parked[id] = nil
    }

    private func id(of webView: WKWebView?) -> BrowserTabs.ID? {
        pages.first { $0.value.webView === webView }?.key
    }

    private func makeConfiguration() -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        configuration.userContentController.addUserScript(
            WKUserScript(source: pickerScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        )
        let messages = PageMessages()
        messages.onMessage = { [weak self] webView, body in
            guard let self, let id = self.id(of: webView) else {
                return
            }
            if body.hasPrefix("rects:") {
                self.onRects(id, String(body.dropFirst(6)))
            } else if body == "scroll" {
                self.onScroll(id)
            } else {
                self.onChange(id)
            }
        }
        configuration.userContentController.add(messages, name: "tilde")
        return configuration
    }

    // MARK: - Pages that open pages

    /// A link that asks for a new window (`target=_blank`, `window.open`) gets a tab in front.
    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard let opener = id(of: webView) else {
            return nil
        }
        return onOpen(opener, configuration, true)
    }

    func webViewDidClose(_ webView: WKWebView) {
        if let id = id(of: webView) {
            onClose(id)
        }
    }

    /// ⌘-click on a link opens it in a tab behind the page.
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        let isCommandClick = navigationAction.navigationType == .linkActivated && navigationAction.modifierFlags.contains(.command)
        guard isCommandClick, let opener = id(of: webView), let tab = onOpen(opener, nil, false) else {
            decisionHandler(.allow)
            return
        }
        tab.load(navigationAction.request)
        decisionHandler(.cancel)
    }
}

/// Receives the page script's "changed" messages. A separate object, because the user
/// content controller keeps its handlers strongly.
private final class PageMessages: NSObject, WKScriptMessageHandler {
    var onMessage: @MainActor (WKWebView?, String) -> Void = { _, _ in }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        let body = message.body as? String ?? "changed"
        MainActor.assumeIsolated {
            onMessage(message.webView, body)
        }
    }
}
