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
                    .foregroundStyle(.white.opacity(0.6))
                    .accessibilityHidden(true)
                Text("Import logins from your browser so pages open signed in")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button("Import") {
                    choice = CookieBrowser.installed()
                }
                .controlSize(.small)
                HUDButton(image: nil, title: "Don't show again", help: "Settings › Browser turns it back on") {
                    isEnabled = false
                }
                HUDButton(image: Image(systemName: "xmark"), help: "Hide until Tilde quits") {
                    browser.hidesLoginImport = true
                }
            }
            .environment(\.pillSize, HUDAccessory.size)
            .padding(.leading, 12)
            .padding(.trailing, 6)
            .frame(height: 32)
            // Dark as the HUD on the light window, for the HUD's buttons in it.
            .background(RoundedRectangle(cornerRadius: 8).fill(Color(white: 0.1)))
            .environment(\.colorScheme, .dark)
            .padding([.horizontal, .bottom], BrowserMetrics.frame)
            .loginImportSheet(choice: $choice, browser: browser)
        }
    }
}
