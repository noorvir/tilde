import AppKit
import SwiftUI

/// The row of tabs at the top of the browser's window, right of the traffic lights: a tab for
/// each page, then the button for a new one. It is drawn in the window's title bar, so the
/// empty part of the row drags the window.
struct TabStrip: View {
    struct Item: Identifiable, Equatable {
        let id: BrowserTabs.ID
        let title: String
    }

    let tabs: [Item]
    let active: BrowserTabs.ID
    let onSelect: (BrowserTabs.ID) -> Void
    let onClose: (BrowserTabs.ID) -> Void
    let onNew: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            // The tabs share the row evenly, up to their widest.
            ForEach(tabs) { tab in
                Tab(title: tab.title, isActive: tab.id == active, onSelect: { onSelect(tab.id) }, onClose: { onClose(tab.id) })
                    .frame(maxWidth: BrowserMetrics.tabMaxWidth)
                    .layoutPriority(1)
            }
            BrowserButton(symbol: "plus", help: "New tab", action: onNew)
            Spacer(minLength: BrowserMetrics.frame)
        }
        .padding(.leading, BrowserMetrics.tabRowInset)
        .frame(height: BrowserMetrics.tabRowHeight)
    }
}

/// One tab: its title, cut at the end, and its close button. A click selects it and a click
/// of the middle button closes it.
private struct Tab: View {
    let title: String
    let isActive: Bool
    let onSelect: () -> Void
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            Button(action: onSelect) {
                Text(title)
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 10)
                    .frame(height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white.opacity(isActive ? 0.9 : 0.5))
            .accessibilityLabel(title)
            .accessibilityAddTraits(isActive ? .isSelected : [])

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .frame(width: 26, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white.opacity(isActive ? 0.6 : 0.35))
            .help("Close tab")
            .accessibilityLabel("Close tab")
        }
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(isActive ? 0.12 : 0.04)))
        .background(MiddleClick(action: onClose))
    }
}

/// Runs `action` for a click of the middle mouse button on it, which SwiftUI has no gesture
/// for.
private struct MiddleClick: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> MiddleClickView {
        MiddleClickView()
    }

    func updateNSView(_ view: MiddleClickView, context: Context) {
        view.action = action
    }
}

private final class MiddleClickView: NSView {
    var action: () -> Void = {}
    private var monitor: Any?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stop()
        guard window != nil else {
            return
        }
        // The views above this one take the mouse, so it reads the window's clicks.
        monitor = NSEvent.addLocalMonitorForEvents(matching: .otherMouseUp) { [weak self] event in
            self?.takes(event) == true ? nil : event
        }
    }

    private func takes(_ event: NSEvent) -> Bool {
        guard event.buttonNumber == 2, event.window === window, bounds.contains(convert(event.locationInWindow, from: nil)) else {
            return false
        }
        action()
        return true
    }

    private func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
        monitor = nil
    }
}
