import Foundation

/// Decides once per release whether to show the post-update changelog toast.
public enum UpgradeNotice {
    /// Last release version launched interactively on this Mac, such as `"0.3.12"`.
    public static let lastVersionKey = "LastLaunchedVersion"

    /// Returns the running release's version when an existing user upgraded to a release that
    /// has changelog entries, recording the running version so the toast shows once.
    public static func upgradedVersion(
        running versionString: String,
        isNewInstall: Bool,
        isSilentRelaunch: Bool = false,
        content: OnboardingContent? = .bundled,
        defaults: UserDefaults
    ) -> ReleaseVersion? {
        guard let running = ReleaseVersion(versionString) else {
            return nil
        }
        if isNewInstall {
            defaults.set(running.description, forKey: lastVersionKey)
            return nil
        }
        guard !isSilentRelaunch else {
            return nil
        }
        let previous = defaults.string(forKey: lastVersionKey).flatMap(ReleaseVersion.init)
        defaults.set(running.description, forKey: lastVersionKey)
        if let previous, running <= previous {
            return nil
        }
        let hasNotes = content?.releases.contains {
            $0.version == running && (!$0.changes.isEmpty || !$0.improvements.isEmpty || !$0.fixes.isEmpty)
        } ?? false
        return hasNotes ? running : nil
    }
}
