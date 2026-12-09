import TildeCore
@testable import TildeUI
import AppKit
import Testing
import WebKit

/// The page that the rest of Tilde reads is the active tab's, in real web views: its address
/// and its notes change with the tab at once.
@MainActor
@Suite(.serialized, .tags(.webKit), .webKitRuns)
struct BrowserTabPagesTests {
    let browser = BrowserController()
    let id = UUID()

    private func load(_ page: String) async throws {
        let html = "<html><head><title>\(page)</title></head><body style=\"margin:0\"><p id=\"target\" style=\"margin:0;height:20px\">Text</p></body></html>"
        browser.webView.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
        browser.webView.loadHTMLString(html, baseURL: URL(string: "https://example.test/\(page)")!)
        try await until { !self.browser.webView.isLoading && self.browser.pageURL == "https://example.test/\(page)" }
    }

    @Test func thePageAndItsNotesAreTheActiveTabs() async throws {
        let first = browser.tabs.active
        try await load("a")
        browser.anchors = [id: PageAnchor(url: "https://example.test/a", selector: "#target", text: nil, documentRect: .zero)]
        try await until { self.browser.anchorRects[self.id] != nil }

        // A new tab is blank: no page, no address, and the note of the first page has no place.
        browser.newTab(nil)
        #expect(browser.tabs.ids.count == 2)
        #expect(browser.pageURL == nil)
        #expect(browser.address == "")
        #expect(!browser.hasPage)
        #expect(browser.anchorRects.isEmpty)

        try await load("b")
        #expect(browser.tabItems.map(\.title) == ["a", "b"])
        try await Task.sleep(for: .milliseconds(300))
        #expect(browser.anchorRects.isEmpty)

        // Back on the first tab, its page is the page at once, and its note is found again.
        browser.selectTab(first)
        #expect(browser.pageURL == "https://example.test/a")
        #expect(browser.address == "https://example.test/a")
        try await until { self.browser.anchorRects[self.id] != nil }

        // The closed tab's neighbour is the page.
        browser.closeTab(first)
        #expect(browser.tabs.ids.count == 1)
        #expect(browser.pageURL == "https://example.test/b")
    }
}
