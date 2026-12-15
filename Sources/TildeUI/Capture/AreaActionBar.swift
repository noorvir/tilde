import AppKit
import SwiftUI

/// Stable callback holder so `AreaActionBar` never replaces its root view mid-drag.
@MainActor
final class AreaActionBarCallbacks {
    var onRecord: () -> Void = {}
    var onCancel: () -> Void = {}
    var onTogglePause: () -> Void = {}
    var onStop: () -> Void = {}
    var onDragChanged: () -> Void = {}
    var onDragEnded: () -> Void = {}
    var isDragging: () -> Bool = { false }
    var onRecordFrameChanged: (CGRect) -> Void = { _ in }
}

/// Separate floating panel for the compact area action pill so it remains clickable even while
/// the full-screen dimmed cutout panels pass clicks through. Uses `PointerPassThrough` so
/// transparent shadow padding never blocks clicks or resize handles behind it.
@MainActor
final class AreaActionBarPanel: FloatingPanel, TildeChromeWindow {
    static let level = NSWindow.Level(rawValue: OverlayWindow.overlayLevel.rawValue + 1)

    let callbacks = AreaActionBarCallbacks()
    private let hosting: AreaActionBarHostingView
    private let passThrough = PointerPassThrough()
    private var currentMode: AreaActionBar.Mode?
    private var cachedSize: CGSize = .zero
    private var recordButtonContentRect: CGRect = .zero

    init() {
        hosting = AreaActionBarHostingView(rootView: AreaActionBar(mode: .adjustable, callbacks: callbacks))
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        configureBorderlessChrome(level: Self.level, collectionBehavior: NSPanel.chromeCollectionBehavior)
        acceptsMouseMovedEvents = true
        ignoresMouseEvents = false
        contentView = hosting
        callbacks.onRecordFrameChanged = { [weak self] rect in
            self?.recordButtonContentRect = rect
        }
        passThrough.window = self
        passThrough.takesPointerSync = { [weak self] point in
            guard let self else { return false }
            return self.callbacks.isDragging() || self.containsChrome(point.flipped)
        }
    }

    override var canBecomeKey: Bool { false }

    override func orderFrontRegardless() {
        super.orderFrontRegardless()
        passThrough.isActive = true
    }

    override func orderOut(_ sender: Any?) {
        passThrough.isActive = false
        super.orderOut(sender)
    }

    override func close() {
        passThrough.isActive = false
        super.close()
    }

    func setMode(_ mode: AreaActionBar.Mode) -> CGSize {
        if currentMode != mode || cachedSize == .zero {
            currentMode = mode
            hosting.rootView = AreaActionBar(mode: mode, callbacks: callbacks)
            hosting.layoutSubtreeIfNeeded()
            cachedSize = hosting.fittingSize
        }
        return cachedSize
    }

    func syncPassThrough() {
        passThrough.update()
    }

    func containsChrome(_ point: NSPoint) -> Bool {
        isVisible && frame.insetBy(dx: AreaActionBar.shadowInset, dy: AreaActionBar.shadowInset).contains(point)
    }

    /// Screen point for an onboarding pulse dot over the floating pill's Record button, when visible.
    var recordPulsePoint: NSPoint? {
        guard isVisible, currentMode == .adjustable, recordButtonContentRect.width > 0 else {
            return nil
        }
        let rect = HUDPanel.screenRect(ofContent: recordButtonContentRect, inWindow: frame)
        return NSPoint(x: rect.maxX - 6, y: rect.maxY - 6)
    }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

private final class AreaActionBarHostingView: NSHostingView<AreaActionBar> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.insetBy(dx: AreaActionBar.shadowInset, dy: AreaActionBar.shadowInset).contains(local) else {
            return nil
        }
        return super.hitTest(point)
    }
}

/// Compact floating pill above a selected area: draggable move grip + Record + Cancel when
/// adjustable, and Pause/Resume + Stop while recording.
struct AreaActionBar: View {
    enum Mode: Equatable {
        case adjustable
        case starting
        case recording
        case paused
        case finishing
    }

    static let shadowInset: CGFloat = 12

    let mode: Mode
    let callbacks: AreaActionBarCallbacks

