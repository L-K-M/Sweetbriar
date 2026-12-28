// Thunderbird's profiles.ini and prefs.js (spec/08 "Importing account
// settings"). prefs.js is read as text and never evaluated as
// JavaScript; logins.json and key4.db, which hold the passwords, are
// never opened.
import Foundation

enum ThunderbirdProfile {
    private typealias Failure = AccountImportPreview.Failure

    /// The value of one `user_pref` statement.
    enum PrefValue: Equatable {
        case string(String)
        case integer(Int)
        case boolean(Bool)
    }

    private static let profilesLimit = 1024 * 1024
    private static let prefsLimit = 16 * 1024 * 1024
    private static let accountLimit = 256

    /// Where this user's profiles live.
    static var base: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Thunderbird")
    }

    /// One row per account of `profile`, or of the default profile under `base`
    /// when no folder is given. A row is nil when the account cannot be imported.
    static func read(
        profile: URL?, base: URL = ThunderbirdProfile.base
    ) throws -> [ImportedImapAccount?] {
        let folder = try profile.map { try directory($0) } ?? defaultProfile(base: base)
        let data = try regularFile(folder.appending(path: "prefs.js"), limit: prefsLimit)
        return try rows(preferences(in: data))
    }

    // MARK: - Profiles

    /// The profile Thunderbird itself starts with: the one an install section
    /// names, else the one marked default, else the only one there is.
    private static func defaultProfile(base: URL) throws -> URL {
        let root = base.resolvingSymlinksInPath().standardizedFileURL
        let sections = Sections(String(decoding: try regularFile(
            root.appending(path: "profiles.ini"), limit: profilesLimit), as: UTF8.self))
        // An install section names its profile relative to the Thunderbird folder.
        if let path = sections.named("Install").compactMap({ $0["Default"] }).first {
            return try profileFolder(path, isRelative: nil, root: root)
        }
        let profiles = sections.named("Profile")
        let marked = profiles.first { $0["Default"] == "1" }
        let only = profiles.count == 1 ? profiles[0] : nil
        guard let entry = marked ?? only, let path = entry["Path"], !path.isEmpty else {
            throw Failure.unreadableProfile
        }
        return try profileFolder(path, isRelative: entry["IsRelative"], root: root)
    }

    private static func profileFolder(
        _ path: String, isRelative: String?, root: URL
    ) throws -> URL {
        // IsRelative says how to read the path; without it the leading slash
        // decides, which is how Thunderbird writes the two.
        let relative = isRelative.map { $0 == "1" } ?? !path.hasPrefix("/")
        let candidate = relative ? root.appending(path: path) : URL(filePath: path)
        let resolved = candidate.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
        // A relative path may not climb out of the Thunderbird folder.
        guard !relative || isInside(resolved, root) else { throw Failure.unreadableProfile }
        return try directory(resolved)
    }

    private static func directory(_ url: URL) throws -> URL {
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        var info = stat()
        guard stat(resolved.path(percentEncoded: false), &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR else { throw Failure.unreadableProfile }
        return resolved
    }

    private static func isInside(_ url: URL, _ root: URL) -> Bool {
        let path = url.path(percentEncoded: false)
        let prefix = root.path(percentEncoded: false)
        return path == prefix || path.hasPrefix(prefix.hasSuffix("/") ? prefix : prefix + "/")
    }

    /// The bytes of a regular file that is not a symlink and fits `limit`.
    /// The opened file is checked, so a named pipe cannot hold up a read.
    private static func regularFile(_ url: URL, limit: Int) throws -> Data {
        let descriptor = open(
            url.path(percentEncoded: false), O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw Failure.unreadableProfile }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw Failure.unreadableProfile
        }
        guard Int(info.st_size) <= limit else { throw Failure.profileTooLarge }
        guard let bytes = try? file.read(upToCount: limit + 1) else {
            throw Failure.unreadableProfile
        }
        guard bytes.count <= limit else { throw Failure.profileTooLarge }
        return bytes
    }

    /// An INI file's sections in file order.
    private struct Sections {
        private var names: [String] = []
        private var entries: [String: [String: String]] = [:]

        init(_ text: String) {
            var current = ""
            // Swift treats CRLF as one Character, distinct from LF.
            for raw in text.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
                let trimmed = String(raw).trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty || trimmed.hasPrefix(";") || trimmed.hasPrefix("#") { continue }
                if trimmed.hasPrefix("["), let end = trimmed.firstIndex(of: "]") {
                    current = String(trimmed[trimmed.index(after: trimmed.startIndex)..<end])
                    names.append(current)
                    entries[current] = entries[current] ?? [:]
                    continue
                }
                guard let separator = trimmed.firstIndex(of: "=") else { continue }
                let key = String(trimmed[..<separator]).trimmingCharacters(in: .whitespaces)
                let value = String(trimmed[trimmed.index(after: separator)...])
                    .trimmingCharacters(in: .whitespaces)
                entries[current]?[key] = value
            }
        }

        /// The entries of every section whose name starts with `prefix`.
        func named(_ prefix: String) -> [[String: String]] {
            names.filter { $0.hasPrefix(prefix) }.map { entries[$0] ?? [:] }
        }
    }

    // MARK: - Accounts

    private static func rows(_ prefs: [String: PrefValue]) throws -> [ImportedImapAccount?] {
        let listed = text("mail.accountmanager.accounts", prefs) ?? ""
        let accounts = listed.split(separator: ",")
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard accounts.count <= accountLimit else { throw Failure.profileTooLarge }
        return accounts.map { row($0, prefs) }
    }

    private static func row(
        _ account: String, _ prefs: [String: PrefValue]
    ) -> ImportedImapAccount? {
        guard let server = text("mail.account.\(account).server", prefs), !server.isEmpty,
              text("mail.server.\(server).type", prefs)?.lowercased() == "imap",
              let host = text("mail.server.\(server).hostname", prefs) else { return nil }
        // socketType: 0 none, 2 STARTTLS, 3 SSL/TLS. A missing port is the
        // default of the socket type.
        let socketType = number("mail.server.\(server).socketType", prefs) ?? 0
        let port = number("mail.server.\(server).port", prefs) ?? (socketType == 3 ? 993 : 143)
        // The form uses one identity, as it does for the other sources.
        let identity = text("mail.account.\(account).identities", prefs)?
            .split(separator: ",").first.map { String($0).trimmingCharacters(in: .whitespaces) }
        return ImportedImapAccount(
            name: text("mail.server.\(server).name", prefs) ?? "",
            host: host, port: port, ssl: socketType == 3,
            username: text("mail.server.\(server).userName", prefs) ?? "",
            email: identity.flatMap { text("mail.identity.\($0).useremail", prefs) } ?? "",
            senderName: identity.flatMap { text("mail.identity.\($0).fullName", prefs) } ?? ""
        )
    }

    private static func text(_ key: String, _ prefs: [String: PrefValue]) -> String? {
        guard case .string(let value)? = prefs[key] else { return nil }
        return value
    }

    private static func number(_ key: String, _ prefs: [String: PrefValue]) -> Int? {
        guard case .integer(let value)? = prefs[key] else { return nil }
        return value
    }

    // MARK: - prefs.js

    /// Every well-formed `user_pref` statement, last one winning. Anything
    /// else, and any malformed statement, is skipped; nothing is evaluated.
    static func preferences(in data: Data) -> [String: PrefValue] {
        var file = PrefFile(data)
        return file.preferences()
    }

    private struct PrefFile {
        private let bytes: [UInt8]
        private var index = 0

        init(_ data: Data) { bytes = Array(data) }

        mutating func preferences() -> [String: PrefValue] {
            var result: [String: PrefValue] = [:]
            while let (key, value) = next() { result[key] = value }
            return result
        }

        /// The next statement that parses, or nil at the end of the file.
        private mutating func next() -> (String, PrefValue)? {
            while true {
                skipInsignificant()
                guard identifier() == "user_pref", expect(UInt8(ascii: "(")), let key = string(),
                      expect(UInt8(ascii: ",")), let parsed = literal(),
                      expect(UInt8(ascii: ")")) else {
                    guard skipStatement() else { return nil }
                    continue
                }
                // A statement that parsed stands without its semicolon.
                _ = expect(UInt8(ascii: ";"))
                return (key, parsed)
            }
        }

        private mutating func literal() -> PrefValue? {
            skipInsignificant()
            guard let byte = peek() else { return nil }
            if byte == UInt8(ascii: "\"") { return string().map(PrefValue.string) }
            if Self.isIdentifierStart(byte), let word = identifier() {
                switch word {
                case "true": return .boolean(true)
                case "false": return .boolean(false)
                default: return nil
                }
            }
            var text = ""
            if byte == UInt8(ascii: "-") { text = "-"; index += 1 }
            var digits = 0
            while let byte = peek(), byte >= 0x30, byte <= 0x39 {
                text.append(Character(UnicodeScalar(byte)))
                index += 1
                digits += 1
            }
            guard digits > 0, let number = Int(text) else { return nil }
            return .integer(number)
        }

        /// A double-quoted string. A raw newline ends it as malformed, so one
        /// unterminated line cannot swallow the rest of the file.
        private mutating func string() -> String? {
            guard peek() == UInt8(ascii: "\"") else { return nil }
            index += 1
            var scalars: [UInt8] = []
            while let byte = peek() {
                switch byte {
                case UInt8(ascii: "\""):
                    index += 1
                    return String(decoding: scalars, as: UTF8.self)
                case UInt8(ascii: "\\"):
                    index += 1
                    guard let escaped = peek() else { return nil }
                    index += 1
                    switch escaped {
                    case UInt8(ascii: "\""), UInt8(ascii: "\\"): scalars.append(escaped)
                    case UInt8(ascii: "n"): scalars.append(0x0A)
                    case UInt8(ascii: "r"): scalars.append(0x0D)
                    case UInt8(ascii: "t"): scalars.append(0x09)
                    case UInt8(ascii: "u"):
                        guard let scalar = hexScalar(digits: 4) else { return nil }
                        scalars.append(contentsOf: Array(String(scalar).utf8))
                    case UInt8(ascii: "x"):
                        guard let scalar = hexScalar(digits: 2) else { return nil }
                        scalars.append(contentsOf: Array(String(scalar).utf8))
                    default: return nil
                    }
                case 0x0A, 0x0D:
                    return nil
                default:
                    index += 1
                    scalars.append(byte)
                }
            }
            return nil
        }

        private mutating func hexScalar(digits: Int) -> Unicode.Scalar? {
            var value: UInt32 = 0
            for _ in 0..<digits {
                guard let byte = peek(), let digit = Self.hexDigit(byte) else { return nil }
                value = value << 4 | UInt32(digit)
                index += 1
            }
            // A lone surrogate has no scalar, so the statement is malformed.
            return Unicode.Scalar(value)
        }

        private static func hexDigit(_ byte: UInt8) -> UInt8? {
            switch byte {
            case 0x30...0x39: return byte - 0x30
            case 0x41...0x46: return byte - 0x41 + 10
            case 0x61...0x66: return byte - 0x61 + 10
            default: return nil
            }
        }

        private mutating func identifier() -> String? {
            var text = ""
            while let byte = peek(), Self.isIdentifierByte(byte) {
                text.append(Character(UnicodeScalar(byte)))
                index += 1
            }
            return text.isEmpty ? nil : text
        }

        private static func isIdentifierStart(_ byte: UInt8) -> Bool {
            (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
                || byte == UInt8(ascii: "_") || byte == UInt8(ascii: "$")
        }

        private static func isIdentifierByte(_ byte: UInt8) -> Bool {
            (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
                || (byte >= 0x30 && byte <= 0x39)
                || byte == UInt8(ascii: "_") || byte == UInt8(ascii: "$")
        }

        private mutating func expect(_ byte: UInt8) -> Bool {
            skipInsignificant()
            guard peek() == byte else { return false }
            index += 1
            return true
        }

        /// Whitespace and comments.
        private mutating func skipInsignificant() {
            while let byte = peek() {
                if byte == UInt8(ascii: "/"), peek(1) == UInt8(ascii: "/") {
                    while let next = peek(), next != 0x0A { index += 1 }
                } else if byte == UInt8(ascii: "/"), peek(1) == UInt8(ascii: "*") {
                    index += 2
                    while peek() != nil,
                          !(peek() == UInt8(ascii: "*") && peek(1) == UInt8(ascii: "/")) {
                        index += 1
                    }
                    index = min(index + 2, bytes.count)
                } else if byte == 0x20 || (byte >= 0x09 && byte <= 0x0D) {
                    index += 1
                } else {
                    return
                }
            }
        }

        /// Past a statement that did not parse; false at the end of the file.
        private mutating func skipStatement() -> Bool {
            while let byte = peek() {
                index += 1
                if byte == UInt8(ascii: ";") || byte == 0x0A { return true }
            }
            return false
        }

        private func peek(_ offset: Int = 0) -> UInt8? {
            let position = index + offset
            return position < bytes.count ? bytes[position] : nil
        }
    }
}
