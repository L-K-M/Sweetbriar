// A `mailto:` URL's fields (RFC 6068; spec/08 "mailto links", spec/10
// "Hostile content"). The link is untrusted input whatever opened it:
// only the fields below are read, a limit is refused rather than cut,
// and nothing reaches a draft before the composer's own parser has
// checked every address.

import Foundation

/// What a `mailto:` URL says. Addresses are as the link spelled them,
/// before the composer's parser has checked them.
public struct MailtoLink: Sendable, Equatable {
    public var to: [String]
    public var cc: [String]
    public var bcc: [String]
    /// The first `subject` header, or nil without one.
    public var subject: String?
    /// The first `body` header, or nil without one.
    public var body: String?

    /// Recipients in all three fields together.
    public static let recipientLimit = 100
    /// Characters of the decoded subject.
    public static let subjectCharacterLimit = 998
    /// UTF-8 bytes of the decoded body.
    public static let bodyByteLimit = 64 * 1024
    /// UTF-8 bytes of the whole URL.
    public static let urlByteLimit = 128 * 1024
    private static let scheme = "mailto:"

    public init(
        to: [String] = [], cc: [String] = [], bcc: [String] = [],
        subject: String? = nil, body: String? = nil
    ) {
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.body = body
    }

    public static func parse(_ url: URL) throws -> MailtoLink {
        try parse(url.absoluteString)
    }

    public static func parse(_ text: String) throws -> MailtoLink {
        guard text.utf8.count <= urlByteLimit else { throw MailtoLinkError.urlTooLong }
        // A scheme is case-insensitive.
        guard text.prefix(scheme.count).lowercased() == scheme else {
            throw MailtoLinkError.notMailto
        }
        // A fragment is not part of the path or the query (spec/10).
        let rest = text.dropFirst(scheme.count).prefix(while: { $0 != "#" })
        let path: Substring
        let query: Substring
        if let mark = rest.firstIndex(of: "?") {
            path = rest[..<mark]
            query = rest[rest.index(after: mark)...]
        } else {
            path = rest
            query = ""
        }
        var link = MailtoLink()
        var remaining = recipientLimit
        link.to = try addresses(in: path, remaining: &remaining)
        for part in query.lazy.split(separator: "&") {
            let field = query[part.startIndex..<part.endIndex]
            // A field without a value names no header.
            guard let equals = field.firstIndex(of: "=") else { continue }
            let name = field[..<equals].lowercased()
            let value = field[field.index(after: equals)...]
            switch name {
            case "to": link.to += try addresses(in: value, remaining: &remaining)
            case "cc": link.cc += try addresses(in: value, remaining: &remaining)
            case "bcc": link.bcc += try addresses(in: value, remaining: &remaining)
            case "subject":
                if link.subject == nil { link.subject = try singleLine(decode(value)) }
            case "body":
                if link.body == nil { link.body = try bodyText(decode(value)) }
            // Every other header is ignored, whatever it names (spec/10).
            default: break
            }
        }
        if let subject = link.subject, subject.count > subjectCharacterLimit {
            throw MailtoLinkError.subjectTooLong
        }
        if let body = link.body, body.utf8.count > bodyByteLimit {
            throw MailtoLinkError.bodyTooLarge
        }
        return link
    }

    /// One field's addresses: separated by commas before decoding, so an
    /// encoded comma stays inside its address. A decoded address keeps
    /// no control character and no surrounding whitespace; an empty one
    /// is no address at all.
    private static func addresses(in raw: Substring, remaining: inout Int) throws -> [String] {
        var addresses: [String] = []
        for part in raw.lazy.split(separator: ",") {
            let element = raw[part.startIndex..<part.endIndex]
            let address = try singleLine(decode(element))
                .trimmingCharacters(in: .whitespaces)
            guard !address.isEmpty else { continue }
            guard remaining > 0 else { throw MailtoLinkError.tooManyRecipients }
            remaining -= 1
            addresses.append(address)
        }
        return addresses
    }