    var body: some View {
        let size = HUDAccessory.size
        HStack(spacing: size.scaled(6)) {
            switch mode {
            case .adjustable:
                AreaMoveGrip()
                AreaPillButton(
                    symbol: "record.circle",
                    symbolTint: .red,
                    title: "Record",
                    reserveTitles: ["Record"],
                    isHighlighted: true,
                    help: "Record selected area",
                    action: { callbacks.onRecord() }
                )
                .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { callbacks.onRecordFrameChanged($0) }
                PillTextButton(title: "Cancel", key: "esc", isDestructive: false, action: { callbacks.onCancel() })
                    .help("Cancel area selection")
                    .accessibilityHint("Cancel area selection")

            case .starting, .recording, .paused, .finishing:
                let isPaused = mode == .paused
                let isBusy = mode == .starting || mode == .finishing
                AreaPillButton(
                    symbol: isPaused ? "play.fill" : "pause.fill",
                    symbolTint: .white.opacity(0.9),
                    title: isPaused ? "Resume" : "Pause",
                    reserveTitles: ["Pause", "Resume"],
                    isHighlighted: false,
                    help: isPaused ? "Resume recording" : "Pause recording",
                    action: { callbacks.onTogglePause() }
                )
                .disabled(isBusy)

                AreaPillButton(
                    symbol: "stop.fill",
                    symbolTint: .red,
                    title: "Stop",
                    reserveTitles: ["Stop"],
                    isHighlighted: true,
                    help: "Stop recording",
                    action: { callbacks.onStop() }
                )
                .disabled(isBusy)
            }
        }
        .pillInsets(size)
        .pill()
        .gesture(
            DragGesture(minimumDistance: 2, coordinateSpace: .global)
                .onChanged { _ in
                    if mode == .adjustable {
                        callbacks.onDragChanged()
                    }
                }
                .onEnded { _ in
                    if mode == .adjustable {
                        callbacks.onDragEnded()
                    }
                }
        )
        .padding(Self.shadowInset)
        .environment(\.colorScheme, .dark)
    }
}

/// Six-dot move grip at the leading end of the adjustable area pill.
private struct AreaMoveGrip: View {
    @State private var isHovered = false

    var body: some View {
        VStack(spacing: 2.5) {
            ForEach(0..<3, id: \.self) { _ in
                HStack(spacing: 2.5) {
                    Circle().frame(width: 2.5, height: 2.5)
                    Circle().frame(width: 2.5, height: 2.5)
                }
            }
        }
        .foregroundStyle(.white.opacity(isHovered ? 0.85 : 0.45))
        .padding(.horizontal, 4)
        .frame(height: 24)
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
            if hovering {
                NSCursor.openHand.set()
            } else {
                NSCursor.arrow.set()
            }
        }
        .help("Drag to move area")
        .accessibilityLabel("Move area")
    }
}

private struct AreaPillButton: View {
    let symbol: String
    let symbolTint: Color
    let title: String
    let reserveTitles: [String]
    let isHighlighted: Bool
    let help: String
    let action: () -> Void

    @Environment(\.pillSize) private var pillSize
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            ZStack {
                ForEach(reserveTitles, id: \.self) { reserved in
                    label(symbol: symbol, title: reserved).hidden()
                }
                label(symbol: symbol, title: title)
            }
            .padding(.horizontal, pillSize.scaled(12))
            .frame(height: pillSize.scaled(28))
            .background(Capsule().fill(background))
            .opacity(isEnabled ? 1 : 0.45)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(help)
        .accessibilityLabel(title)
        .accessibilityHint(help)
    }

    private func label(symbol: String, title: String) -> some View {
        HStack(spacing: pillSize.scaled(5)) {
            Image(systemName: symbol)
                .font(.system(size: pillSize.font(12), weight: .semibold))
                .foregroundStyle(symbolTint)
            Text(title)
                .font(.system(size: pillSize.font(12.5), weight: .semibold))
                .foregroundStyle(.white.opacity(0.95))
        }
    }

    private var background: Color {
        if isHighlighted {
            return Color.red.opacity(isHovered && isEnabled ? 0.28 : 0.18)
        }
        return .white.opacity(isHovered && isEnabled ? 0.16 : 0.09)
    }
}
