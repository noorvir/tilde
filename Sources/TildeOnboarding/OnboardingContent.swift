import Foundation

/// The onboarding's texts and releases, as `Resources/releases.json` has them; the README
/// beside that file documents the format.
public struct OnboardingContent: Equatable, Decodable, Sendable {
    /// The texts of the offer and of a coach mark's controls.
    public struct Labels: Equatable, Decodable, Sendable {
        let offer: String
        let welcome: String
        public let takeTour: String
        public let dismiss: String
        let progress: String
        public let skip: String
        public let back: String
        public let next: String
        public let done: String

        public init(offer: String, welcome: String, takeTour: String, dismiss: String, progress: String, skip: String, back: String, next: String, done: String) {
            self.offer = offer
            self.welcome = welcome
            self.takeTour = takeTour
            self.dismiss = dismiss
            self.progress = progress
            self.skip = skip
            self.back = back
            self.next = next
            self.done = done
        }

        /// Such as "New in 0.3.11"; the walkthrough's own text for a new install.
        public func offer(of release: Release, isWelcome: Bool = false) -> String {
            isWelcome ? welcome : offer.replacingOccurrences(of: "{version}", with: release.version.description)
        }

        /// Such as "2 of 3".
        public func progress(number: Int, count: Int) -> String {
            progress.replacingOccurrences(of: "{number}", with: String(number)).replacingOccurrences(of: "{count}", with: String(count))
        }
    }

    /// The walkthrough of a new install: a few coach marks on the app's core.
    public struct Welcome: Equatable, Decodable, Sendable {
        public let steps: [TourStep]
        /// A web page that the walkthrough opens, as a release's `page`.
        public let page: URL?

        public init(steps: [TourStep], page: URL? = nil) {
            self.steps = steps
            self.page = page
        }
    }

    public let labels: Labels
    public let releases: [Release]
    public let welcome: Welcome?

    public init(labels: Labels, releases: [Release], welcome: Welcome? = nil) {
        self.labels = labels
        self.releases = releases
        self.welcome = welcome
    }

    public init(json: Data) throws {
        self = try JSONDecoder().decode(OnboardingContent.self, from: json)
    }

    /// The content that ships with the app; nil where the file is missing or invalid, which
    /// the tests catch: the app then offers nothing.
    public static let bundled: OnboardingContent? = bundledFile.flatMap { try? Data(contentsOf: $0) }.flatMap { try? OnboardingContent(json: $0) }

    /// `releases.json` in this module's resource bundle: in the app's resources, or beside
    /// the executable or the test bundle of a package build.
    public static var bundledFile: URL? {
        let main = Bundle.main
        let code = Bundle(for: CodeMarker.self)
        let folders = [main.resourceURL, main.bundleURL, code.bundleURL.deletingLastPathComponent()]
        for folder in folders.compactMap({ $0 }) {
            let bundle = Bundle(url: folder.appendingPathComponent("Tilde_TildeOnboarding.bundle"))
            if let file = bundle?.url(forResource: "releases", withExtension: "json") {
                return file
            }
        }
        return nil
    }
}

/// Tells which bundle has this module's code: the test bundle in a test run.
private final class CodeMarker {}
