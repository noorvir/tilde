import AppKit
import ApplicationServices
import TildeCore

/// An Accessibility element a note is on, in another app's window, so the note can follow it
/// when the content scrolls or the window moves.
struct TrackedElement: @unchecked Sendable {
    let element: AXUIElement
    let pid: pid_t
    let identity: ElementTracker.Identity
    /// Cached enclosing scroll areas and window so 5 Hz tracking avoids walking 40 ancestors each tick.
    var clipAncestors: [AXUIElement]? = nil
}

/// Where tracked elements are now: their frame clipped to the scroll areas around them, or
/// nil when they scrolled out of view or are gone. An element that the app made again (as
/// React apps do when they render) is found again by role and name, nearest to where it
/// was; with no match the note hides rather than show in the wrong place.
enum ElementTracker {
    struct Identity: Equatable, Sendable {
        let role: String
        /// Title, label, value or identifier, whichever the element had.
        let name: String?
        /// The first text inside an element with no name, which tells its content apart.
        var text: String? = nil
    }

    struct Candidate: Equatable {
        let role: String
        let name: String?
        let frame: CGRect
    }

    /// How much of an element must be in view for its note to show.
    static let visibleShare: CGFloat = 0.3

    /// Reads a tracked element's frame now; returns it with the element, which may be a new
    /// one found again. Call off the main thread: Accessibility waits for the other app.
    /// `isGone`: the element no longer exists, as opposed to being scrolled out of view.
    /// `searches`: an element that is gone is searched for in its app's windows.
    static func locate(_ tracked: TrackedElement, lastFrame: CGRect, findsAgain: Bool = false, searches: Bool = true) -> (frame: CGRect?, tracked: TrackedElement, isGone: Bool) {
        var tracked = tracked
        var attrs = liveAttributes(of: tracked.element)
        if findsAgain || (searches && attrs == nil), let found = refind(tracked, near: lastFrame) {
            tracked = TrackedElement(element: found, pid: tracked.pid, identity: tracked.identity)
            attrs = liveAttributes(of: tracked.element)
        }
        guard let attrs, let frame = AXUIElement.frame(from: attrs) else {
            return (nil, tracked, true)
        }
        // Lists reuse their rows: the same element with other text is other content.
        if showsOtherText(tracked, attrs: attrs) {
            return (nil, tracked, false)
        }
        let (clipRects, ancestors) = clipFrames(of: tracked)
        tracked.clipAncestors = ancestors
        return (visibleFrame(frame, clips: clipRects), tracked, false)
    }

    // MARK: - Rules

    /// The part of `frame` inside every clip, or nil when too little of it is.
    static func visibleFrame(_ frame: CGRect, clips: [CGRect]) -> CGRect? {
        var visible = frame
        for clip in clips {
            visible = visible.intersection(clip)
            if visible.isNull {
                return nil
            }
        }
        let area = frame.width * frame.height
        guard area > 0, visible.width * visible.height >= area * visibleShare else {
            return nil
        }
        return visible
    }

    /// The candidate with the same role and name nearest to where the element was. Without a
    /// name, only a candidate at almost the same place counts, as many unnamed elements share
    /// a role.
    static func bestMatch(_ candidates: [Candidate], for identity: Identity, near last: CGRect) -> Int? {
        let center = CGPoint(x: last.midX, y: last.midY)
        func distance(_ frame: CGRect) -> CGFloat {
            hypot(frame.midX - center.x, frame.midY - center.y)
        }
        let matches = candidates.indices.filter { index in
            let candidate = candidates[index]
            guard candidate.role == identity.role else {
                return false
            }
            if identity.name == nil {
                return candidate.name == nil && distance(candidate.frame) < 8 && abs(candidate.frame.width - last.width) < 8
            }
            return candidate.name == identity.name
        }
        return matches.min { distance(candidates[$0].frame) < distance(candidates[$1].frame) }
    }

    // MARK: - Accessibility

    private static let locateAttributes = [
        kAXPositionAttribute, kAXSizeAttribute, kAXParentAttribute,
        kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, "AXIdentifier",
    ]

    /// Reads an element's position, size, parent and name attributes in one IPC; returns nil if gone.
    private static func liveAttributes(of element: AXUIElement) -> [String: CFTypeRef]? {
        let attrs = element.attributes(locateAttributes)
        guard AXUIElement.frame(from: attrs) != nil, attrs[kAXParentAttribute] != nil else {
            return nil
        }
        return attrs
    }

    static func identity(of element: AXUIElement) -> Identity {
        let attrs = element.attributes([
            kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, "AXIdentifier",
        ])
        let role: String = attrs[kAXRoleAttribute].flatMap(AXUIElement.cast) ?? ""
        let label = name(from: attrs)
        return Identity(role: role, name: label, text: label == nil ? firstText(in: element) : nil)
    }

