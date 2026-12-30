import AppKit
import SwiftUI
import os

/// The comment box that opens next to a new or edited annotation.
/// Mutable state shared with the reused comment panel hosting view across opens.
@MainActor
private final class CommentPanelState: ObservableObject {
    @Published var chip = ""
    @Published var editorHeight: CGFloat = CommentEditor.height(of: "")
    @Published var isEmpty = true
    weak var textView: FocusedTextView?
}

@MainActor
final class CommentPanel {
    let window: NSPanel
    private let controller: AnnotationController
    private let state = CommentPanelState()
    private var hosting: NSHostingView<AnyView>?
    private var cachedEmptySize: CGSize?

    init(controller: AnnotationController) {
        self.controller = controller
        window = CommentCardPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        window.animationBehavior = .none
        window.configureBorderlessChrome(level: .screenSaver, collectionBehavior: [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle])
    }

    /// Shows the box to the right of `marker`, or below `target` when there is no room on the
    /// right, kept inside the screen. Both are in Quartz coordinates.
    func show(chip: String, near marker: CGPoint, below target: CGRect) {
        let text = controller.commentBox.text
        if state.chip != chip {
            state.chip = chip
        }
        if state.isEmpty != text.isEmpty {
            state.isEmpty = text.isEmpty
        }
        if let textView = state.textView {
            if !textView.string.isEmpty || !text.isEmpty {
                textView.string = text
            }
            textView.undoManager?.removeAllActions()
        }
        let editorHeight = CommentEditor.height(of: text)
        if state.editorHeight != editorHeight {
            state.editorHeight = editorHeight
        }

        let isFirstAttach = self.hosting == nil
        let hosting: NSHostingView<AnyView>
        if let existing = self.hosting {
            hosting = existing
        } else {
            // At the top of the window: when the window has grown and the content not yet, the
            // content stays where it is. Centred, it would jump up for one frame.
            let view = CommentPanelHostView(controller: controller, state: state) { [weak self] change in
                self?.grow(by: change)
            }
            let created = NSHostingView(rootView: AnyView(view.frame(maxHeight: .infinity, alignment: .top)))
            self.hosting = created
            hosting = created
        }
        let size: CGSize
        if text.isEmpty, controller.confirmation != .discardComment, let cachedEmptySize {
            size = cachedEmptySize
        } else {
            let measured = hosting.fittingSize
            if text.isEmpty, controller.confirmation != .discardComment {
                cachedEmptySize = measured
            }
            size = measured
        }
        let origin = Self.origin(size: size, near: marker, below: target)

        window.setFrame(NSRect(origin: origin, size: size), display: false)
        window.makeKeyAndOrderFront(nil)
        if isFirstAttach || window.contentView !== hosting {
            // Attach once the panel is key so FocusedTextView takes focus on appear.
            window.contentView = hosting
        } else if let textView = state.textView {
            window.makeFirstResponder(textView)
        }
    }

    /// The open comment goes along with its target, and has the keyboard.
    func follow(near marker: CGPoint, below target: CGRect) {
        window.setFrameOrigin(Self.origin(size: window.frame.size, near: marker, below: target))
        focus()
    }

    func focus() {
        window.makeKey()
    }

    private static func origin(size: CGSize, near marker: CGPoint, below target: CGRect) -> NSPoint {
        let anchor = marker.flipped
        let screen = NSScreen.screens.first { $0.frame.contains(anchor) } ?? NSScreen.screens[0]
        let visible = screen.visibleFrame

        let shadow = CommentView.shadowRoom
        var origin = NSPoint(x: anchor.x + 20 - shadow, y: anchor.y - size.height + 12 + shadow)
        if origin.x + size.width - shadow > visible.maxX {
            let bottom = target.flipped.minY
            origin = NSPoint(x: anchor.x - size.width + shadow, y: bottom - size.height - 6 + shadow)
        }
        origin.x = min(max(origin.x, visible.minX), visible.maxX - size.width)
        origin.y = min(max(origin.y, visible.minY), visible.maxY - size.height)
        return origin
    }

