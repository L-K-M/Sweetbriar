// The send-off (docs/design/postmark.md): while the core holds a send
// for its undo window, the compose window shows the letter as an
// addressed, postmarked envelope instead of a frozen editor. This file
// holds what the envelope says. Nothing here draws.

import AppKit
import SweetbriarBridge

/// The facts of one send, frozen when its hold began. The envelope
/// prints exactly these, so the seven seconds of Undo show who the
/// letter is from, who gets it and what it is about.
struct SendOffLetter: Equatable {
    struct Party: Equatable {
        var name: String
        var address: String

        /// One line for this party: the name with its address, or the
        /// address alone.
        var line: String { name.isEmpty ? address : "\(name) <\(address)>" }

        /// The shortest thing to call this party: the name, or the
        /// address of someone who has none.
        var label: String { name.isEmpty ? address : name }

        /// `line` as the envelope prints it: a name in a right-to-left
        /// script keeps its own direction beside the address.
        var printedLine: String {
            name.isEmpty ? address : "\(BidiText.isolated(name)) <\(address)>"
        }

        /// `label` as the envelope prints it.
        var printedLabel: String { BidiText.isolated(label) }
    }

    var accountName: String
    var monogram: String
    var sender: Party
    /// To, then Cc. Bcc is not printed, as in the Out Box (spec/08).
    var recipients: [Party]
    var subject: String
    var attachmentCount: Int
    var struckAt: Date
    /// Varies the strike from one send to the next.
    var seed: UInt64

    init(
        accountName: String, monogram: String, sender: Party, recipients: [Party], subject: String,
        attachmentCount: Int, struckAt: Date, seed: UInt64
    ) {
        self.accountName = accountName
        self.monogram = monogram
        self.sender = sender
        self.recipients = recipients
        self.subject = subject
        self.attachmentCount = attachmentCount
        self.struckAt = struckAt
        self.seed = seed
    }

    /// The letter a compose window is sending: its resolved identity and
    /// the content of the revision the attempt froze.
    init(
        identity: ComposeIdentity, monogram: String, content: DraftContent, attemptId: String,
        struckAt: Date = Date()
    ) {
        func party(_ recipient: DraftRecipient) -> Party {
            Party(name: recipient.name ?? "", address: recipient.address)
        }
        self.init(
            accountName: identity.accountName, monogram: monogram,
            sender: Party(name: identity.displayName, address: identity.email),
            recipients: (content.to + content.cc).map(party), subject: content.subject,
            attachmentCount: content.attachments.count, struckAt: struckAt,
            seed: Self.seed(for: attemptId))
    }

    /// FNV-1a over the attempt id: stable for one attempt, different for
    /// the next, and independent of the process's hash seed.
    static func seed(for text: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return hash
    }

    /// Everyone after the first recipient, on the one line the envelope
    /// has for them. A single other keeps their address when `fits`
    /// allows it; several are named, as many as fit, and the rest are
    /// counted: "Nadia Brandt, Tomás Okafor and 2 more". The first
    /// recipient is never dropped from this line, so the count is never
    /// the only thing it says. Names in right-to-left scripts are
    /// isolated, so each keeps its direction among the others.
    func othersLine(fits: (String) -> Bool) -> String? {
        let others = recipients.dropFirst().map { $0 }
        guard let first = others.first else { return nil }
        if others.count == 1 { return fits(first.printedLine) ? first.printedLine : first.printedLabel }
        let names = others.map(\.printedLabel)
        let everyone = names.joined(separator: ", ")
        if fits(everyone) { return everyone }
        func counted(_ shown: Int) -> String {
            names.prefix(shown).joined(separator: ", ") + " and \(names.count - shown) more"
        }
        var shown = names.count - 1
        while shown > 1, !fits(counted(shown)) { shown -= 1 }
        return counted(shown)
    }

    /// "1 attachment", "3 attachments", or nothing.
    var attachmentLine: String? {
        switch attachmentCount {
        case ..<1: nil
        case 1: "1 attachment"
        default: "\(attachmentCount) attachments"
        }
    }

    /// The subject as the envelope prints it.
    var subjectLine: String { subject.isEmpty ? "No Subject" : subject }

    /// The sending address's domain, for the postmark's lower arc; empty
    /// when the address has none.
    var senderDomain: String {
        guard let at = sender.address.lastIndex(of: "@") else { return "" }
        return String(sender.address[sender.address.index(after: at)...])
    }

    /// How the die landed: a few degrees off square and a point or two
    /// off its mark, as a hand stamp does. Derived from the seed, so one
    /// attempt always looks the same.
    struct Strike: Equatable {
        /// Radians, counter-clockwise.
        var angle: CGFloat
        var offset: CGSize
    }

    static let largestStrikeAngle: CGFloat = 7 * .pi / 180
    static let largestStrikeOffset: CGFloat = 2.5

    var strike: Strike {
        var random = SplitMix64(seed: seed)
        let angle = (random.unit() * 2 - 1) * Self.largestStrikeAngle
        let dx = (random.unit() * 2 - 1) * Self.largestStrikeOffset
        let dy = (random.unit() * 2 - 1) * Self.largestStrikeOffset
        return Strike(angle: angle, offset: CGSize(width: dx, height: dy))
    }

    /// What VoiceOver reads for the envelope.
    var accessibilityLabel: String {
        var parts = ["Envelope from \(sender.line), \(accountName)"]
        if let first = recipients.first {
            let others = recipients.count - 1
            parts.append(
                others > 0 ? "To \(first.line) and \(others) more" : "To \(first.line)")
        }
        parts.append("Subject: \(subjectLine)")
        if let attachmentLine { parts.append(attachmentLine) }
        return parts.joined(separator: ". ")
    }

    /// The one announcement a send posts, naming the account first.
    func announcement(seconds: Int) -> String {
        var text = "Sending as \(accountName), \(sender.address)"
        if let first = recipients.first {
            let others = recipients.count - 1
            text += others > 0 ? ", to \(first.line) and \(others) more" : ", to \(first.line)"
        }
        return text + ", in \(seconds) seconds. Undo is available."
    }
}

/// Right-to-left text on the envelope. A line that joins a name to
/// other text ("Work · <name>", "<name> <address>", a list of names)
/// would let the bidirectional algorithm reorder the parts around a
/// Hebrew or Arabic name; a first-strong isolate keeps the name one run
/// in its own direction. Text without right-to-left characters is left
/// exactly as it was.
enum BidiText {
    static func isolated(_ text: String) -> String {
        guard containsRightToLeft(text) else { return text }
        return "\u{2068}\(text)\u{2069}"
    }

    /// Whether `text` has a character of a right-to-left script:
    /// Hebrew, Arabic, Syriac, Thaana, N'Ko and their neighbors in the
    /// Basic Multilingual Plane, their presentation forms, and the
    /// supplementary planes' right-to-left blocks.
    static func containsRightToLeft(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF, 0x10800...0x10FFF, 0x1E800...0x1EFFF:
                true
            default:
                false
            }
        }
    }
}

/// A small deterministic generator: the strike and the ink's grain must
/// not change when a window redraws.
struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state = state &+ 0x9e37_79b9_7f4a_7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
        z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
        return z ^ (z >> 31)
    }

    /// A value in 0..<1.
    mutating func unit() -> CGFloat {
        CGFloat(next() >> 11) / CGFloat(1 << 53)
    }
}