    /// Builds an Identity reusing already-fetched attribute values from a pick call.
    static func identity(of element: AXUIElement, role: String, name label: String?) -> Identity {
        Identity(role: role, name: label, text: label == nil ? firstText(in: element) : nil)
    }

    private static func name(from attrs: [String: CFTypeRef]) -> String? {
        for key in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, "AXIdentifier"] {
            if let text: String = attrs[key].flatMap(AXUIElement.cast) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return String(trimmed.prefix(120))
                }
            }
        }
        return nil
    }

    private static func name(of element: AXUIElement) -> String? {
        name(from: element.attributes([kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, "AXIdentifier"]))
    }

    /// First non-empty text inside an element, breadth first and shallow: distinguishes reused
    /// cells of a list without walking a whole page.
    private static func firstText(in root: AXUIElement) -> String? {
        var queue = [root]
        var head = 0
        var visited = 0
        while head < queue.count, visited < 12 {
            let element = queue[head]
            head += 1
            visited += 1
            let attrs = element.attributes([
                kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, "AXIdentifier", kAXChildrenAttribute,
            ])
            if let found = name(from: attrs) {
                return found
            }
            if let children: [AXUIElement] = attrs[kAXChildrenAttribute].flatMap(AXUIElement.cast) {
                queue.append(contentsOf: children)
            }
        }
        return nil
    }

    private static func showsOtherText(_ tracked: TrackedElement, attrs: [String: CFTypeRef]) -> Bool {
        if let expected = tracked.identity.name, let current = name(from: attrs), current != expected {
            return true
        }
        if let expected = tracked.identity.text, let current = firstText(in: tracked.element), current != expected {
            return true
        }
        return false
    }

    /// Frames of enclosing scroll areas and window, reusing cached ancestor elements when valid.
    private static func clipFrames(of tracked: TrackedElement) -> (frames: [CGRect], ancestors: [AXUIElement]) {
        if let cached = tracked.clipAncestors {
            var frames: [CGRect] = []
            frames.reserveCapacity(cached.count)
            var allValid = true
            for ancestor in cached {
                if let frame = ancestor.frame {
                    frames.append(frame)
                } else {
                    allValid = false
                    break
                }
            }
            if allValid {
                return (frames, cached)
            }
        }
        var frames: [CGRect] = []
        var ancestors: [AXUIElement] = []
        var current = tracked.element
        for _ in 0..<40 {
            guard let parent: AXUIElement = current.attribute(kAXParentAttribute) else {
                break
            }
            let attrs = parent.attributes([kAXRoleAttribute, kAXPositionAttribute, kAXSizeAttribute])
            let role: String? = attrs[kAXRoleAttribute].flatMap(AXUIElement.cast)
            if role == kAXScrollAreaRole || role == kAXWindowRole, let frame = AXUIElement.frame(from: attrs) {
                ancestors.append(parent)
                frames.append(frame)
            }
            if role == kAXWindowRole {
                break
            }
            current = parent
        }
        return (frames, ancestors)
    }

    /// Searches the app's windows, breadth first and within a budget, for the element again.
    private static func refind(_ tracked: TrackedElement, near last: CGRect) -> AXUIElement? {
        guard tracked.pid != ProcessInfo.processInfo.processIdentifier else {
            return nil
        }
        let app = AXUIElementCreateApplication(tracked.pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        let windows: [AXUIElement] = app.attribute(kAXWindowsAttribute) ?? []
        var queue = windows.filter { window in
            window.frame.map { $0.intersects(last) } ?? false
        }
        var head = 0
        var elements: [AXUIElement] = []
        var candidates: [Candidate] = []
        var visited = 0
        let deadline = Date().addingTimeInterval(0.15)
        while head < queue.count, visited < 4000 {
            if visited & 63 == 0, Date() > deadline {
                break
            }
            let element = queue[head]
            head += 1
            visited += 1
            let attrs = element.attributes([kAXRoleAttribute, kAXChildrenAttribute])
            let role: String? = attrs[kAXRoleAttribute].flatMap(AXUIElement.cast)
            if role == tracked.identity.role, let frame = element.frame {
                elements.append(element)
                candidates.append(Candidate(role: role ?? "", name: name(of: element), frame: frame))
            }
            if let children: [AXUIElement] = attrs[kAXChildrenAttribute].flatMap(AXUIElement.cast) {
                queue.append(contentsOf: children)
            }
        }
        return bestMatch(candidates, for: tracked.identity, near: last).map { elements[$0] }
    }
}
