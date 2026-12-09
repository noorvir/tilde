import Foundation

/// The releases the user has seen, kept across launches: one entry for each, so that the
/// whole history can be shown.
public struct SeenReleases {
    /// How the user came to have seen a release.
    public enum Reason: String, Sendable {
        /// The tour ran to its end or was skipped.
        case toured
        /// The offer was dismissed.
        case dismissed
        /// The app was first installed at this release, so nothing in it is new.
        case installed
    }

    public struct Entry: Equatable, Sendable {
        public let version: ReleaseVersion
        public let reason: Reason
        public let date: Date
        public let changelog: URL?
    }

    /// An array of dictionaries with `version`, `reason`, `date` and, where the release has
    /// one, `changelog`.
    public static let key = "OnboardingSeenReleases"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// Oldest first. An entry that cannot be read is left out.
    public var entries: [Entry] {
        let saved = defaults.array(forKey: Self.key) as? [[String: Any]] ?? []
        return saved.compactMap { item in
            guard let version = (item["version"] as? String).flatMap(ReleaseVersion.init),
                  let reason = (item["reason"] as? String).flatMap(Reason.init(rawValue:)),
                  let date = item["date"] as? Date
            else {
                return nil
            }
            let changelog = (item["changelog"] as? String).flatMap(URL.init(string:))
            return Entry(version: version, reason: reason, date: date, changelog: changelog)
        }
    }

    public func hasSeen(_ version: ReleaseVersion) -> Bool {
        entries.contains { $0.version == version }
    }

    /// Adds the release's entry; a release already seen keeps its first entry.
    public func markSeen(_ release: Release, _ reason: Reason, at date: Date = Date()) {
        guard !hasSeen(release.version) else {
            return
        }
        var item: [String: Any] = ["version": release.version.description, "reason": reason.rawValue, "date": date]
        if let changelog = release.changelog {
            item["changelog"] = changelog.absoluteString
        }
        let saved = defaults.array(forKey: Self.key) ?? []
        defaults.set(saved + [item], forKey: Self.key)
    }
}
