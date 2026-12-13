import AppKit
import SwiftUI

/// A quiet note that an update is ready: a regular pill alone at the top centre of the screen
/// with the pointer. It never takes focus and goes after 10 seconds or Later; the pointer on it
/// keeps it. Restart installs the update now.
@MainActor
final class UpdateToast {
    private let state = UpdateToastState()
    private let host: ToastHost
    private let dismiss = HoverCountdown()

    private static let size = NSSize(width: 560, height: PillMetrics.height + 32)

    init(onRestart: @escaping () -> Void) {
        host = ToastHost(size: Self.size) { [state] isShown in
            state.isShown = isShown
        }
        let view = UpdateToastView(state: state) { [weak self] in
            self?.hide()
            onRestart()
        } onLater: { [weak self] in
            self?.hide()
        } onHover: { [weak self] isHovered in
            guard let self else { return }
            self.dismiss.hoverChanged(isHovered, isShown: self.state.isShown)
        }
        host.setContent(view)
    }

    func show(version: String) {
        state.version = version
        host.show()
        dismiss.start(10) { [weak self] in
            self?.hide()
        }
    }

    func hide() {
        dismiss.cancel()
        host.hide()
    }
}

@MainActor
final class UpdateToastState: ObservableObject {
    @Published var version: String?
    @Published var isShown = false
}

struct UpdateToastView: View {
    @ObservedObject var state: UpdateToastState
    var onRestart: () -> Void = {}
    var onLater: () -> Void = {}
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
            ToastLabel(symbol: "arrow.down.circle.fill", tint: .tildeBlue, title: "Tilde \(version) is ready", subtitle: "Installs when you quit Tilde")
                .padding(.trailing, 8)

            PillTextButton(title: "Later", isDestructive: false, action: onLater)
            PillTextButton(title: "Restart", isDestructive: false, action: onRestart)
        }
        .pillInsets(leading: .text)
        .pill()
        .scaleEffect(state.isShown ? 1 : 0.5)
        .opacity(state.isShown ? 1 : 0)
        .onHover(perform: onHover)
    }
}