    /// Percent-decode as UTF-8. A `+` is a plus sign, not a space. A `%`
    /// that begins no two hex digits is a literal percent sign; bytes
    /// that are not UTF-8 refuse the link rather than become a
    /// replacement character in a draft.
    private static func decode(_ raw: Substring) throws -> String {
        let source = Array(raw.utf8)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(source.count)
        var index = 0
        while index < source.count {
            if source[index] == UInt8(ascii: "%"), index + 2 < source.count,
                let high = hexDigit(source[index + 1]), let low = hexDigit(source[index + 2])
            {
                bytes.append(high << 4 | low)
                index += 3
            } else {
                bytes.append(source[index])
                index += 1
            }
        }
        guard let decoded = String(bytes: bytes, encoding: .utf8) else {
            throw MailtoLinkError.invalidEncoding
        }
        return decoded
    }

    private static func hexDigit(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return byte - UInt8(ascii: "A") + 10
        default: return nil
        }
    }

    /// A field that must stay on one line: CR, LF, NUL and every other
    /// control character are removed, so no value can end its own header
    /// and begin another.
    private static func singleLine(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars where scalar.properties.generalCategory != .control {
            result.append(scalar)
        }
        return String(result)
    }

    /// A body's line breaks: CRLF, CR and LF each become one LF, and
    /// every other control character except tab is removed.
    private static func bodyText(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        var pendingCarriageReturn = false
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\r":
                if pendingCarriageReturn { result.append("\n") }
                pendingCarriageReturn = true
            case "\n":
                result.append("\n")
                pendingCarriageReturn = false
            default:
                if pendingCarriageReturn {
                    result.append("\n")
                    pendingCarriageReturn = false
                }
                if scalar == "\t" || scalar.properties.generalCategory != .control {
                    result.append(scalar)
                }
            }
        }
        if pendingCarriageReturn { result.append("\n") }
        return String(result)
    }
}

/// A link's recipients as the composer stores them.
public struct MailtoRecipients: Sendable, Equatable {
    public var to: [DraftRecipient]
    public var cc: [DraftRecipient]
    public var bcc: [DraftRecipient]

    public init(to: [DraftRecipient], cc: [DraftRecipient], bcc: [DraftRecipient]) {
        self.to = to
        self.cc = cc
        self.bcc = bcc
    }
}

extension MailtoLink {
    /// The recipients as the composer stores them, each address checked
    /// by the same parser its token fields use. An address the parser
    /// refuses, or one that is not exactly one mailbox, refuses the
    /// whole link: a link is never opened with fewer recipients than it
    /// named.
    public func checkedRecipients(source: any RecipientSource) async throws -> MailtoRecipients {
        MailtoRecipients(
            to: try await Self.check(to, source: source),
            cc: try await Self.check(cc, source: source),
            bcc: try await Self.check(bcc, source: source))
    }

    private static func check(
        _ addresses: [String], source: any RecipientSource
    ) async throws -> [DraftRecipient] {
        var recipients: [DraftRecipient] = []
        for address in addresses {
            let parsed = try await source.parseDraftRecipients(text: address)
            guard parsed.count == 1 else { throw MailtoLinkError.unusableAddress }
            recipients.append(parsed[0])
        }
        return recipients
    }
}

/// Why a `mailto:` URL is refused. The text never repeats the link's
/// own content.
public enum MailtoLinkError: Error, Sendable, Equatable {
    case notMailto
    case urlTooLong
    case tooManyRecipients
    case subjectTooLong
    case bodyTooLarge
    case invalidEncoding
    /// The composer's parser refused an address, or answered more than
    /// one mailbox for it.
    case unusableAddress
}

extension MailtoLinkError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notMailto: "This isn't an email link."
        case .urlTooLong: "This email link is too long to open."
        case .tooManyRecipients: "This email link names more than 100 recipients."
        case .subjectTooLong: "This email link's subject is too long."
        case .bodyTooLarge: "This email link's message is too long."
        case .invalidEncoding: "This email link's text isn't valid UTF-8."
        case .unusableAddress: "This email link names an address Sweetbriar can't use."
        }
    }
}
