// The send-off (docs/design/postmark.md): while the core holds a send
// for its undo window, the compose window shows the letter as an
// addressed, postmarked envelope instead of a frozen editor. This file
// holds what the envelope says and the colors it is made of. Nothing
// here draws.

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
    /// the only thing it says.
    func othersLine(fits: (String) -> Bool) -> String? {
        let others = recipients.dropFirst().map { $0 }
        guard let first = others.first else { return nil }
        if others.count == 1 { return fits(first.line) ? first.line : first.label }
        let names = others.map(\.label)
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

/// The envelope's colors. They are the sending identity's own tokens,
/// so paper, ink and stamp keep the contrast the core solved (spec/08
/// "Colors"): the foreground reaches 4.5:1 on the strip fill, and the
/// marker's ink 4.5:1 on the marker.
struct SendOffPalette: Equatable {
    /// The envelope's stock: the identity strip's fill.
    var paper: NSColor
    /// Addresses and the postmark.
    var ink: NSColor
    /// The postage stamp: the account marker, with its monogram's ink.
    var stamp: NSColor
    var stampInk: NSColor
    /// What the envelope lies on: Color Wash's stops, else the window's
    /// own background.
    var deskTop: NSColor
    var deskBottom: NSColor
    /// The envelope's edge under Increase Contrast and Differentiate
    /// Without Color.
    var outline: NSColor?
    var isDark: Bool

    /// The least contrast at which the postmark still shows on the
    /// stamp: WCAG's measure for a graphic.
    static let leastOverprintContrast: CGFloat = 3

    /// The postmark's ink where it crosses the stamp. White ink shows on
    /// a dark envelope but not on a bright stamp, so there the mark
    /// takes the stamp's own ink, which the core solved against the
    /// marker. The paper's ink is kept where it still stands out from
    /// the stamp once it has dried, which is thinner than it went on.
    var overprintInk: NSColor {
        Self.contrast(Self.dried(ink, over: stamp), stamp) >= Self.leastOverprintContrast ? ink : stampInk
    }

    /// The mark's ink on the paper once dry: it goes on darker than it
    /// stays.
    var driedInk: NSColor { ink.withAlphaComponent(isDark ? 0.94 : 0.84) }

    /// A dried stroke of `ink` as it looks on an opaque `surface`.
    static func dried(_ ink: NSColor, over surface: NSColor) -> NSColor {
        let alpha = ink.usingColorSpace(.sRGB)?.alphaComponent ?? 1
        return flattened(ink.withAlphaComponent(alpha * InkPlate.driedStrength), over: surface)
    }

    /// `top` as it looks over an opaque `bottom`: the system's label
    /// color is translucent.
    static func flattened(_ top: NSColor, over bottom: NSColor) -> NSColor {
        guard let a = top.usingColorSpace(.sRGB), let b = bottom.usingColorSpace(.sRGB) else { return top }
        let alpha = a.alphaComponent
        return NSColor(
            srgbRed: a.redComponent * alpha + b.redComponent * (1 - alpha),
            green: a.greenComponent * alpha + b.greenComponent * (1 - alpha),
            blue: a.blueComponent * alpha + b.blueComponent * (1 - alpha), alpha: 1)
    }

    /// The WCAG contrast ratio of two colors, taken as opaque sRGB.
    static func contrast(_ first: NSColor, _ second: NSColor) -> CGFloat {
        func luminance(_ color: NSColor) -> CGFloat {
            guard let srgb = color.usingColorSpace(.sRGB) else { return 0 }
            func linear(_ value: CGFloat) -> CGFloat {
                value <= 0.03928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(srgb.redComponent) + 0.7152 * linear(srgb.greenComponent)
                + 0.0722 * linear(srgb.blueComponent)
        }
        let lighter = max(luminance(first), luminance(second))
        let darker = min(luminance(first), luminance(second))
        return (lighter + 0.05) / (darker + 0.05)
    }

    @MainActor
    static func resolve(
        content: IdentityStripView.Content, mode: ComposeCueMode?, appearance: NSAppearance,
        increaseContrast: Bool, differentiate: Bool
    ) -> SendOffPalette {
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        var window = NSColor.white
        var page = NSColor.white
        var label = NSColor.black
        appearance.performAsCurrentDrawingAppearance {
            window = NSColor.windowBackgroundColor.usingColorSpace(.sRGB) ?? window
            page = NSColor.textBackgroundColor.usingColorSpace(.sRGB) ?? page
            label = NSColor.labelColor.usingColorSpace(.sRGB) ?? label
        }
        guard case .identity(_, _, let tokens) = content else {
            // No resolved identity sends nothing; this is a neutral
            // envelope for a preview without one.
            return SendOffPalette(
                paper: page, ink: label, stamp: label, stampInk: page, deskTop: window,
                deskBottom: window, outline: increaseContrast || differentiate ? label : nil, isDark: dark)
        }
        let variant = dark ? tokens.dark : tokens.light
        let edged = increaseContrast || differentiate
        if mode == .minimal {
            // Minimal reduces only the color: the stamp stays the one
            // colored part, as the strip's monogram does.
            return SendOffPalette(
                paper: page, ink: label, stamp: appearanceColor(variant.markerSrgb),
                stampInk: appearanceColor(variant.markerInkSrgb), deskTop: window, deskBottom: window,
                outline: edged ? label : nil, isDark: dark)
        }
        let washed = mode == .wash && !increaseContrast
        return SendOffPalette(
            paper: appearanceColor(variant.stripSrgb), ink: appearanceColor(variant.foregroundSrgb),
            stamp: appearanceColor(variant.markerSrgb), stampInk: appearanceColor(variant.markerInkSrgb),
            deskTop: washed ? appearanceColor(variant.washTopSrgb) : window,
            deskBottom: washed ? appearanceColor(variant.washBottomSrgb) : window,
            outline: edged ? appearanceColor(variant.outlineSrgb) : nil, isDark: dark)
    }
}
