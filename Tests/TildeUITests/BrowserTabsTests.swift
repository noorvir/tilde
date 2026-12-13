import TildeCore
@testable import TildeUI
import Foundation
import Testing

/// The rules of the browser's tabs: which tab is active after a tab opens or closes, the
/// keys that select a tab, and the tab that a page from an agent gets.
struct BrowserTabsTests {
    /// Three tabs; the first is active.
    private func threeTabs() -> BrowserTabs {
        var tabs = BrowserTabs()
        let first = tabs.active
        tabs.open()
        tabs.open()
        tabs.select(first)
        return tabs
    }

    @Test func aNewTabOpensAtTheEndAndIsActive() {
        var tabs = BrowserTabs()
        let first = tabs.active
        let second = tabs.open()

        #expect(tabs.ids == [first, second])
        #expect(tabs.active == second)
    }

    @Test func aLinksTabOpensRightOfItsPageAndATabBehindLeavesThePageActive() {
        var tabs = threeTabs()
        let first = tabs.active
        let behind = tabs.open(after: first, inFront: false)

        #expect(tabs.ids[1] == behind)
        #expect(tabs.active == first)

        let inFront = tabs.open(after: first)
        #expect(tabs.ids[1] == inFront)
        #expect(tabs.active == inFront)
    }

    @Test func closingTheActiveTabSelectsTheOneOnItsRightOrElseOnItsLeft() {
        var tabs = threeTabs()
        let ids = tabs.ids

        tabs.close(ids[0])
        #expect(tabs.ids == [ids[1], ids[2]])
        #expect(tabs.active == ids[1])

        tabs.select(ids[2])
        tabs.close(ids[2])
        #expect(tabs.active == ids[1])
    }

    @Test func closingAnotherTabKeepsTheActiveTab() {
        var tabs = threeTabs()
        let ids = tabs.ids
        tabs.close(ids[1])

        #expect(tabs.ids == [ids[0], ids[2]])
        #expect(tabs.active == ids[0])
    }

    @Test func theOnlyTabStays() {
        var tabs = BrowserTabs()
        let only = tabs.active
        tabs.close(only)
        #expect(tabs.ids == [only])
    }

    @Test func theNextAndThePreviousTabGoAroundTheEnds() {
        var tabs = threeTabs()
        let ids = tabs.ids

        tabs.step(-1)
        #expect(tabs.active == ids[2])
        tabs.step(1)
        #expect(tabs.active == ids[0])
        tabs.step(1)
        #expect(tabs.active == ids[1])
    }

    @Test func aDigitSelectsThatTabAndNineTheLast() {
        var tabs = threeTabs()
        let ids = tabs.ids

        tabs.select(number: 2)
        #expect(tabs.active == ids[1])
        // No fifth tab: nothing changes.
        tabs.select(number: 5)
        #expect(tabs.active == ids[1])
        tabs.select(number: 9)
        #expect(tabs.active == ids[2])
    }

    @Test func anAgentsPageOpensInANewTabAndTheUsersPageStays() {
        var tabs = BrowserTabs()
        let users = tabs.active
        let agents = tabs.show(page: "https://example.test/agent", pages: [users: "https://example.test/user"])

        #expect(tabs.ids == [users, agents])
        #expect(tabs.active == agents)
    }

    @Test func anAgentsPageUsesABlankTabTheActiveOneFirst() {
        var tabs = threeTabs()
        let ids = tabs.ids
        // The second and the third tab are blank; the third is active.
        tabs.select(ids[2])
        #expect(tabs.show(page: "https://example.test/agent", pages: [ids[0]: "https://example.test/user"]) == ids[2])
        #expect(tabs.ids == ids)

        // Only the second is blank, and the first is active.
        tabs.select(ids[0])
        let pages = [ids[0]: "https://example.test/user", ids[2]: "https://example.test/agent"]
        #expect(tabs.show(page: "https://example.test/other", pages: pages) == ids[1])
        #expect(tabs.active == ids[1])
    }

    @Test func aPageThatATabShowsAlreadySelectsThatTab() {
        var tabs = threeTabs()
        let ids = tabs.ids
        let shown = tabs.show(page: "https://example.test/agent", pages: [ids[0]: "https://example.test/user", ids[2]: "https://example.test/agent"])

        #expect(shown == ids[2])
        #expect(tabs.active == ids[2])
        #expect(tabs.ids == ids)
    }

    @Test func aTabShowsItsPagesTitleOrElseItsHostOrElseNewTab() {
        let url = URL(string: "https://example.test/docs")
        #expect(BrowserTabs.title(of: "Docs", url: url) == "Docs")
        #expect(BrowserTabs.title(of: "", url: url) == "example.test")
        #expect(BrowserTabs.title(of: nil, url: URL(string: "about:blank")) == "New Tab")
        #expect(BrowserTabs.title(of: nil, url: nil) == "New Tab")
    }
}

@MainActor
struct NotesPanelTests {
    @Test func notesOutsideTheBrowserAreOmittedAndSessionNumbersStay() {
        let empty = Task { Captures(image: nil, contextImage: nil) }
        let appNote = Draft(
            annotation: Annotation(comment: "hi", target: .region, frame: .zero, image: nil, contextImage: nil),
            marker: .zero, chip: "Group", capture: empty, anchor: nil
        )
        let webNote = Draft(
            annotation: Annotation(comment: "fix", target: .region, frame: .zero, image: nil, contextImage: nil),
            marker: .zero, chip: "button", capture: empty,
            anchor: PageAnchor(url: "https://example.test/docs", selector: "button", text: "Save", documentRect: .zero)
        )

        let groups = NotesPanel.groups([appNote, webNote])
        #expect(groups.count == 1)
        #expect(groups[0].page == "https://example.test/docs")
        #expect(groups[0].notes.count == 1)
        #expect(groups[0].notes[0].number == 2)
        #expect(groups[0].notes[0].draft.id == webNote.id)
    }
}
