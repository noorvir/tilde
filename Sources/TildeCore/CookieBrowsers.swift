import Foundation
import SQLite3

/// A browser on this Mac whose logins Tilde's browser can import, with its profiles.
public struct CookieBrowser: Hashable, Sendable, Identifiable {
    public let name: String
    /// To tell whether the app is installed, and for its icon.
    public let bundleID: String
    public let profiles: [CookieProfile]
    /// The folder with the browser's cookies.
    public let folder: URL
    /// macOS keeps the browser's cookies from Tilde: always Safari's, and another browser's
    /// where macOS protects its data. The user's choice of `folder` in the system's file
    /// dialog lets Tilde read them, or else Full Disk Access.
    public let needsAccess: Bool

    public var id: String { bundleID }
}

/// One profile of a browser, such as Chrome's "Work".
public struct CookieProfile: Hashable, Sendable {
    public enum Source: Hashable, Sendable {
        case chromium(ChromiumProfile)
        /// Firefox's `cookies.sqlite`.
        case firefox(URL)
        /// Safari's `Cookies.binarycookies`.
        case safari(URL)
    }

    public let source: Source
    public let browser: String
    public let name: String

    public var title: String {
        "\(browser) · \(name)"
    }
}

extension BrowserCookies {
    /// The browsers with cookie data on this Mac, each with its profiles, in a fixed order.
    /// Safari is listed while Tilde cannot read its cookies, to ask for them.
    public static func browsers(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [CookieBrowser] {
        let chromium = profiles(home: home)
        var browsers: [CookieBrowser] = ChromiumBrowser.allCases.compactMap { browser in
            let profiles = chromium.filter { $0.browser == browser }.map { CookieProfile(source: .chromium($0), browser: browser.name, name: $0.name) }
            guard !profiles.isEmpty else {
                return nil
            }
            let files = chromium.filter { $0.browser == browser }.map(\.cookies)
            return CookieBrowser(
                name: browser.name, bundleID: browser.bundleID, profiles: profiles, folder: home.appendingPathComponent(browser.userData),
                needsAccess: !files.contains(where: isReadable)
            )
        }

        let safari = [
            "Library/Containers/com.apple.Safari/Data/Library/Cookies/Cookies.binarycookies", "Library/Cookies/Cookies.binarycookies",
        ].map { home.appendingPathComponent($0) }
        let readable = safari.first(where: isReadable)
        browsers.append(CookieBrowser(
            name: "Safari", bundleID: "com.apple.Safari",
            profiles: [CookieProfile(source: .safari(readable ?? safari[0]), browser: "Safari", name: "Default")],
            folder: (readable ?? safari[0]).deletingLastPathComponent(), needsAccess: readable == nil
        ))

        let firefoxRoot = home.appendingPathComponent("Library/Application Support/Firefox")
        let firefox = firefoxProfiles(root: firefoxRoot)
        if !firefox.isEmpty {
            browsers.append(CookieBrowser(name: "Firefox", bundleID: "org.mozilla.firefox", profiles: firefox, folder: firefoxRoot, needsAccess: false))
        }
        return browsers
    }

    /// Whether Tilde can open the file. The file's mode does not tell: macOS refuses the read
    /// itself where it protects an app's data.
    static func isReadable(_ file: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else {
            return false
        }
        try? handle.close()
        return true
    }

    /// The error is macOS's refusal to let Tilde read or copy a file.
    public static func isPermissionDenied(_ error: Error) -> Bool {
        let error = error as NSError
        let isDenied = switch error.domain {
        case NSCocoaErrorDomain: [NSFileReadNoPermissionError, NSFileWriteNoPermissionError].contains(error.code)
        case NSPOSIXErrorDomain: [Int(EPERM), Int(EACCES)].contains(error.code)
        default: false
        }
        if isDenied {
            return true
        }
        guard let underlying = error.userInfo[NSUnderlyingErrorKey] as? Error else {
            return false
        }
        return isPermissionDenied(underlying)
    }

    /// The profile's cookies that Tilde can use, and how many it had to skip.
    public static func cookies(of profile: CookieProfile) throws -> (cookies: [HTTPCookie], skipped: Int) {
        switch profile.source {
        case .chromium(let chromium):
            return try cookies(of: chromium)
        case .firefox(let database):
            return try firefoxCookies(database: database)
        case .safari(let file):
            guard let data = try? Data(contentsOf: file) else {
                throw Failure.database("macOS did not let Tilde read Safari's cookies")
            }
            return try safariCookies(data)
        }
    }

    // MARK: - Firefox

    /// Profiles from `profiles.ini` that have a cookie database.
    static func firefoxProfiles(root: URL) -> [CookieProfile] {
        guard let ini = try? String(contentsOf: root.appendingPathComponent("profiles.ini"), encoding: .utf8) else {
            return []
        }
        var sections: [[String: String]] = []
        for line in ini.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if line.hasPrefix("[") {
                sections.append([:])
            } else if let equals = line.firstIndex(of: "="), !sections.isEmpty {
                sections[sections.count - 1][String(line[..<equals])] = String(line[line.index(after: equals)...])
            }
        }
        return sections.compactMap { section in
            guard let path = section["Path"] else {
                return nil
            }
            let folder = section["IsRelative"] == "0" ? URL(fileURLWithPath: path) : root.appendingPathComponent(path)
            let database = folder.appendingPathComponent("cookies.sqlite")
            guard FileManager.default.fileExists(atPath: database.path) else {
                return nil
            }
            return CookieProfile(source: .firefox(database), browser: "Firefox", name: section["Name"] ?? folder.lastPathComponent)
        }
    }

