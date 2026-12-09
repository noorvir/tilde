@testable import TildeUI
import AppKit
import Testing

/// The main menu gives Tilde's browser the usual shortcuts.
@MainActor
struct MainMenuTests {
    @Test func browserAndEditingShortcutsAreInTheMenu() throws {
        let browser = BrowserController()
        let menu = MainMenu.make(browser: browser, settings: SettingsWindow(model: try Fixtures.settingsModel(page: .home)))
        let items = menu.items.flatMap { $0.submenu?.items ?? [] }
        func item(_ key: String) -> NSMenuItem? {
            items.first { $0.keyEquivalent == key && $0.keyEquivalentModifierMask == .command }
        }

        #expect(item("a")?.action == #selector(NSText.selectAll(_:)))
        #expect(item("c")?.action == #selector(NSText.copy(_:)))
        #expect(item("[")?.action == #selector(BrowserController.goBack(_:)))
        #expect(item("]")?.action == #selector(BrowserController.goForward(_:)))
        #expect(item("l")?.action == #selector(BrowserController.openLocation(_:)))
        #expect(item("r")?.target === browser)

        // Without the browser in front, its commands are off.
        #expect(browser.validateMenuItem(try #require(item("r"))) == false)
    }

    @Test func theTabShortcutsAreInTheMenu() throws {
        let browser = BrowserController()
        let menu = MainMenu.make(browser: browser, settings: SettingsWindow(model: try Fixtures.settingsModel(page: .home)))
        let items = menu.items.flatMap { $0.submenu?.items ?? [] }
        func action(_ key: String, _ modifiers: NSEvent.ModifierFlags = .command) -> Selector? {
            items.first { $0.keyEquivalent == key && $0.keyEquivalentModifierMask == modifiers && $0.target === browser }?.action
        }

        #expect(action("t") == #selector(BrowserController.newTab(_:)))
        #expect(action("w") == #selector(BrowserController.closeTabOrWindow(_:)))
        #expect(action("\t", .control) == #selector(BrowserController.selectNextTab(_:)))
        #expect(action("\u{19}", [.control, .shift]) == #selector(BrowserController.selectPreviousTab(_:)))
        #expect(action("}") == #selector(BrowserController.selectNextTab(_:)))
        #expect(action("{") == #selector(BrowserController.selectPreviousTab(_:)))
        for number in 1...9 {
            let item = try #require(items.first { $0.keyEquivalent == "\(number)" && $0.keyEquivalentModifierMask == .command })
            #expect(item.action == #selector(BrowserController.selectTabNumber(_:)))
            #expect(item.tag == number)
            // The digits have no row in the menu, and still work.
            #expect(item.isHidden && item.allowsKeyEquivalentWhenHidden)
        }

        // New Tab is the browser's; ⌘W also closes the window in front when that is another.
        #expect(browser.validateMenuItem(try #require(items.first { $0.keyEquivalent == "t" })) == false)
        let close = try #require(items.first { $0.keyEquivalent == "w" })
        _ = browser.validateMenuItem(close)
        #expect(close.title == "Close")
    }
}
