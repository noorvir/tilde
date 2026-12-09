import Foundation

/// What is new in one version of the app: the steps of its tour.
public struct Release: Equatable, Decodable, Sendable {
    public let version: ReleaseVersion
    /// The release's entry in the changelog, where it has one.
    public let changelog: URL?
    public let steps: [TourStep]

    public init(version: ReleaseVersion, changelog: URL? = nil, steps: [TourStep]) {
        self.version = version
        self.changelog = changelog
        self.steps = steps
    }
}

/// One change, shown as a coach mark on the control it is about.
public struct TourStep: Equatable, Decodable, Sendable {
    /// The name of the control, which the app resolves to a frame.
    public let anchor: String
    public let title: String
    public let text: String
    /// The name of what the user does to go to the next step, where the step asks for an
    /// action; the app says when it is done. "Next" works too.
    public let advance: String?

    public init(anchor: String, title: String, text: String, advance: String? = nil) {
        self.anchor = anchor
        self.title = title
        self.text = text
        self.advance = advance
    }

    /// The step with each `{name}` in its title and text replaced by the app's value for
    /// that name, such as the shortcut that the user has set. A name with no value stays.
    public func filled(with values: [String: String]) -> TourStep {
        var title = title
        var text = text
        for (name, value) in values {
            title = title.replacingOccurrences(of: "{\(name)}", with: value)
            text = text.replacingOccurrences(of: "{\(name)}", with: value)
        }
        return TourStep(anchor: anchor, title: title, text: text, advance: advance)
    }

    /// The names of the values that the title and text ask for.
    public var valueNames: Set<String> {
        let parts = (title + " " + text).split(separator: "{").dropFirst()
        let names = parts.compactMap { part in part.contains("}") ? part.split(separator: "}", omittingEmptySubsequences: false).first.map(String.init) : nil }
        return Set(names)
    }
}

/// A version such as "0.3.11", in the order of its numbers.
public struct ReleaseVersion: Hashable, Comparable, Sendable, CustomStringConvertible {
    public let numbers: [Int]

    /// From the start of the app's version string: "0.3.11", and "0.3.10 (dev)" as 0.3.10.
    /// Nil when it starts with no number.
    public init?(_ string: String) {
        let name = string.prefix { $0.isNumber || $0 == "." }
        let numbers = name.split(separator: ".").compactMap { Int($0) }
        guard !numbers.isEmpty else {
            return nil
        }
        self.numbers = numbers
    }

    public var description: String {
        numbers.map(String.init).joined(separator: ".")
    }

    public static func < (first: ReleaseVersion, second: ReleaseVersion) -> Bool {
        first.numbers.lexicographicallyPrecedes(second.numbers)
    }
}

extension ReleaseVersion: Decodable {
    /// From a string of numbers and dots only, such as "0.3.11".
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let string = try container.decode(String.self)
        guard let version = ReleaseVersion(string), version.description == string else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "\"\(string)\" is no version")
        }
        self = version
    }
}
