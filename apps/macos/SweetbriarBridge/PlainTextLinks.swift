// The addresses a plain-text message spells out (spec/08 "Reader",
// Plain text). Only one written with its scheme counts: guessing that
// "report.zip" or "example.org" is a link would make the reader say
// something the sender didn't.

import Foundation

public enum PlainTextLinks {
    public struct Link: Equatable, Sendable {
        /// The address in the message, as an `NSString` range.
        public let range: NSRange
        public let url: URL
    }

    /// The most links one message gets; the rest stay text.
    static let limit = 2_000

    /// A scheme and what follows it up to a space, an angle bracket or a
    /// double quote. A backslash and an invisible character end it too:
    /// the first is read differently by different browsers, and the
    /// second lets an address look like another.
    private static let pattern = try? NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}])(?:https?://|mailto:)[^\s<>"\\\p{C}]+"#,
        options: .caseInsensitive)

    /// The links in `text`, in order.
    public static func find(in text: String) -> [Link] {
        guard let pattern else { return [] }
        let source = text as NSString
        var links: [Link] = []
        pattern.enumerateMatches(
            in: text, range: NSRange(location: 0, length: source.length)
        ) { match, _, stop in
            guard let match else { return }
            let written = withoutSentence(source.substring(with: match.range))
            guard let url = URL(string: written), isComplete(url) else { return }
            links.append(
                Link(
                    range: NSRange(
                        location: match.range.location, length: (written as NSString).length),
                    url: url))
            if links.count == limit { stop.pointee = true }
        }
        return links
    }

    /// `address` without the punctuation of the sentence around it. A
    /// closing bracket belongs to the address only if it opened there.
    private static func withoutSentence(_ address: String) -> String {
        let brackets: [Character: Character] = [")": "(", "]": "[", "}": "{"]
        var address = Substring(address)
        // Counted once: a sender can write a line of nothing but brackets.
        var counts: [Character: Int] = [:]
        for character in address { counts[character, default: 0] += 1 }
        while let last = address.last {
            if let open = brackets[last] {
                guard counts[last, default: 0] > counts[open, default: 0] else { break }
                counts[last, default: 0] -= 1
            } else if !".,;:!?'’”»…*_".contains(last) {
                break
            }
            address.removeLast()
        }
        return String(address)
    }

    private static func isComplete(_ url: URL) -> Bool {
        if url.scheme?.lowercased() == "mailto" {
            return url.absoluteString.dropFirst("mailto:".count).contains("@")
        }
        return url.host()?.isEmpty == false
    }
}
