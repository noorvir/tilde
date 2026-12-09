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
    /// One sentence.
    public let text: String

    public init(anchor: String, title: String, text: String) {
        self.anchor = anchor
        self.title = title
        self.text = text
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
