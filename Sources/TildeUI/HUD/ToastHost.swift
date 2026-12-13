import AppKit
import SwiftUI

@MainActor
extension NSPanel {
    /// Standard collection behavior for floating HUD chrome panels across Spaces.
    nonisolated static let chromeCollectionBehavior: NSWindow.CollectionBehavior = [
        .canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle,
    ]

    /// Applies transparent borderless floating chrome attributes without overriding the panel subclass.
    func configureBorderlessChrome(
        level: NSWindow.Level,
        collectionBehavior: NSWindow.CollectionBehavior = NSPanel.chromeCollectionBehavior
    ) {
        self.level = level
        self.collectionBehavior = collectionBehavior
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        isReleasedWhenClosed = false
    }
}

/// Shared non-activating status-bar panel host for top-center zoom toasts.
@MainActor
final class ToastHost {
    let panel: NSPanel
    private let size: NSSize
    private let zoom: ZoomPresenter

    init(size: NSSize, onVisibility: @escaping (Bool) -> Void) {
        self.size = size
        panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.configureBorderlessChrome(level: .statusBar)
        zoom = ZoomPresenter(panel: panel, setShown: onVisibility)
    }

    func setContent<Content: View>(_ view: Content) {
        panel.contentView = FirstMouseHostingView(rootView: view)
    }

    func show() {
        let pointer = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.screens.first {
            let top = HUDPanel.homeTop(screenFrame: screen.frame, visibleFrame: screen.visibleFrame)
            panel.setFrameOrigin(NSPoint(x: top.x - size.width / 2, y: top.y - size.height))
        }
        zoom.show()
    }

    func hide() {
        zoom.hide()
    }
}

/// Auto-dismiss countdown that pauses while the pointer hovers over a toast.
@MainActor
final class HoverCountdown {
    private let countdown = Countdown()
    private var duration: TimeInterval = 0
    private var onDismiss: (@MainActor () -> Void)?

    func start(_ seconds: TimeInterval, onDismiss: @escaping @MainActor () -> Void) {
        duration = seconds
        self.onDismiss = onDismiss
        countdown.start(seconds, then: onDismiss)
    }

    func hoverChanged(_ isHovered: Bool, isShown: Bool) {
        if isHovered {
            countdown.cancel()
        } else if isShown, let onDismiss {
            countdown.start(duration, then: onDismiss)
        }
    }

    func cancel() {
        countdown.cancel()
    }
}
