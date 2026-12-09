import AppKit
import SwiftUI
import WebKit

/// Tilde's browser window: a dark Tilde frame, like the preview card, around the page as an
/// inset rounded card, with the notes panel on the right and lines from notes to their
/// elements. The row of tabs is at the top, beside the traffic lights, and the toolbar is
/// under it. The page is the only light thing in the window.
struct BrowserView: View {
    @ObservedObject var browser: BrowserController

    var body: some View {
        VStack(spacing: 0) {
            TabStrip(
                tabs: browser.tabItems, active: browser.tabs.active, onSelect: browser.selectTab, onClose: browser.closeTab,
                onNew: { browser.newTab(nil) }
            )
            .frame(height: browser.tabRowHeight)
            if let controller = browser.controller {
                BrowserToolbar(browser: browser, controller: controller)
            }
            LoginImportBar(browser: browser)
            HStack(spacing: BrowserMetrics.frame) {
                PageView(view: browser.pageView)
                    .clipShape(RoundedRectangle(cornerRadius: BrowserMetrics.pageRadius))
                    .overlay(RoundedRectangle(cornerRadius: BrowserMetrics.pageRadius).strokeBorder(Color.primary.opacity(0.08)))
                    .anchorPreference(key: NoteGeometry.self, value: .bounds) { NoteGeometry.Value(page: $0) }
                if browser.showsNotes, let controller = browser.controller {
                    NotesPanel(controller: controller, browser: browser)
                        .frame(width: BrowserMetrics.panelWidth)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .padding([.horizontal, .bottom], BrowserMetrics.frame)
        }
        .background(BrowserMetrics.background)
        .overlayPreferenceValue(NoteGeometry.self) { geometry in
            GeometryReader { proxy in
                ConnectorLines(browser: browser, geometry: geometry, proxy: proxy)
            }
            .allowsHitTesting(false)
        }
        .tildeTooltipHostAboveAppKit()
        .overlay(alignment: .topTrailing) {
            if let controller = browser.controller {
                EmbeddedPauseCard(hud: controller.hud, notices: controller.notices, top: browser.topHeight)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: browser.showsNotes)
        .ignoresSafeArea()
    }
}

/// The pause card under the toolbar's HUD, right-aligned with it, drawn above the page.
private struct EmbeddedPauseCard: View {
    @ObservedObject var hud: HUDPlacement
    @ObservedObject var notices: Notices
    /// The height of what is above the page.
    let top: CGFloat

    var body: some View {
        if hud.isInBrowser, let notice = notices.pause {
            AboveAppKit {
                PauseCard(notice: notice, notices: notices)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }
            .frame(width: HUDView.width, height: 72)
            .padding(.top, top + 4)
            .padding(.trailing, BrowserMetrics.frame)
            .transition(.opacity)
        }
    }
}

/// Spacing of the browser window, from the preview card's tokens.
enum BrowserMetrics {
    /// The dark frame around the page and between the page and the panel.
    static let frame: CGFloat = 8
    static let pageRadius: CGFloat = 10
    static let panelWidth: CGFloat = 300
    /// The row of tabs is as high as the window's title bar, which macOS sets; this is its
    /// height without a window, and on macOS 27.
    static let tabRowHeight: CGFloat = 40
    /// Where the tabs start: right of the traffic lights.
    static let tabRowInset: CGFloat = 80
    static let tabMaxWidth: CGFloat = 200
    static let toolbarHeight: CGFloat = 44
    static let addressMinWidth: CGFloat = 240
    /// The window around the page: the Settings window's sidebar colour, light or dark with
    /// the system.
    static let background = SettingsColors.sidebar
    /// Room for the navigation buttons, the shortest address field and the HUD, so nothing in
    /// the toolbar is cut.
    static let minWindowWidth: CGFloat = frame + 3 * (30 + 4) + 4 + addressMinWidth + 4 + 4 + 8 + HUDView.embeddedWidth + frame
}

/// The row under the tabs in the HUD's dark style: back, forward, reload and the address field,
/// then the session's HUD while the browser hosts it, or else the Tilde mark and the notes
/// toggle.
struct BrowserToolbar: View {
    @ObservedObject var browser: BrowserController
    let controller: AnnotationController
    /// Whether the toolbar has the session's HUD.
    @ObservedObject private var hud: HUDPlacement
    @State private var draft = ""
    @FocusState private var editing: Bool

    init(browser: BrowserController, controller: AnnotationController) {
        self.browser = browser
        self.controller = controller
        hud = controller.hud
    }

    var body: some View {
        HStack(spacing: 4) {
            BrowserButton(symbol: "chevron.left", help: "Back", enabled: browser.canGoBack) { browser.webView.goBack() }
            BrowserButton(symbol: "chevron.right", help: "Forward", enabled: browser.canGoForward) { browser.webView.goForward() }
            BrowserButton(symbol: browser.isLoading ? "xmark" : "arrow.clockwise", help: browser.isLoading ? "Stop" : "Reload") {
                browser.reloadOrStop()
            }

            TextField("", text: $draft, prompt: Text("Search or enter website").foregroundStyle(.primary.opacity(0.4)))
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(.primary)
                .focused($editing)
                .onSubmit { browser.load(draft) }
                .padding(.horizontal, 12)
                .frame(height: 30)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.08)))
                .frame(minWidth: BrowserMetrics.addressMinWidth, maxWidth: .infinity)
                .padding(.leading, 4)

            if hud.isInBrowser {
                // The HUD keeps its dark surface on the light toolbar.
                HUDView(controller: controller, isEmbedded: true)
                    .padding(.leading, 8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color(white: 0.1)))
                    .environment(\.colorScheme, .dark)
                    .padding(.leading, 4)
            } else {
                Image(nsImage: TildeMark.menuBarImage())
                    .renderingMode(.template)
                    .foregroundStyle(.primary.opacity(0.5))
                    .frame(width: 28)
                    .accessibilityLabel("Tilde")
                BrowserButton(symbol: "sidebar.right", help: browser.showsNotes ? "Hide notes" : "Show notes", isOn: browser.showsNotes) {
                    browser.showsNotes.toggle()
                }
            }
        }
        .padding(.leading, BrowserMetrics.frame)
        .padding(.trailing, hud.isInBrowser ? BrowserMetrics.frame : BrowserMetrics.frame + 4)
        .frame(height: BrowserMetrics.toolbarHeight)
        .onAppear { draft = browser.address }
        .onChange(of: browser.addressFocusRequest) { _, _ in
            editing = true
            // Selects the whole address once the field has the keyboard, as in Safari.
            DispatchQueue.main.async {
                NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
            }
        }
        .onChange(of: browser.address) { _, address in
            if !editing {
                draft = address
            }
        }
        // Another tab: its address, also over an address half typed for the tab before.
        .onChange(of: browser.tabs.active) { _, _ in
            draft = browser.address
        }
    }
}

/// A symbol button of the browser's dark rows, 30 points square.
struct BrowserButton: View {
    let symbol: String
    let help: String
    var enabled = true
    var isOn = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 30, height: 30)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(isOn ? 0.12 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary.opacity(enabled ? 0.8 : 0.25))
        .disabled(!enabled)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// The browser's page in the window: the view that holds the active tab's web view.
struct PageView: NSViewRepresentable {
    let view: NSView

    func makeNSView(context: Context) -> NSView {
        view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}