    /// Firefox keeps its cookies unencrypted. Reads a copy, as a running Firefox locks the file.
    static func firefoxCookies(database: URL) throws -> (cookies: [HTTPCookie], skipped: Int) {
        try withCopy(of: database) { db in
            var statement: OpaquePointer?
            let query = "SELECT host, name, value, path, expiry, isSecure, isHttpOnly, sameSite FROM moz_cookies"
            guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else {
                throw Failure.database(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(statement) }
            var cookies: [HTTPCookie] = []
            var skipped = 0
            while sqlite3_step(statement) == SQLITE_ROW {
                let expiry = Double(sqlite3_column_int64(statement, 4))
                // Newer versions count milliseconds.
                let expires = expiry > 0 ? Date(timeIntervalSince1970: expiry > 1e11 ? expiry / 1000 : expiry) : nil
                let cookie = Self.cookie(
                    domain: text(statement, 0), name: text(statement, 1), value: text(statement, 2), path: text(statement, 3), expires: expires,
                    isSecure: sqlite3_column_int(statement, 5) == 1, isHTTPOnly: sqlite3_column_int(statement, 6) == 1,
                    sameSite: sqlite3_column_int(statement, 7)
                )
                if let cookie {
                    cookies.append(cookie)
                } else {
                    skipped += 1
                }
            }
            return (cookies, skipped)
        }
    }

    // MARK: - Safari

    /// Safari's `Cookies.binarycookies`: "cook", the page count and sizes (big-endian), then
    /// pages of cookies (little-endian), each with its strings at offsets from its start.
    static func safariCookies(_ data: Data) throws -> (cookies: [HTTPCookie], skipped: Int) {
        let bytes = [UInt8](data)
        func big(_ at: Int) -> Int? {
            at + 4 <= bytes.count ? Int(bytes[at]) << 24 | Int(bytes[at + 1]) << 16 | Int(bytes[at + 2]) << 8 | Int(bytes[at + 3]) : nil
        }
        func little(_ at: Int) -> Int? {
            at + 4 <= bytes.count ? Int(bytes[at]) | Int(bytes[at + 1]) << 8 | Int(bytes[at + 2]) << 16 | Int(bytes[at + 3]) << 24 : nil
        }
        func double(_ at: Int) -> Double? {
            guard at + 8 <= bytes.count else {
                return nil
            }
            let raw = (0..<8).reduce(UInt64(0)) { $0 | UInt64(bytes[at + $1]) << (8 * UInt64($1)) }
            return Double(bitPattern: raw)
        }
        func string(_ at: Int) -> String? {
            guard at < bytes.count, let end = bytes[at...].firstIndex(of: 0) else {
                return nil
            }
            return String(decoding: bytes[at..<end], as: UTF8.self)
        }

        // Counts larger than the file can hold are a damaged file.
        guard bytes.count >= 8, String(decoding: bytes[0..<4], as: UTF8.self) == "cook", let pageCount = big(4), pageCount <= (bytes.count - 8) / 4 else {
            throw Failure.database("not a Safari cookie file")
        }
        var pageStart = 8 + 4 * pageCount
        var cookies: [HTTPCookie] = []
        var skipped = 0
        for page in 0..<pageCount {
            guard let pageSize = big(8 + 4 * page), let count = little(pageStart + 4), count <= pageSize / 4 else {
                throw Failure.database("a Safari cookie page is cut short")
            }
            for index in 0..<count {
                guard let offset = little(pageStart + 8 + 4 * index) else {
                    skipped += 1
                    continue
                }
                let start = pageStart + offset
                guard let flags = little(start + 8), let domainAt = little(start + 16), let nameAt = little(start + 20),
                      let pathAt = little(start + 24), let valueAt = little(start + 28), let expiry = double(start + 40),
                      let domain = string(start + domainAt), let name = string(start + nameAt), let path = string(start + pathAt),
                      let value = string(start + valueAt)
                else {
                    skipped += 1
                    continue
                }
                // Seconds since 2001.
                let cookie = Self.cookie(
                    domain: domain, name: name, value: value, path: path, expires: Date(timeIntervalSinceReferenceDate: expiry),
                    isSecure: flags & 1 != 0, isHTTPOnly: flags & 4 != 0
                )
                if let cookie {
                    cookies.append(cookie)
                } else {
                    skipped += 1
                }
            }
            pageStart += pageSize
        }
        return (cookies, skipped)
    }
}
