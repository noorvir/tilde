import AppKit
import SwiftUI
import TildeCore

extension CookieBrowser {
    /// The browsers with logins on this Mac that are still installed.
    static func installed() -> [CookieBrowser] {
        BrowserCookies.browsers().filter { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0.bundleID) != nil }
    }
}

/// A quiet bar over the page until logins are imported: Import opens the same chooser as
/// Settings › Browser. × hides it until Tilde quits; "Don't show again" until its switch in
/// Settings › Browser is on again.
struct LoginImportBar: View {
    static let enabledKey = "OfferLoginImport"
    @ObservedObject var browser: BrowserController
    @AppStorage("BrowserImport.summary") private var lastImport = ""
    @AppStorage(Self.enabledKey) private var isEnabled = true
    @State private var choice: [CookieBrowser]?

    var body: some View {
        if browser.pageURL != nil, lastImport.isEmpty, isEnabled, !browser.hidesLoginImport {
            HStack(spacing: 10) {
                Image(systemName: "person.badge.key")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary.opacity(0.6))
                    .accessibilityHidden(true)
                Text("Import logins from your browser so pages open signed in")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.85))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button("Import") {
                    choice = CookieBrowser.installed()
                }
                .controlSize(.small)
                // A tour points at it.
                .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { frame in
                    browser.loginImportFrame = frame
                }
                .onDisappear {
                    browser.loginImportFrame = nil
                }
                Button("Don't show again") {
                    isEnabled = false
                }
                .controlSize(.small)
                .buttonStyle(.borderless)
                .help("Settings › Browser turns it back on")
                BrowserButton(symbol: "xmark", help: "Hide until Tilde quits") {
                    browser.hidesLoginImport = true
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, 6)
            .frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
            .padding([.horizontal, .bottom], BrowserMetrics.frame)
            .loginImportSheet(choice: $choice, browser: browser)
        }
    }
}