    /// Grows downward, keeping the top edge in place, and upward only when the screen ends.
    /// It runs before the content changes, so the content never has less room than it needs:
    /// it would be cut off at the top until the window caught up.
    private func grow(by change: CGFloat) {
        var frame = window.frame
        frame.size.height += change
        frame.origin.y -= change
        if let visible = (window.screen ?? NSScreen.main)?.visibleFrame, frame.minY < visible.minY {
            frame.origin.y = min(visible.minY, visible.maxY - frame.height)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        window.setFrame(frame, display: false, animate: false)
        CATransaction.commit()
    }

    func close() {
        window.makeFirstResponder(nil)
        window.orderOut(nil)
        state.textView?.string = ""
        state.textView?.undoManager?.removeAllActions()
    }
}

private final class CommentCardPanel: FloatingPanel, TildeChromeWindow {
    func containsChrome(_ point: NSPoint) -> Bool {
        frame.insetBy(dx: CommentView.shadowRoom, dy: CommentView.shadowRoom).contains(point)
    }
}

/// The text of the comment being written. Not published: typing changes nothing else on screen.
@MainActor
final class CommentDraft {
    var text = "" {
        didSet {
            if text != oldValue {
                onChange()
            }
        }
    }
    /// The text changed, such as on a key.
    var onChange: () -> Void = {}
}

/// The comment's text, in a plain text view: a key changes the text and nothing else, and the
/// box changes size only when the number of lines does.
private struct CommentEditor: NSViewRepresentable {
    static let font = NSFont.systemFont(ofSize: 14)
    /// Grows with the text up to about 400 pt, then scrolls.
    static let maxHeight: CGFloat = 400

    let draft: CommentDraft
    @Binding var height: CGFloat
    @Binding var isEmpty: Bool
    var onMakeTextView: (FocusedTextView) -> Void = { _ in }
    let onHeightChange: (CGFloat) -> Void
    let onSubmit: () -> Void
    let onCancel: () -> Void
    let onClick: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder
        let text = FocusedTextView(frame: .zero)
        text.isRichText = false
        text.allowsUndo = true
        text.drawsBackground = false
        text.font = Self.font
        text.textColor = .white
        text.insertionPointColor = .controlAccentColor
        text.textContainerInset = .zero
        text.textContainer?.lineFragmentPadding = 0
        text.textContainer?.widthTracksTextView = true
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = .width
        text.isAutomaticQuoteSubstitutionEnabled = false
        text.isAutomaticDashSubstitutionEnabled = false
        text.string = draft.text
        text.delegate = context.coordinator
        text.onClick = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onClick()
        }
        scroll.documentView = text
        onMakeTextView(text)
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        context.coordinator.parent = self
    }

    /// The width of the text in the box, which never changes.
    static let width: CGFloat = 320 - 28 - 26 - 8

    private static let emptyHeight: CGFloat = measureHeight(of: "")

    /// The height of a text in the box, measured apart from the view on screen.
    static func height(of text: String) -> CGFloat {
        if text.isEmpty {
            return emptyHeight
        }
        return measureHeight(of: text)
    }

    private static func measureHeight(of text: String) -> CGFloat {
        let storage = NSTextStorage(string: text.isEmpty ? " " : text, attributes: [.font: font])
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        return measuredHeight(manager: manager, container: container, text: text)
    }

    static func measuredHeight(manager: NSLayoutManager, container: NSTextContainer, text: String) -> CGFloat {
        manager.ensureLayout(for: container)
        let line = ceil(manager.defaultLineHeight(for: font))
        var used = manager.usedRect(for: container).height
        if text.hasSuffix("\n") {
            used = max(used, manager.extraLineFragmentRect.maxY)
        }
        return min(max(line, ceil(used)), maxHeight)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: CommentEditor
        private let log = Logger(subsystem: "dev.tilde.app", category: "typing")

        init(_ parent: CommentEditor) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let text = notification.object as? NSTextView else {
                return
            }
            parent.draft.text = text.string
            if parent.isEmpty != text.string.isEmpty {
                parent.isEmpty = text.string.isEmpty
            }
            updateHeight(of: text)
            if let event = NSApp.currentEvent, event.type == .keyDown {
                let took = ProcessInfo.processInfo.systemUptime - event.timestamp
                if took > 0.016 {
                    log.notice("key took \(Int(took * 1000), privacy: .public) ms")
                }
            }
        }

        func updateHeight(of text: NSTextView) {
            let height: CGFloat
            if let manager = text.layoutManager, let container = text.textContainer {
                height = CommentEditor.measuredHeight(manager: manager, container: container, text: text.string)
            } else {
                height = CommentEditor.height(of: text.string)
            }
            if parent.height != height {
                parent.onHeightChange(height - parent.height)
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    parent.height = height
                }
            }
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                parent.onSubmit()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onCancel()
                return true
            default:
                return false
            }
        }
    }
}

private final class FocusedTextView: NSTextView {
    var onClick: () -> Void = {}

    // A click back in the box counts also when another app has the keyboard.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        onClick()
        super.mouseDown(with: event)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }
}

/// Reusable wrapper hosted inside `CommentPanel` so `NSHostingView` and `NSTextView` persist across opens.
private struct CommentPanelHostView: View {
    @ObservedObject var controller: AnnotationController
    @ObservedObject var state: CommentPanelState
    let onHeightChange: (CGFloat) -> Void

