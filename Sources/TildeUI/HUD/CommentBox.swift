import AppKit

/// The comment box of the session: what it is open on, its text, and its panel next to the
/// target. The session's flow says when it opens and closes.
@MainActor
final class CommentBox: ObservableObject {
    /// The new target that the box is open on, which is not yet a note; nil while it is closed.
    @Published private(set) var pending: Pending? {
        didSet {
            let isOpen = pending != nil
            if isOpen != (oldValue != nil) {
                onChange(isOpen)
            }
        }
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

    var text: String {
        get { draft.text }
        set { draft.text = newValue }
    }

    /// Where the open box's card is on screen; nil while it is closed.
    var frame: NSRect? {
        pending == nil ? nil : panel.window.frame.insetBy(dx: CommentView.shadowRoom, dy: CommentView.shadowRoom)
    }

    /// The box's window while it is open; nil while it is closed.
    var window: NSWindow? {
        pending == nil ? nil : panel.window
    }

    var hasText: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Opens the box, empty, on a new target.
    func open(_ pending: Pending) {
        self.pending = pending
        text = ""
        let place = Self.place(of: pending)
        panel.show(chip: pending.chip, near: place.marker, below: place.target)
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
        self.pending = pending
        let place = Self.place(of: pending)
        panel.follow(near: place.marker, below: place.target)
    }

    func focus() {
        panel.focus()
    }

    func close() {
        guard pending != nil else {
            return
        }
        pending = nil
        panel.close()
    }

    /// Whether an AppKit screen point is over the box.
    func contains(_ point: NSPoint) -> Bool {
        pending != nil && panel.window.isVisible && panel.window.frame.contains(point)
    }
}

#if DEBUG
extension CommentBox {
    /// Sets what the box is open on without opening its panel.
    func setStateForTesting(pending: Pending?) {
        self.pending = pending
    }
}
#endif
