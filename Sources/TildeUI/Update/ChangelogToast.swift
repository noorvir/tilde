import AppKit
import SwiftUI

/// A quiet note after an update: a pill at the top centre of the screen with the pointer that
/// opens Settings on the Changelog page. It never takes focus and hides after 10 seconds or
/// Dismiss; the pointer on it keeps it.
@MainActor
final class ChangelogToast {
    private let panel: NSPanel
    private let state = ChangelogToastState()
    private let dismissTimer = Countdown()
    private lazy var zoom = ZoomPresenter(panel: panel) { [state] isShown in
        state.isShown = isShown
    }

    private static let size = NSSize(width: 560, height: PillMetrics.height + 32)

    init(onOpenChangelog: @escaping () -> Void) {
        panel = NSPanel(contentRect: NSRect(origin: .zero, size: Self.size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false

        let view = ChangelogToastView(state: state) { [weak self] in
            self?.hide()
            onOpenChangelog()
        } onDismiss: { [weak self] in
            self?.hide()
        } onHover: { [weak self] isHovered in
            self?.hoverChanged(isHovered)
        }
        panel.contentView = FirstMouseHostingView(rootView: view)
    }

    func show(version: String) {
        state.version = version
        let pointer = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.screens.first {
            let top = HUDPanel.homeTop(screenFrame: screen.frame, visibleFrame: screen.visibleFrame)
            panel.setFrameOrigin(NSPoint(x: top.x - Self.size.width / 2, y: top.y - Self.size.height))
        }
        zoom.show()
        scheduleDismiss()
    }

    func hide() {
        dismissTimer.cancel()
        zoom.hide()
    }

    private func scheduleDismiss() {
        dismissTimer.start(10) { [weak self] in
            self?.hide()
        }
    }

    private func hoverChanged(_ isHovered: Bool) {
        if isHovered {
            dismissTimer.cancel()
        } else if state.isShown {
            scheduleDismiss()
        }
    }
}

@MainActor
final class ChangelogToastState: ObservableObject {
    @Published var version: String?
    @Published var isShown = false
}

struct ChangelogToastView: View {
    @ObservedObject var state: ChangelogToastState
    var onOpenChangelog: () -> Void = {}
    var onDismiss: () -> Void = {}
    var onHover: (Bool) -> Void = { _ in }

    var body: some View {
        VStack {
            if let version = state.version {
                pill(version)
            }
        }
        .padding(16)
        .fixedSize()
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
    }

    private func pill(_ version: String) -> some View {
        HStack(spacing: 12) {
            ToastLabel(symbol: "sparkles", tint: .green, title: "Updated to Tilde \(version)", subtitle: "See what changed")
                .padding(.trailing, 8)

            PillTextButton(title: "Dismiss", isDestructive: false, action: onDismiss)
            PillTextButton(title: "Changelog", isDestructive: false, action: onOpenChangelog)
        }
        .pillInsets(leading: .text)
        .pill()
        .scaleEffect(state.isShown ? 1 : 0.5)
        .opacity(state.isShown ? 1 : 0)
        .onHover(perform: onHover)
    }
}
