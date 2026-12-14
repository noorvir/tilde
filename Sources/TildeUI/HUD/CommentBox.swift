import AppKit

/// The comment box of the session: what it is open on (a new note or a wireframe component's
/// comment), its text, and its panel next to the target. The session's flow says when it opens
/// and closes.
@MainActor
final class CommentBox: ObservableObject {
    /// A wireframe component whose comment is being edited in the native comment panel.
    struct WireframeComponent {
        let group: String
        let chip: String
        let existingComment: String
        let rect: CGRect
    }

    /// What the comment box is open on: either a new note target or an individual wireframe component.
    enum Target {
        case note(Pending)
        case wireframeComponent(WireframeComponent)
    }

    /// What the box is currently open on; nil while closed.
    @Published private(set) var target: Target? {
        didSet {
            let wasOpen = oldValue != nil
            if isOpen != wasOpen {
                onChange(isOpen)
            }
        }
    }
    /// The new target that the box is open on, which is not yet a note; nil while closed or
    /// editing a wireframe component's comment.
    var pending: Pending? {
        if case .note(let pending) = target {
            return pending
        }
        return nil
    }
    /// The wireframe component whose comment is open; nil while closed or commenting on a new note.
    var wireframeComponent: WireframeComponent? {
        if case .wireframeComponent(let component) = target {
            return component
        }
        return nil
    }
    /// The comment's text. Apart from the rest of the state: typing must not redraw the HUD
    /// and the overlay.
    let draft = CommentDraft()
    /// The box opened or closed.
    var onChange: (_ isOpen: Bool) -> Void = { _ in }

    private let makePanel: () -> CommentPanel
    private lazy var panel = makePanel()

    init(makePanel: @escaping () -> CommentPanel) {
        self.makePanel = makePanel
    }

    var isOpen: Bool {
        target != nil
    }

    var text: String {
        get { draft.text }
        set { draft.text = newValue }
    }

    var hasText: Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch target {
        case .note:
            return !trimmed.isEmpty
        case .wireframeComponent(let component):
            return trimmed != component.existingComment.trimmingCharacters(in: .whitespacesAndNewlines)
        case nil:
            return false
        }
    }

    /// Opens the box, empty, on a new target.
    func open(_ pending: Pending) {
        target = .note(pending)
        text = ""
        let place = Self.place(of: pending)
        panel.show(chip: pending.chip, near: place.marker, below: place.target)
    }

    /// Opens the same native comment box on a wireframe component, prefilled with its comment.
    func open(_ component: WireframeComponent) {
        target = .wireframeComponent(component)
        text = component.existingComment
        let marker = CGPoint(x: component.rect.maxX, y: component.rect.minY)
        panel.show(chip: component.chip, near: marker, below: component.rect)
    }

    /// A drawing's box is at the top right of its shapes; another's at its label.
    private static func place(of pending: Pending) -> (marker: CGPoint, target: CGRect) {
        guard let bounds = pending.drawingBounds else {
            return (pending.marker, pending.frame)
        }
        return (CGPoint(x: bounds.maxX, y: bounds.minY), bounds)
    }

    /// The new target is somewhere else, as when its shape changed: the box goes along.
    func follow(_ pending: Pending) {
        target = .note(pending)
        let place = Self.place(of: pending)
        panel.follow(near: place.marker, below: place.target)
    }

    func focus() {
        panel.focus()
    }

    func close() {
        guard isOpen else {
            return
        }
        draft.text = ""
        target = nil
        panel.close()
    }

    /// Whether an AppKit screen point is over the visible card (excluding shadow padding).
    func contains(_ point: NSPoint) -> Bool {
        guard isOpen, panel.window.isVisible else {
            return false
        }
        if let chrome = panel.window as? TildeChromeWindow {
            return chrome.containsChrome(point)
        }
        return panel.window.frame.contains(point)
    }
}

#if DEBUG
extension CommentBox {
    /// Sets what the box is open on without opening its panel.
    func setStateForTesting(pending: Pending?) {
        target = pending.map(Target.note)
    }
}
#endif