    var body: some View {
        CommentViewContent(
            controller: controller,
            commentBox: controller.commentBox,
            chip: state.chip,
            editorHeight: $state.editorHeight,
            isEmpty: $state.isEmpty,
            onMakeTextView: { state.textView = $0 },
            onHeightChange: onHeightChange
        )
    }
}

struct CommentView: View {
    /// Clear room around the card for its shadow (`radius: 14, y: 4`).
    static let shadowRoom: CGFloat = 32

    /// The flow, for the question on the box and whether notes can change.
    @ObservedObject var controller: AnnotationController
    @ObservedObject private var commentBox: CommentBox
    let chip: String
    /// Called with the change in height just before the box changes size.
    let onHeightChange: (CGFloat) -> Void
    @State private var editorHeight: CGFloat
    @State private var isEmpty: Bool

    init(controller: AnnotationController, chip: String, onHeightChange: @escaping (CGFloat) -> Void = { _ in }) {
        self.controller = controller
        commentBox = controller.commentBox
        self.chip = chip
        self.onHeightChange = onHeightChange
        // The right size from the start, so that nothing has to correct it after the first layout.
        _editorHeight = State(initialValue: CommentEditor.height(of: controller.commentBox.text))
        _isEmpty = State(initialValue: controller.commentBox.text.isEmpty)
    }

    var body: some View {
        CommentViewContent(
            controller: controller,
            commentBox: commentBox,
            chip: chip,
            editorHeight: $editorHeight,
            isEmpty: $isEmpty,
            onMakeTextView: { _ in },
            onHeightChange: onHeightChange
        )
    }
}

private struct CommentViewContent: View {
    @ObservedObject var controller: AnnotationController
    @ObservedObject var commentBox: CommentBox
    let chip: String
    @Binding var editorHeight: CGFloat
    @Binding var isEmpty: Bool
    let onMakeTextView: (FocusedTextView) -> Void
    let onHeightChange: (CGFloat) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Text(chip)
                    .font(.system(size: 11, design: chip == "Region" ? .default : .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.white.opacity(0.08)))
                Spacer()
            }

            HStack(alignment: .bottom, spacing: 8) {
                CommentEditor(
                    draft: commentBox.draft, height: $editorHeight, isEmpty: $isEmpty,
                    onMakeTextView: onMakeTextView, onHeightChange: onHeightChange
                ) {
                    controller.dispatch(.submitComment)
                } onCancel: {
                    controller.escapePressed()
                } onClick: {
                    // A click back in the box answers the question: keep writing.
                    if isAskingToDiscard {
                        controller.dispatch(.dismissConfirmation)
                    }
                }
                .frame(height: editorHeight)
                .overlay(alignment: .topLeading) {
                    if isEmpty {
                        Text("Add a comment")
                            .font(.system(size: 14))
                            .foregroundStyle(.tertiary)
                            .allowsHitTesting(false)
                    }
                }
                .padding(.vertical, 3)

                Button {
                    controller.dispatch(.submitComment)
                } label: {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(Color.tildeBlue))
                }
                .buttonStyle(.plain)
                .help("Add  ↩")
            }

            if isAskingToDiscard {
                discardQuestion
            } else {
                HStack(spacing: 12) {
                    hint("↩", "add")
                    hint("⌘↩", "send")
                    hint("esc", "cancel")
                }
            }
        }
        .background {
            Button("Send") { controller.dispatch(.send) }
                .keyboardShortcut(.return, modifiers: .command)
                .opacity(0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(width: 320)
        .hudCard()
        .padding(CommentView.shadowRoom)
        .environment(\.colorScheme, .dark)
        .onExitCommand { controller.escapePressed() }
    }

    private var isAskingToDiscard: Bool {
        controller.confirmation == .discardComment
    }

    /// In the size of the row of hints, so that the box does not move.
    private var discardQuestion: some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.red)
            Text("Discard comment?")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.white)
            Spacer(minLength: 4)
            // The answers as the pill's questions show them: the label, then its key.
            Button {
                controller.dispatch(.dismissConfirmation)
            } label: {
                answer("Cancel", key: "esc", color: .white.opacity(0.9))
            }
            .buttonStyle(.plain)
            Button {
                controller.dispatch(.confirm)
            } label: {
                answer("Discard", key: "↩", color: .red)
            }
            .buttonStyle(.plain)
        }
    }

    private func hint(_ key: String, _ label: String) -> some View {
        HStack(spacing: 4) {
            keyCap(key)
            Text(label)
                .font(.system(size: 10.5))
        }
        .foregroundStyle(.secondary)
    }

    private func answer(_ label: String, key: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.system(size: 10.5, weight: .semibold))
            keyCap(key)
        }
        .foregroundStyle(color)
    }

    private func keyCap(_ key: String) -> some View {
        Text(key)
            .font(.system(size: 10, weight: .semibold, design: .rounded))
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.1)))
    }
}
