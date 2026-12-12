import Foundation

/// What is new in one version of the app: its entry in the changelog and the steps of its tour.
public struct Release: Equatable, Decodable, Sendable {
    /// One new thing, with a heading.
    public struct Change: Equatable, Decodable, Sendable {
        public let title: String
        public let text: String

        /// The change with the app's values in its text, as `TourStep.filled(with:)`.
        func filled(with values: [String: String]) -> Change {
            let step = TourStep(anchor: "", title: title, text: text).filled(with: values)
            return Change(title: step.title, text: step.text)
        }
    }

    public let version: ReleaseVersion
    /// The day of the release, as "2026-12-09".
    public let date: String?
    /// The release's page on the web, where it has one.
    public let changelog: URL?
    public let changes: [Change]
    public let improvements: [String]
    public let fixes: [String]
    /// Empty for a release with no tour: it is in the changelog and is not offered.
    public let steps: [TourStep]
    /// A web page that the tour opens when it starts, for steps that point at the page.
    public let page: URL?

    public init(
        version: ReleaseVersion, date: String? = nil, changelog: URL? = nil, changes: [Change] = [],
        improvements: [String] = [], fixes: [String] = [], steps: [TourStep] = [], page: URL? = nil
    ) {
        self.version = version
        self.date = date
        self.changelog = changelog
        self.changes = changes
        self.improvements = improvements
        self.fixes = fixes
        self.steps = steps
        self.page = page
    }

    private enum CodingKeys: String, CodingKey {
        case version, date, changelog, changes, improvements, fixes, steps, page
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(ReleaseVersion.self, forKey: .version)
        date = try container.decodeIfPresent(String.self, forKey: .date)
        changelog = try container.decodeIfPresent(URL.self, forKey: .changelog)
        changes = try container.decodeIfPresent([Change].self, forKey: .changes) ?? []
        improvements = try container.decodeIfPresent([String].self, forKey: .improvements) ?? []
        fixes = try container.decodeIfPresent([String].self, forKey: .fixes) ?? []
        steps = try container.decodeIfPresent([TourStep].self, forKey: .steps) ?? []
        page = try container.decodeIfPresent(URL.self, forKey: .page)
    }

    /// The date as "Dec 9, 2026"; nil with no valid date.
    public var dateText: String? {
        let parts = (date ?? "").split(separator: "-").compactMap { Int($0) }
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        guard parts.count == 3, months.indices.contains(parts[1] - 1) else {
            return nil
        }
        return "\(months[parts[1] - 1]) \(parts[2]), \(parts[0])"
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
    /// The step has no Next: it goes on only when the user does `advance`.
    public let waits: Bool
    /// The tour's end: one line with a green check under the HUD, which goes after a moment.
    /// No coach mark, no number and no text. The last step only.
    public let isEnd: Bool

    public init(anchor: String, title: String, text: String, advance: String? = nil, waits: Bool = false, isEnd: Bool = false) {
        self.anchor = anchor
        self.title = title
        self.text = text
        self.advance = advance
        self.waits = waits && advance != nil
        self.isEnd = isEnd
    }

    private enum CodingKeys: String, CodingKey {
        case anchor, title, text, advance, waits, end
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            anchor: try values.decode(String.self, forKey: .anchor), title: try values.decode(String.self, forKey: .title),
            text: try values.decodeIfPresent(String.self, forKey: .text) ?? "", advance: try values.decodeIfPresent(String.self, forKey: .advance),
            waits: try values.decodeIfPresent(Bool.self, forKey: .waits) ?? false,
            isEnd: try values.decodeIfPresent(Bool.self, forKey: .end) ?? false
        )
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
        return TourStep(anchor: anchor, title: title, text: text, advance: advance, waits: waits, isEnd: isEnd)
    }

    /// A piece of a title or text: its own words, or the name of a value it asks for.
    public enum Part: Equatable, Sendable {
        case words(String)
        case value(String)
    }

    /// A title or text as its words and the `{name}` values between them, in order.
    public static func parts(of line: String) -> [Part] {
        var parts: [Part] = []
        var rest = Substring(line)
        while let open = rest.firstIndex(of: "{"), let close = rest[open...].firstIndex(of: "}") {
            let words = rest[..<open].trimmingCharacters(in: .whitespaces)
            if !words.isEmpty {
                parts.append(.words(words))
            }
            parts.append(.value(String(rest[rest.index(after: open)..<close])))
            rest = rest[rest.index(after: close)...]
        }
        let words = rest.trimmingCharacters(in: .whitespaces)
        if !words.isEmpty {
            parts.append(.words(words))
        }
        return parts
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
