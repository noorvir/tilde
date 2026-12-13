import AppKit
import Carbon.HIToolbox
import SwiftUI

/// A toast after an install or uninstall: a regular pill alone at the top centre of the
/// screen with the pointer. It zooms in and out like the HUD, never takes focus, and goes
/// after a few seconds, after Esc, or after a click elsewhere. The pointer on it keeps it open.
@MainActor
final class InstallToast {
    private let state = InstallToastState()
    private let host: ToastHost
    private let dismiss = HoverCountdown()
    private let monitors = EventMonitorBag()

    private static let size = NSSize(width: 760, height: PillMetrics.height + 32)

    init(onDetails: @escaping () -> Void) {
        host = ToastHost(size: Self.size) { [state] isShown in
            state.isShown = isShown
        }
        let view = InstallToastView(state: state) { [weak self] in
            self?.hide()
            onDetails()
        } onHover: { [weak self] isHovered in
            guard let self else { return }
            self.dismiss.hoverChanged(isHovered, isShown: self.state.isShown)
        }
        host.setContent(view)
    }

    func show(_ result: InstallResult) {
        state.result = result
        host.show()
        // Errors and warnings stay longer, so there is time to open Details.
        let seconds: TimeInterval = (result.failures + result.conflicts.count) > 0 ? 8 : 4
        dismiss.start(seconds) { [weak self] in
            self?.hide()
        }
        watchForDismissal()
    }

    func hide() {
        dismiss.cancel()
        monitors.clear()
        host.hide()
    }

    /// Esc anywhere, or a click outside the toast, closes it. Global monitors see other apps'
    /// events without taking focus from them.
    private func watchForDismissal() {
        guard monitors.isEmpty else {
            return
        }
        monitors.addBoth(matching: .keyDown) { [weak self] event in
            if Int(event.keyCode) == kVK_Escape {
                self?.hide()
            }
        }
        monitors.addGlobal(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.hide()
        }
    }
}

final class InstallToastState: ObservableObject {
    @Published var result: InstallResult?
    @Published var isShown = false
}

struct InstallToastView: View {
    @ObservedObject var state: InstallToastState
    var onDetails: () -> Void = {}
    var onHover: (Bool) -> Void = { _ in }

    var body: some View {
        VStack {
            if let result = state.result {
                pill(result)
            }
        }
        .padding(16)
        .fixedSize()
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
    }

    private func pill(_ result: InstallResult) -> some View {
        HStack(spacing: 12) {
            ToastLabel(symbol: Self.symbol(result), tint: Self.color(result), title: Self.title(result), subtitle: Self.subtitle(result))

            HStack(spacing: 2) {
                ForEach(Array(result.apps.prefix(7).enumerated()), id: \.offset) { _, app in
                    Image(nsImage: app.icon)
                        .resizable()
                        .frame(width: 18, height: 18)
                        .opacity(app.failed ? 0.35 : 1)
                }
            }

            PillTextButton(title: "Details", isDestructive: false, action: onDetails)
        }
        .pillInsets(leading: .text)
        .pill()
        .scaleEffect(state.isShown ? 1 : 0.5)
        .opacity(state.isShown ? 1 : 0)
        .onHover(perform: onHover)
    }

    static func title(_ result: InstallResult) -> String {
        let count = result.apps.count
        guard let first = result.apps.first else {
            return "No agent apps found"
        }

        let failures = result.failures
        // An app where the name is another skill's is skipped: Tilde changed nothing there.
        let skipped = result.conflicts.count
        let apps = count == 1 ? first.name : "\(count) apps"
        let done = result.action == .removed ? "Removed from" : "Installed in"
        if failures == 0, skipped == 0 {
            return "\(done) \(apps)"
        }
        if skipped == count {
            return "Did not install in \(apps)"
        }
        if failures == count {
            return result.action == .removed ? "Could not remove from \(apps)" : "Could not install in \(apps)"
        }
        let failed = failures > 0 ? " · \(failures) failed" : ""
        let skips = skipped > 0 ? " · \(skipped) skipped" : ""
        return "\(done) \(count - failures - skipped) of \(count) apps\(failed)\(skips)"
    }

    static func subtitle(_ result: InstallResult) -> String {
        if result.apps.isEmpty {
            return "Details show how to set up other apps"
        }
        if result.failures > 0 {
            return "Details show what went wrong"
        }
        let conflicts = result.conflicts
        if conflicts.count == 1 {
            return "\(conflicts[0].message) Choose another command name in Settings."
        }
        if conflicts.count > 1 {
            return "\(conflicts.count) apps already have a skill or command of that name. Choose another in Settings."
        }
        if !result.apps.contains(where: \.changed) {
            return result.action == .installed ? "Already up to date" : "Nothing to remove"
        }
        if result.action == .removed {
            return "Restart to finish"
        }
        return result.apps.count == 1 ? "Restart it to load Tilde" : "Restart them to load Tilde"
    }

    private static func symbol(_ result: InstallResult) -> String {
        if result.failures == 0, result.conflicts.isEmpty {
            return "checkmark.circle.fill"
        }
        return result.failures == result.apps.count ? "xmark.circle.fill" : "exclamationmark.circle.fill"
    }

    /// Red when everything failed; yellow when something failed or was skipped.
    private static func color(_ result: InstallResult) -> Color {
        if result.failures == 0, result.conflicts.isEmpty {
            return .green
        }
        return result.failures == result.apps.count ? .red : .yellow
    }
}
