// Whether a message says that something is attached (spec/08 "Sending"),
// so that Send can ask when nothing is. It reads only what the author
// wrote: a quote, a forwarded message and a signature mention files that
// are none of this message's business.

import Foundation

public enum AttachmentMention {
    /// English, German and French, by phrases that announce a file. A
    /// missed one costs nothing, while a wrong question teaches people to
    /// click it away.
    private static let pattern = try? NSRegularExpression(
        pattern: #"""
            (?<!\p{L})(?:
              attached(?!\s+to\b) | (?:I|we)(?:\s+(?:have|am|are)|['’](?:ve|m|re))?\s+attach(?:ing)?
              | (?:see|find|in)\s+(?:the|my|our)?\s*(?:attachment|enclosed)
              | anbei | angehängt\p{L}* | beigefügt\p{L}* | (?:im|den)\s+Anhang | in\s+der\s+Anlage
              | ci-joint\p{L}* | en\s+pi[èe]ce\s+jointe
            )(?!\p{L})
            """#,
        options: [.caseInsensitive, .allowCommentsAndWhitespace])

    /// Whether `body` announces a file, leaving out `signature`.
    public static func isIn(_ body: String, signature: String?) -> Bool {
        var written = body
        if let signature, !signature.isEmpty {
            written = written.replacingOccurrences(of: signature, with: "")
        }
        var own: [Substring] = []
        for line in written.split(separator: "\n", omittingEmptySubsequences: false) {
            // What follows was written by someone else.
            if line.hasPrefix("-----") || line == "-- " { break }
            if !line.drop(while: \.isWhitespace).hasPrefix(">") { own.append(line) }
        }
        let text = own.joined(separator: "\n")
        let range = NSRange(location: 0, length: (text as NSString).length)
        return pattern?.firstMatch(in: text, range: range) != nil
    }
}
