import SwiftUI
import TildeOnboarding

/// The changelog, with the shortcuts in its texts as the user has set them.
struct ChangelogSettings: View {
    @ObservedObject var shortcuts: ShortcutStore

    var body: some View {
        Changelog(values: HUDOnboarding.values(with: shortcuts))
            .padding(.top, 8)
    }
}
