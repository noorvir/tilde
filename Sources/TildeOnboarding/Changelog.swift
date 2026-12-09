import SwiftUI

/// The changelog: each release, newest first, with its version and date beside what changed.
/// `values`: the app's values for the names in the texts, as `TourStep.filled(with:)`.
public struct Changelog: View {
    private let releases: [Release]
    private let values: [String: String]

    public init(content: OnboardingContent? = .bundled, values: [String: String]) {
        releases = (content?.releases ?? []).sorted { $0.version > $1.version }
        self.values = values
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(releases, id: \.version) { release in
                if release.version != releases.first?.version {
                    Divider()
                        .padding(.vertical, 28)
                }
                Entry(release: release, values: values)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct Entry: View {
    let release: Release
    let values: [String: String]

    var body: some View {
        HStack(alignment: .top, spacing: 24) {
            VStack(alignment: .leading, spacing: 10) {
                Text(release.version.description)
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 7).fill(Color.accentColor.opacity(0.12)))
                if let date = release.dateText {
                    Text(date)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 96, alignment: .leading)
            .accessibilityElement(children: .combine)

            VStack(alignment: .leading, spacing: 18) {
                ForEach(release.changes.map { $0.filled(with: values) }, id: \.title) { change in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(change.title)
                            .font(.system(size: 15, weight: .semibold))
                        Text(change.text)
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .lineSpacing(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                ItemList(title: "Improvements", items: release.improvements)
                ItemList(title: "Fixes", items: release.fixes)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// A short list under its heading; nothing with no items.
private struct ItemList: View {
    let title: String
    let items: [String]

    var body: some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 7) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                ForEach(items, id: \.self) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("•")
                        Text(item)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                }
            }
        }
    }
}
