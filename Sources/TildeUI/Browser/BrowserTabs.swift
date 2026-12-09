import Foundation

/// The tabs of Tilde's browser: their order, the active one, and the rules that open, select
/// and close them. There is always one tab at least. It holds no page: a caller that needs a
/// rule about pages says which page each tab shows.
struct BrowserTabs: Equatable {
    typealias ID = UUID

    private(set) var ids: [ID]
    private(set) var active: ID

    init() {
        let first = ID()
        ids = [first]
        active = first
    }

    /// Opens a blank tab: at the end of the row, or right of `opener` for a page's link.
    /// It becomes the active tab unless `inFront` is false.
    @discardableResult
    mutating func open(after opener: ID? = nil, inFront: Bool = true) -> ID {
        let id = ID()
        if let opener, let index = ids.firstIndex(of: opener) {
            ids.insert(id, at: index + 1)
        } else {
            ids.append(id)
        }
        if inFront {
            active = id
        }
        return id
    }

    mutating func select(_ id: ID) {
        if ids.contains(id) {
            active = id
        }
    }

    /// ⌘1 to ⌘8 select that tab of the row, when there is one; ⌘9 selects the last.
    mutating func select(number: Int) {
        if number == 9, let last = ids.last {
            active = last
        } else if ids.indices.contains(number - 1) {
            active = ids[number - 1]
        }
    }

    /// Selects the next (1) or the previous (-1) tab, around the ends of the row.
    mutating func step(_ offset: Int) {
        guard let index = ids.firstIndex(of: active) else {
            return
        }
        active = ids[((index + offset) % ids.count + ids.count) % ids.count]
    }

    /// Closes a tab. After the active tab, the one on its right is active, or the one on its
    /// left when it was the last of the row. The only tab stays: its window closes instead.
    mutating func close(_ id: ID) {
        guard ids.count > 1, let index = ids.firstIndex(of: id) else {
            return
        }
        ids.remove(at: index)
        if active == id {
            active = ids[min(index, ids.count - 1)]
        }
    }

    /// The window closed: only the active tab is left.
    mutating func closeOthers() {
        ids = [active]
    }

    /// Selects the tab for a page that Tilde opens, and returns it: a tab that shows the page
    /// already, else a blank tab (the active one first), else a new tab. The user's pages stay.
    /// `pages`: the page of each tab that shows one; a tab without an entry is blank.
    mutating func show(page: String, pages: [ID: String]) -> ID {
        let shown = ids.first { pages[$0] == page }
        let blank = pages[active] == nil ? active : ids.first { pages[$0] == nil }
        if let id = shown ?? blank {
            active = id
            return id
        }
        return open()
    }

    /// What a tab shows in the row: the page's title, else its host, else "New Tab".
    static func title(of title: String?, url: URL?) -> String {
        if let title, !title.isEmpty {
            return title
        }
        if let host = url?.host(), !host.isEmpty {
            return host
        }
        return "New Tab"
    }
}
