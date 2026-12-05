import Foundation

/// Where an annotation sits on a web page, so the browser can find it again after the page
/// scrolls, changes or is visited again.
public struct PageAnchor: Equatable, Sendable, Codable {
    /// The page, without its fragment.
    public let url: String
    /// The element's CSS selector; nil for a dragged region.
    public let selector: String?
    /// The start of the element's text, to find it when the selector no longer matches.
    public let text: String?
    /// The element or region in document coordinates (CSS pixels from the top of the page).
    public let documentRect: CGRect
    /// The panel a dragged region scrolls with when that is not the whole page, and how far
    /// the panel was scrolled when the region was made.
    public var scroller: String?
    public var scrollerOffset: CGPoint?

    public init(url: String, selector: String?, text: String?, documentRect: CGRect, scroller: String? = nil, scrollerOffset: CGPoint? = nil) {
        self.url = url
        self.selector = selector
        self.text = text
        self.documentRect = documentRect
        self.scroller = scroller
        self.scrollerOffset = scrollerOffset
    }

    public var isRegion: Bool {
        selector == nil
    }

    /// The URL without its fragment, so in-page links stay on the same page.
    public static func pageURL(_ url: URL?) -> String? {
        guard let url, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        components.fragment = nil
        return components.string
    }

    /// The path the panel shows for a page, such as "/docs/setup".
    public static func shortName(of url: String) -> String {
        guard let components = URLComponents(string: url) else {
            return url
        }
        let path = components.path.isEmpty ? "/" : components.path
        return components.query.map { "\(path)?\($0)" } ?? path
    }
}
