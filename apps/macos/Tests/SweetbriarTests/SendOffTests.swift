// The send-off (docs/design/postmark.md): what the envelope says, the
// colors it is made of, how its postmark dries, and how a compose window
// shows a held send as an envelope, takes it back on Undo Send and lets
// it go when the hold ends.

#if canImport(Sweetbriar)
@testable import Sweetbriar
#endif
#if canImport(AppKit)
import AppKit
import Foundation
import SweetbriarBridge
import Testing

// The core's own tokens for four palette colors
// (`SrgbColor::derive_tokens`). Orange is here for its bright Dark Mode
// marker, which white ink does not show on.
private let blueTokens = AppearanceTokens(
    light: AppearanceVariant(
        markerSrgb: "#0072b2", stripSrgb: "#b7ddfd", foregroundSrgb: "#000000", outlineSrgb: "#005b90",
        washTopSrgb: "#daeeff", washBottomSrgb: "#f6fbff", markerInkSrgb: "#ffffff"),
    dark: AppearanceVariant(
        markerSrgb: "#1a7ebe", stripSrgb: "#04314e", foregroundSrgb: "#ffffff", outlineSrgb: "#98d1ff",
        washTopSrgb: "#142b3d", washBottomSrgb: "#151b21", markerInkSrgb: "#000000"))
private let greenTokens = AppearanceTokens(
    light: AppearanceVariant(
        markerSrgb: "#008b65", stripSrgb: "#b3e5ce", foregroundSrgb: "#000000", outlineSrgb: "#006549",
        washTopSrgb: "#d3f4e5", washBottomSrgb: "#f3fdf8", markerInkSrgb: "#000000"),
    dark: AppearanceVariant(
        markerSrgb: "#009e73", stripSrgb: "#003726", foregroundSrgb: "#ffffff", outlineSrgb: "#67e1b2",
        washTopSrgb: "#0f3023", washBottomSrgb: "#141d19", markerInkSrgb: "#000000"))
private let vermilionTokens = AppearanceTokens(
    light: AppearanceVariant(
        markerSrgb: "#c55600", stripSrgb: "#faccb6", foregroundSrgb: "#000000", outlineSrgb: "#903d00",
        washTopSrgb: "#ffe5d9", washBottomSrgb: "#fff9f6", markerInkSrgb: "#000000"),
    dark: AppearanceVariant(
        markerSrgb: "#d55e00", stripSrgb: "#49210a", foregroundSrgb: "#ffffff", outlineSrgb: "#ffbb98",
        washTopSrgb: "#3b2215", washBottomSrgb: "#211915", markerInkSrgb: "#000000"))
private let orangeTokens = AppearanceTokens(
    light: AppearanceVariant(
        markerSrgb: "#a26e00", stripSrgb: "#eed3ac", foregroundSrgb: "#000000", outlineSrgb: "#754f00",
        washTopSrgb: "#fbe8ce", washBottomSrgb: "#fff9f1", markerInkSrgb: "#000000"),
    dark: AppearanceVariant(
        markerSrgb: "#e69f00", stripSrgb: "#3f2900", foregroundSrgb: "#ffffff", outlineSrgb: "#ffbf56",
        washTopSrgb: "#35260d", washBottomSrgb: "#1f1a13", markerInkSrgb: "#000000"))
private let everyTokens = [blueTokens, greenTokens, vermilionTokens, orangeTokens]

@MainActor private let light = NSAppearance(named: .aqua)!
@MainActor private let dark = NSAppearance(named: .darkAqua)!

private func party(_ name: String, _ address: String) -> SendOffLetter.Party {
    SendOffLetter.Party(name: name, address: address)
}

private let jonas = party("Jonas Weber", "jonas.weber@halvorsen-partners.example")
private let nadia = party("Nadia Brandt", "nadia@brandt.example")
private let tomas = party("Tomás Okafor", "tomas@okafor.example")
private let bookings = party("Riverside Bookings", "bookings@riversideclimbing.example")
private let nameless = party("", "accounts@fernhillgarage.example")

/// 13 December 2026, 22:24 UTC.
private let struck = Date(timeIntervalSince1970: 1_797_200_640)

private func letter(
    to recipients: [SendOffLetter.Party] = [jonas], subject: String = "Site visit on Thursday",
    attachments: Int = 0, attempt: String = "attempt-1"
) -> SendOffLetter {
    SendOffLetter(
        accountName: "Work", monogram: "W",
        sender: party("Mara Lindqvist", "mara.lindqvist@northfieldsurvey.example"), recipients: recipients,
        subject: subject, attachmentCount: attachments, struckAt: struck,
        seed: SendOffLetter.seed(for: attempt))
}

/// "#rrggbb" for an opaque color.
private func hex(_ color: NSColor) -> String {
    guard let srgb = color.usingColorSpace(.sRGB) else { return "?" }
    func byte(_ value: CGFloat) -> Int { Int((value * 255).rounded()) }
    return String(
        format: "#%02x%02x%02x", byte(srgb.redComponent), byte(srgb.greenComponent), byte(srgb.blueComponent))
}

/// `top` as it looks over `bottom`: system label colors are translucent.
private func flattened(_ top: NSColor, over bottom: NSColor) -> NSColor {
    SendOffPalette.flattened(top, over: bottom)
}

@MainActor
private func palette(
    _ tokens: AppearanceTokens, _ mode: ComposeCueMode?, _ appearance: NSAppearance,
    increaseContrast: Bool = false, differentiate: Bool = false
) -> SendOffPalette {
    SendOffPalette.resolve(
        content: .identity(label: "Work", monogram: "W", tokens: tokens), mode: mode, appearance: appearance,
        increaseContrast: increaseContrast, differentiate: differentiate)
}

@Suite struct SendOffLetterTests {
    @Test func theEnvelopeIsAddressedToToAndCcButNeverBcc() {
        let identity = ComposeIdentity(
            identityId: "identity", accountId: "account", accountName: "Work", accountKind: .proton,
            email: "mara.lindqvist@northfieldsurvey.example", displayName: "Mara Lindqvist", replyTo: nil,
            signatureSource: nil, isDefault: true, sendable: .validated, revision: 1)
        let content = DraftContent(
            identityId: "identity", format: .plain, plainFlowed: true, subject: "Site visit",
            to: [DraftRecipient(address: jonas.address, name: jonas.name)],
            cc: [DraftRecipient(address: nameless.address, name: nil)],
            bcc: [DraftRecipient(address: "hidden@example.test", name: "Hidden")], bodySource: "",
            attachments: [])
        let sent = SendOffLetter(identity: identity, monogram: "W", content: content, attemptId: "attempt-1")

        #expect(sent.recipients == [jonas, nameless])
        #expect(sent.accountName == "Work")
        #expect(sent.sender == party("Mara Lindqvist", "mara.lindqvist@northfieldsurvey.example"))
        #expect(!sent.accessibilityLabel.contains("hidden@example.test"))
        #expect(!sent.announcement(seconds: 7).contains("hidden@example.test"))
    }

    @Test func oneOtherRecipientKeepsTheirAddressWhenItFits() {
        let pair = letter(to: [jonas, nadia])
        #expect(pair.othersLine(fits: { _ in true }) == "Nadia Brandt <nadia@brandt.example>")
        #expect(pair.othersLine(fits: { $0.count <= 20 }) == "Nadia Brandt")
        #expect(letter(to: [jonas]).othersLine(fits: { _ in true }) == nil)
        #expect(letter(to: []).othersLine(fits: { _ in true }) == nil)
    }

    @Test func severalOthersAreNamedAndTheRestCounted() {
        let many = letter(to: [jonas, nadia, tomas, bookings, nameless])

        #expect(
            many.othersLine(fits: { _ in true })
                == "Nadia Brandt, Tomás Okafor, Riverside Bookings, accounts@fernhillgarage.example")
        #expect(many.othersLine(fits: { $0.count <= 60 }) == "Nadia Brandt, Tomás Okafor, Riverside Bookings and 1 more")
        #expect(many.othersLine(fits: { $0.count <= 40 }) == "Nadia Brandt, Tomás Okafor and 2 more")
        #expect(many.othersLine(fits: { $0.count <= 30 }) == "Nadia Brandt and 3 more")
        // However little room there is, the line names someone before
        // it counts the rest.
        #expect(many.othersLine(fits: { _ in false }) == "Nadia Brandt and 3 more")
    }

    @Test func theStrikeIsOneAttemptsOwnAndStaysSmall() {
        let first = letter(attempt: "attempt-1")
        #expect(first.strike == letter(attempt: "attempt-1").strike)

        var angles: Set<Int> = []
        for index in 0..<40 {
            let strike = letter(attempt: "attempt-\(index)").strike
            #expect(abs(strike.angle) <= SendOffLetter.largestStrikeAngle)
            #expect(abs(strike.offset.width) <= SendOffLetter.largestStrikeOffset)
            #expect(abs(strike.offset.height) <= SendOffLetter.largestStrikeOffset)
            angles.insert(Int((strike.angle * 10_000).rounded()))
        }
        // Different sends are struck differently.
        #expect(angles.count > 30)
    }

    @Test func theAnnouncementNamesTheAccountBeforeAnythingElse() {
        #expect(
            letter(to: [jonas, nadia, tomas]).announcement(seconds: 7)
                == "Sending as Work, mara.lindqvist@northfieldsurvey.example, to Jonas Weber "
                + "<jonas.weber@halvorsen-partners.example> and 2 more, in 7 seconds. Undo is available.")
        #expect(
            letter(to: [nameless]).announcement(seconds: 5)
                == "Sending as Work, mara.lindqvist@northfieldsurvey.example, to "
                + "accounts@fernhillgarage.example, in 5 seconds. Undo is available.")
    }

    @Test func theEnvelopeReadsAsOneElement() {
        #expect(
            letter(to: [jonas, nadia], subject: "", attachments: 2).accessibilityLabel
                == "Envelope from Mara Lindqvist <mara.lindqvist@northfieldsurvey.example>, Work. "
                + "To Jonas Weber <jonas.weber@halvorsen-partners.example> and 1 more. "
                + "Subject: No Subject. 2 attachments")
        #expect(letter(attachments: 1).attachmentLine == "1 attachment")
        #expect(letter().attachmentLine == nil)
        #expect(letter().senderDomain == "northfieldsurvey.example")
    }

    @Test func aRightToLeftNameKeepsItsOwnDirectionOnTheEnvelope() {
        let hebrew = party("נדיה ברנדט", "nadia@brandt.example")
        let arabic = party("ليلى حداد", "layla@haddad.example")
        let mixed = letter(to: [jonas, hebrew, tomas, arabic])
        // Each right-to-left name is one isolated run among the others;
        // Latin names print exactly as before.
        #expect(
            mixed.othersLine(fits: { _ in true })
                == "\u{2068}נדיה ברנדט\u{2069}, Tomás Okafor, \u{2068}ليلى حداد\u{2069}")
        #expect(
            letter(to: [jonas, hebrew]).othersLine(fits: { _ in true })
                == "\u{2068}נדיה ברנדט\u{2069} <nadia@brandt.example>")
        // VoiceOver hears the names as they are written.
        #expect(!mixed.accessibilityLabel.contains("\u{2068}"))
        #expect(!mixed.announcement(seconds: 7).contains("\u{2068}"))
    }

    @Test func onlyRightToLeftTextIsIsolated() {
        #expect(BidiText.containsRightToLeft("עבודה"))
        #expect(BidiText.containsRightToLeft("عمل"))
        #expect(BidiText.containsRightToLeft("Work עבודה"))
        #expect(!BidiText.containsRightToLeft("Tomás Okafor"))
        #expect(!BidiText.containsRightToLeft("仕事 🧗"))
        #expect(BidiText.isolated("Work") == "Work")
        #expect(BidiText.isolated("עבודה") == "\u{2068}עבודה\u{2069}")
    }
}

@Suite @MainActor struct SendOffPaletteTests {
    @Test func colorWashMakesTheEnvelopeOfTheStripAndTheDeskOfTheWash() {
        let colors = palette(blueTokens, .wash, light)
        #expect(hex(colors.paper) == "#b7ddfd")
        #expect(hex(colors.ink) == "#000000")
        #expect(hex(colors.stamp) == "#0072b2")
        #expect(hex(colors.stampInk) == "#ffffff")
        #expect(hex(colors.deskTop) == "#daeeff")
        #expect(hex(colors.deskBottom) == "#f6fbff")
        #expect(colors.outline == nil)
        #expect(!colors.isDark)
    }

    @Test func darkModeTakesTheDarkTokens() {
        let colors = palette(blueTokens, .wash, dark)
        #expect(hex(colors.paper) == "#04314e")
        #expect(hex(colors.ink) == "#ffffff")
        #expect(hex(colors.stamp) == "#1a7ebe")
        #expect(hex(colors.deskTop) == "#142b3d")
        #expect(colors.isDark)
    }

    @Test func standardAndStrongKeepTheEnvelopeButNotTheWash() {
        for mode in [ComposeCueMode.standard, .strong] {
            let colors = palette(greenTokens, mode, light)
            #expect(hex(colors.paper) == "#b3e5ce")
            #expect(hex(colors.deskTop) != "#d3f4e5")
            #expect(hex(colors.deskTop) == hex(colors.deskBottom))
        }
    }

    @Test func minimalLeavesOnlyTheStampColored() {
        let colors = palette(vermilionTokens, .minimal, light)
        #expect(hex(colors.paper) != "#faccb6")
        #expect(hex(colors.stamp) == "#c55600")
        #expect(hex(colors.stampInk) == "#000000")
        #expect(hex(colors.deskTop) == hex(colors.deskBottom))
    }

    @Test func increaseContrastDropsTheWashAndEdgesTheEnvelope() {
        let contrasted = palette(blueTokens, .wash, light, increaseContrast: true)
        #expect(hex(contrasted.deskTop) != "#daeeff")
        #expect(contrasted.outline.map(hex) == "#005b90")

        // Differentiate Without Color edges it too, and keeps the wash.
        let differentiated = palette(blueTokens, .wash, light, differentiate: true)
        #expect(hex(differentiated.deskTop) == "#daeeff")
        #expect(differentiated.outline != nil)
    }

    @Test func anEnvelopeWithoutAnIdentityIsNeutral() {
        let colors = SendOffPalette.resolve(
            content: .unavailable(label: "No sending identity"), mode: .wash, appearance: light,
            increaseContrast: false, differentiate: false)
        #expect(hex(colors.deskTop) == hex(colors.deskBottom))
        #expect(SendOffPalette.contrast(flattened(colors.ink, over: colors.paper), colors.paper) >= 4.5)
    }

    @Test func everyEnvelopeKeepsItsInkReadable() {
        for tokens in everyTokens {
            for appearance in [light, dark] {
                for mode in [ComposeCueMode.wash, .standard, .strong, .minimal] {
                    let colors = palette(tokens, mode, appearance)
                    let ink = flattened(colors.ink, over: colors.paper)
                    // Addresses on the paper, the monogram on the stamp,
                    // and the mark where it crosses the stamp.
                    #expect(SendOffPalette.contrast(ink, colors.paper) >= 4.5)
                    #expect(SendOffPalette.contrast(colors.stampInk, colors.stamp) >= 4.5)
                    // The mark is judged as it ends up: dry, and thinner
                    // than it went on.
                    let least = SendOffPalette.leastOverprintContrast
                    let onPaper = SendOffPalette.dried(colors.driedInk, over: colors.paper)
                    #expect(SendOffPalette.contrast(onPaper, colors.paper) >= least)
                    let onStamp = SendOffPalette.contrast(
                        SendOffPalette.dried(colors.overprintInk, over: colors.stamp), colors.stamp)
                    #expect(
                        onStamp >= least,
                        "\(hex(colors.overprintInk)) dries to \(onStamp) on \(hex(colors.stamp)), \(mode)")
                }
            }
        }
    }

    @Test func aStampTheInkWouldBeLostOnIsCrossedInItsOwnInk() {
        // Black ink still shows on the green stamp once dry, and stays.
        let green = palette(greenTokens, .wash, light)
        #expect(hex(green.overprintInk) == hex(green.ink))
        // White ink would be lost on Dark Mode's orange, so the mark
        // crosses that stamp in the stamp's black.
        let orange = palette(orangeTokens, .wash, dark)
        #expect(SendOffPalette.contrast(orange.ink, orange.stamp) < SendOffPalette.leastOverprintContrast)
        #expect(hex(orange.overprintInk) == "#000000")
        // Black shows on the blue stamp while wet but not once it has
        // dried, so there the mark is the stamp's white from the start.
        let blue = palette(blueTokens, .minimal, light)
        #expect(
            SendOffPalette.contrast(flattened(blue.ink, over: blue.stamp), blue.stamp)
                >= SendOffPalette.leastOverprintContrast)
        #expect(hex(blue.overprintInk) == "#ffffff")
    }

    @Test func contrastIsWcagsRatio() {
        #expect(abs(SendOffPalette.contrast(.white, .black) - 21) < 0.01)
        #expect(abs(SendOffPalette.contrast(.black, .white) - 21) < 0.01)
        #expect(SendOffPalette.contrast(.white, .white) == 1)
    }
}

@Suite @MainActor struct PostmarkInkTests {
    private func coverage(scale: CGFloat = 1) throws -> InkCoverage {
        try #require(
            PostmarkDie.coverage(
                text: PostmarkText(
                    top: "WORK", bottom: "NORTHFIELDSURVEY.EXAMPLE", time: "22:24", day: "13 DEC", year: "2026"),
                cancellation: .waves, height: 104, scale: scale))
    }

    @Test func thePostmarkSaysTheAccountTheDomainAndTheTime() {
        let text = PostmarkText(
            letter: letter(), locale: Locale(identifier: "en_GB"), timeZone: TimeZone(identifier: "UTC")!)
        #expect(text.top == "WORK")
        #expect(text.bottom == "NORTHFIELDSURVEY.EXAMPLE")
        #expect(text.time == "22:24")
        #expect(text.day == "13 DEC")
        #expect(text.year == "2026")
    }

    @Test func anAccountKeepsItsCancellation() {
        #expect(PostmarkDie.cancellation(for: "Work") == PostmarkDie.cancellation(for: "Work"))
        let shapes = ["Work", "Personal", "Climbing Club", "Family", "Shop", "Studio", "Invoices", "Lab"].map {
            PostmarkDie.cancellation(for: $0)
        }
        // Names differ in shape as well as in color.
        #expect(shapes.contains(.waves))
        #expect(shapes.contains(.bars))
    }

    @Test func theDieIsItsRingAndItsCancellation() throws {
        let die = try coverage()
        #expect(die.height == 104)
        #expect(die.width == Int((104 * PostmarkDie.aspect).rounded()))
        #expect(die.bytes.count == die.width * die.height)

        func inked(columns: Range<Int>) -> Int {
            var count = 0
            for row in 0..<die.height {
                for column in columns where die.bytes[row * die.width + column] > 127 { count += 1 }
            }
            return count
        }
        // Ink in the ring, and ink in the cancellation to its right.
        #expect(inked(columns: 0..<die.height) > 600)
        #expect(inked(columns: (die.height + 12)..<die.width) > 300)
        // The same die at twice the density.
        let fine = try coverage(scale: 2)
        #expect(fine.height == 208)
        #expect(fine.width == die.width * 2)
    }

    @Test func theInkDriesInBandsOfEqualShare() throws {
        let die = try coverage(scale: 2)
        let plate = InkPlate(coverage: die, ringDiameter: die.height, seed: 7)
        var counts = [Int](repeating: 0, count: InkPlate.bandCount)
        var total = 0
        for index in plate.wet.indices where plate.wet[index] > 127 {
            #expect(Int(plate.band[index]) < InkPlate.bandCount)
            counts[Int(plate.band[index])] += 1
            total += 1
        }
        // An even pace through the hold: no band holds much more or
        // much less than its fourteenth of the ink.
        let share = Double(total) / Double(InkPlate.bandCount)
        for count in counts {
            #expect(Double(count) > share * 0.5)
            #expect(Double(count) < share * 1.6)
        }
    }

    @Test func thinStrokesDryBeforeTheHeavyRing() throws {
        let die = try coverage(scale: 2)
        let plate = InkPlate(coverage: die, ringDiameter: die.height, seed: 7)
        let radius = Double(die.height) / 2

        // The time and the year are the finest lettering, the
        // cancellation's lines are of middling weight, and the outer
        // ring is the heaviest stroke on the die.
        var small = (sum: 0, count: 0)
        var lines = (sum: 0, count: 0)
        var ring = (sum: 0, count: 0)
        for row in 0..<die.height {
            for column in 0..<die.width where plate.wet[row * die.width + column] > 127 {
                let band = Int(plate.band[row * die.width + column])
                if column > die.height + 12 {
                    lines.sum += band
                    lines.count += 1
                    continue
                }
                let distance = (pow(Double(column) + 0.5 - radius, 2) + pow(Double(row) + 0.5 - radius, 2))
                    .squareRoot()
                if distance > radius * 0.925 {
                    ring.sum += band
                    ring.count += 1
                } else if distance < radius * 0.5, abs(Double(row) + 0.5 - radius) > radius * 0.18 {
                    small.sum += band
                    small.count += 1
                }
            }
        }
        try #require(small.count > 0 && lines.count > 0 && ring.count > 0)
        let smallMean = Double(small.sum) / Double(small.count)
        let lineMean = Double(lines.sum) / Double(lines.count)
        let ringMean = Double(ring.sum) / Double(ring.count)
        let measured: Comment = "small lettering dries at band \(smallMean), lines at \(lineMean), the ring at \(ringMean)"
        #expect(smallMean + 1.5 < lineMean, measured)
        #expect(lineMean + 1.5 < ringMean, measured)
    }

    @Test func dryInkIsThinnerThanWetInkButStillThere() throws {
        let die = try coverage(scale: 2)
        let plate = InkPlate(coverage: die, ringDiameter: die.height, seed: 7)
        var wet = 0
        var dry = 0
        for index in plate.wet.indices {
            #expect(plate.dry[index] <= plate.wet[index])
            wet += Int(plate.wet[index])
            dry += Int(plate.dry[index])
        }
        #expect(dry < wet)
        #expect(Double(dry) > Double(wet) * 0.6)
    }

    @Test func aDriedStrokeKeepsTheStrengthItsContrastIsJudgedAt() throws {
        let die = try coverage(scale: 2)
        let plate = InkPlate(coverage: die, ringDiameter: die.height, seed: 7)
        // Solid ink only: the cancellation's lines, which are what
        // crosses the stamp, and the whole die.
        var lines = (wet: 0, dry: 0)
        var all = (wet: 0, dry: 0)
        for row in 0..<die.height {
            for column in 0..<die.width where plate.wet[row * die.width + column] > 250 {
                let index = row * die.width + column
                all.wet += Int(plate.wet[index])
                all.dry += Int(plate.dry[index])
                if column > die.height + 12 {
                    lines.wet += Int(plate.wet[index])
                    lines.dry += Int(plate.dry[index])
                }
            }
        }
        try #require(lines.wet > 0 && all.wet > 0)
        let onLines = Double(lines.dry) / Double(lines.wet)
        let overall = Double(all.dry) / Double(all.wet)
        let measured: Comment = "lines keep \(onLines) of their ink, the die \(overall)"
        #expect(abs(onLines - Double(InkPlate.driedStrength)) < 0.02, measured)
        #expect(abs(overall - Double(InkPlate.driedStrength)) < 0.03, measured)
    }

    @Test func oneSendAlwaysDriesTheSameWay() throws {
        let die = try coverage()
        let plate = InkPlate(coverage: die, ringDiameter: die.height, seed: 7)
        #expect(plate == InkPlate(coverage: die, ringDiameter: die.height, seed: 7))
        #expect(plate.band != InkPlate(coverage: die, ringDiameter: die.height, seed: 8).band)
    }

    @Test func theMaskFollowsTheDieOntoTheStamp() throws {
        let die = try coverage()
        let plate = InkPlate(coverage: die, ringDiameter: die.height, seed: 7)
        let size = CGSize(width: CGFloat(die.width), height: CGFloat(die.height))
        let center = CGPoint(x: 300, y: 200)
        // A stamp under the die's right-hand quarter.
        let stamp = CGRect(
            x: center.x + size.width / 4, y: center.y - size.height, width: size.width, height: size.height * 2)

        let square = plate.mask(over: stamp, dieSize: size, center: center, angle: 0)
        #expect(!square[(die.height / 2) * die.width + die.width / 2])
        #expect(square[(die.height / 2) * die.width + die.width - 2])
        #expect(!square[(die.height / 2) * die.width + 2])
        // Every row of the columns whose centers lie on the stamp.
        let covered = (0..<die.width).filter { CGFloat($0) + 0.5 - size.width / 2 >= size.width / 4 }.count
        #expect(square.filter { $0 }.count == covered * die.height)

        // Turned a quarter counter-clockwise, the die's top edge is the
        // one that points left and its right-hand end points up, clear
        // of a stamp that lies beside its center.
        let turned = plate.mask(over: stamp, dieSize: size, center: center, angle: .pi / 2)
        #expect(!turned[(die.height / 2) * die.width + die.width - 2])
    }

    @Test func theOverprintColorsOnlyItsMask() throws {
        let alpha = [UInt8](repeating: 255, count: 4)
        let image = try #require(
            InkPlate.image(
                alpha: alpha, width: 2, height: 2, color: .white,
                overprint: InkPlate.Overprint(mask: [false, true, false, false], color: .black)))
        let data = try #require(image.dataProvider?.data as Data?)
        // Premultiplied RGBA: white, black, white, white.
        #expect(Array(data.prefix(8)) == [255, 255, 255, 255, 0, 0, 0, 255])
        #expect(Array(data.suffix(8)) == [255, 255, 255, 255, 255, 255, 255, 255])
    }

    private let ringFont = NSFont.systemFont(ofSize: 11, weight: .bold, width: .condensed)

    @Test func aRightToLeftNameOnTheRingReadsInItsOwnDirection() {
        // Seen from the left, a Hebrew name's last letter comes first.
        let hebrew = PostmarkDie.ringLine("עבודה", font: ringFont)
        #expect(hebrew.glyphs.map(\.stringIndex) == [4, 3, 2, 1, 0])
        #expect(PostmarkDie.ringLine("WORK", font: ringFont).glyphs.map(\.stringIndex) == [0, 1, 2, 3])
    }

    @Test func joinedLettersStayJoinedOnTheRing() throws {
        let word = "عمل"
        let shaped = PostmarkDie.ringLine(word, font: ringFont).glyphs
            .sorted { $0.stringIndex < $1.stringIndex }.map(\.id)
        let alone = try word.map { try #require(PostmarkDie.ringLine(String($0), font: ringFont).glyphs.first?.id) }
        // Set together, the letters take their joining forms; set one by
        // one, as the ring once did, each showed its isolated form.
        #expect(shaped.count == 3)
        #expect(shaped != alone)
    }

    @Test func latinCapitalsAreTrackedAndJoiningScriptsAreNot() {
        func plain(_ string: String) -> CGFloat {
            CGFloat(
                CTLineGetTypographicBounds(
                    CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [.font: ringFont])),
                    nil, nil, nil))
        }
        // Between letters only: three gaps in four letters.
        #expect(abs(PostmarkDie.ringLine("WORK", font: ringFont).width - plain("WORK") - 3 * 11 * 0.09) < 0.05)
        #expect(abs(PostmarkDie.ringLine("عمل", font: ringFont).width - plain("عمل")) < 0.01)
    }

    @Test func aLongRightToLeftNameIsCutAtItsOwnEnd() throws {
        let hebrew = String(repeating: "חברת הטיפוס של ריברסייד ", count: 4)
        func ring(_ top: String) throws -> Int {
            let die = try #require(
                PostmarkDie.coverage(
                    text: PostmarkText(top: top, bottom: "", time: "22:24", day: "13 DEC", year: "2026"),
                    cancellation: .bars, height: 104, scale: 2))
            var inked = 0
            for row in 0..<die.height {
                for column in 0..<die.height where die.bytes[row * die.width + column] > 127 { inked += 1 }
            }
            return inked
        }
        // The name still inks the ring: well beyond the rings alone.
        #expect(try ring(hebrew) > ring("") + 400)
        // Cut short rather than run round it, and at its own end: the
        // line keeps the name's first letter and loses its last.
        let cut = PostmarkDie.ringLine(hebrew, font: ringFont).truncated(to: 120, font: ringFont)
        let kept = Set(cut.glyphs.map(\.stringIndex))
        #expect(cut.width <= 120.5)
        #expect(kept.contains(0))
        #expect(!kept.contains((hebrew as NSString).length - 2))
    }
}

@Suite @MainActor struct EnvelopeArtTests {
    private let geometry = EnvelopeArt.Geometry(size: CGSize(width: 520, height: 236))

    /// Rows of premultiplied RGBA, as `EnvelopeArt` draws them.
    private func pixels(of image: CGImage) throws -> (rows: Int, columns: Int, at: (Int, Int) -> [UInt8]) {
        let data = try #require(image.dataProvider?.data as Data?)
        let stride = image.bytesPerRow
        return (
            image.height, image.width,
            { row, column in Array(data[(row * stride + column * 4)..<(row * stride + column * 4 + 4)]) }
        )
    }

    @Test func theStampsMonogramKeepsAClearanceInTheStampsColor() throws {
        // Dark Mode's vermilion: a black "W" on a stamp the mark crosses
        // in black too, so only the clearance keeps the two apart.
        let colors = palette(vermilionTokens, .wash, dark)
        #expect(hex(colors.overprintInk) == hex(colors.stampInk))
        let image = try #require(
            EnvelopeArt.stampDevice(letter: letter(), palette: colors, geometry: geometry, scale: 2, logo: nil))
        #expect(image.width == Int((geometry.stamp.width * 2).rounded()))
        #expect(image.height == Int((geometry.stamp.height * 2).rounded()))
        let picture = try pixels(of: image)

        var ink = 0
        var clearance = 0
        for row in 0..<picture.rows {
            for column in 0..<picture.columns {
                let pixel = picture.at(row, column)
                guard pixel[3] == 255 else { continue }
                if pixel[0] < 30, pixel[1] < 30, pixel[2] < 30 {
                    ink += 1
                    // Nothing see-through within two pixels of the
                    // letter: the cancellation cannot touch it.
                    for (dy, dx) in [(-2, 0), (2, 0), (0, -2), (0, 2), (-2, -2), (2, 2), (-2, 2), (2, -2)] {
                        let (y, x) = (row + dy, column + dx)
                        guard (0..<picture.rows).contains(y), (0..<picture.columns).contains(x) else {
                            Issue.record("the monogram reaches the stamp's edge")
                            return
                        }
                        #expect(picture.at(y, x)[3] > 200, "ink at \(column),\(row) has nothing around it")
                    }
                } else if abs(Int(pixel[0]) - 0xd5) < 12, abs(Int(pixel[1]) - 0x5e) < 12, pixel[2] < 12 {
                    clearance += 1
                }
            }
        }
        #expect(ink > 200)
        #expect(clearance > 200)
        // The rest of the stamp is left to the envelope beneath.
        #expect(picture.at(0, 0)[3] == 0)
        #expect(picture.at(picture.rows - 1, picture.columns - 1)[3] == 0)
    }

    @Test func aStampWithoutAMonogramHasNoDevice() throws {
        var blank = letter()
        blank.monogram = ""
        let image = try #require(
            EnvelopeArt.stampDevice(
                letter: blank, palette: palette(blueTokens, .wash, light), geometry: geometry, scale: 1, logo: nil))
        let picture = try pixels(of: image)
        for row in 0..<picture.rows {
            for column in 0..<picture.columns where picture.at(row, column)[3] != 0 {
                Issue.record("a blank stamp drew something at \(column),\(row)")
                return
            }
        }
    }

    /// A letter that crowds every block: long names, five recipients,
    /// attachments and a long subject.
    private let crowded = SendOffLetter(
        accountName: "Riverside Climbing Club", monogram: "R",
        sender: party("Alexandra Montgomery-Fitzwilliam", "alexandra.montgomery-fitzwilliam@riversideclimbing.example"),
        recipients: [bookings, jonas, nadia, tomas, nameless],
        subject: "Committee minutes and the spring timetable for the indoor wall", attachmentCount: 3,
        struckAt: struck, seed: 1)

    @Test func theLetteringNeverOverlapsAtAnyTextSize() {
        let colors = palette(blueTokens, .wash, light)
        // The compose window's smallest content, its usual size, a tall
        // one and a large one.
        let windows = [
            CGSize(width: 600, height: 400), CGSize(width: 700, height: 566), CGSize(width: 782, height: 885),
            CGSize(width: 1100, height: 900),
        ]
        for window in windows {
            for textScale in [1, 1.15, 1.3, 1.5] as [CGFloat] {
                let geometry = EnvelopeArt.Geometry(size: SendOffView.envelopeSize(for: window, textScale: textScale))
                let lines = EnvelopeArt.lettering(
                    letter: crowded, palette: colors, geometry: geometry, textScale: textScale)
                let at: Comment = "a \(window) window at \(textScale)"
                #expect(EnvelopeArt.fits(lines, geometry: geometry), at)
                // Who it is from, who gets it and what it is about stay.
                for role in [EnvelopeArt.Line.Role.account, .lead, .subject] {
                    #expect(lines.contains { $0.role == role }, at)
                }
                // Lines give way in order: the others first, then the
                // addressee's address, then the sender's.
                let roles = Set(lines.map(\.role))
                if roles.contains(.leadAddress) || roles.contains(.senderAddress) {
                    #expect(roles.contains(.leadAddress) || !roles.contains(.senderAddress), at)
                }
                if roles.contains(.others) { #expect(roles.contains(.leadAddress), at) }
            }
        }
        // At the usual size and text, nothing gives way.
        let usual = EnvelopeArt.Geometry(size: SendOffView.envelopeSize(for: CGSize(width: 700, height: 566)))
        let roles = Set(EnvelopeArt.lettering(letter: crowded, palette: colors, geometry: usual).map(\.role))
        #expect(roles == [.account, .sender, .senderAddress, .lead, .leadAddress, .others, .attachments, .subject])
    }

    @Test func largerTextLettersTheEnvelopeLarger() throws {
        let colors = palette(blueTokens, .wash, light)
        func lead(_ textScale: CGFloat) -> CGFloat? {
            let geometry = EnvelopeArt.Geometry(
                size: SendOffView.envelopeSize(for: CGSize(width: 700, height: 566), textScale: textScale))
            return EnvelopeArt.lettering(letter: letter(), palette: colors, geometry: geometry, textScale: textScale)
                .first { $0.role == .lead }?.font.pointSize
        }
        let usual = try #require(lead(1))
        let larger = try #require(lead(1.3))
        #expect(larger > usual * 1.2)
        // The system's text size, over its default of 13 points.
        #expect(EnvelopeArt.textScale(bodyPointSize: 13) == 1)
        #expect(EnvelopeArt.textScale(bodyPointSize: 11) == 1)
        #expect(abs(EnvelopeArt.textScale(bodyPointSize: 16) - 16 / 13) < 0.0001)
        #expect(EnvelopeArt.textScale(bodyPointSize: 30) == 1.5)
    }

    @Test func theEnvelopeIsDrawnAtTheDisplaysScale() throws {
        let size = CGSize(width: 520, height: 236)
        for scale in [1, 2] as [CGFloat] {
            let image = try #require(
                EnvelopeArt.image(
                    letter: letter(), palette: palette(blueTokens, .wash, light), size: size, scale: scale, logo: nil))
            #expect(image.width == Int(size.width * scale))
            #expect(image.height == Int(size.height * scale))
        }
    }
}

@Suite @MainActor struct SendOffGeometryTests {
    @Test func aLetterFoldsInTwoOrInThree() {
        #expect(SendOffView.panelCount(for: CGSize(width: 680, height: 566)) == 2)
        #expect(SendOffView.panelCount(for: CGSize(width: 1200, height: 400)) == 2)
        #expect(SendOffView.panelCount(for: CGSize(width: 600, height: 900)) == 3)
        #expect(SendOffView.panelCount(for: CGSize(width: 600, height: 2400)) == 3)
        #expect(SendOffView.panelCount(for: .zero) == 2)
    }

    @Test func theEnvelopeFitsTheWindowAndLeavesRoomForUndoSend() {
        for width in stride(from: CGFloat(600), through: 1800, by: 150) {
            for height in stride(from: CGFloat(366), through: 1100, by: 105) {
                let bounds = CGRect(x: 0, y: 0, width: width, height: height)
                let size = SendOffView.envelopeSize(for: bounds.size)
                let frame = SendOffView.envelopeFrame(in: bounds, size: size)

                #expect(size.width <= 560)
                #expect(size.width <= width - 48)
                #expect(size.height <= height - 120)
                #expect(size.width / size.height > 1.9 && size.width / size.height < 2.4)
                #expect(bounds.contains(frame))
                #expect(abs(frame.midX - bounds.midX) <= 0.5)
                // The status line and Undo Send sit under it.
                #expect(frame.minY >= 80)
            }
        }
    }

    @Test func largerTextGrowsTheEnvelopeWithinTheWindow() {
        for window in [CGSize(width: 600, height: 430), CGSize(width: 700, height: 566), CGSize(width: 1100, height: 900)] {
            let usual = SendOffView.envelopeSize(for: window)
            let larger = SendOffView.envelopeSize(for: window, textScale: 1.3)
            #expect(larger.width >= usual.width)
            #expect(larger.width <= window.width - 48)
            #expect(larger.height <= window.height - 120)
        }
        let roomy = CGSize(width: 1100, height: 900)
        #expect(SendOffView.envelopeSize(for: roomy, textScale: 1.3).width > SendOffView.envelopeSize(for: roomy).width)
    }

    @Test func aTallerEnvelopeKeepsItsPostmarkAndItsReturnAddress() {
        // A tall compose window gets a taller envelope. Its stamp and
        // postmark stay the size they are on the usual one, so the
        // sender's address keeps its room beside them.
        let usual = EnvelopeArt.Geometry(size: SendOffView.envelopeSize(for: CGSize(width: 782, height: 566)))
        let taller = EnvelopeArt.Geometry(size: SendOffView.envelopeSize(for: CGSize(width: 782, height: 885)))
        #expect(taller.size.width == usual.size.width)
        #expect(taller.size.height > usual.size.height + 40)

        #expect(taller.stamp.size == usual.stamp.size)
        #expect(taller.die.size == usual.die.size)
        #expect(abs(taller.returnAddressWidth - usual.returnAddressWidth) < 0.001)
        // Both hang from the top right corner by the same margins.
        #expect(abs(taller.stamp.maxX - usual.stamp.maxX) < 0.001)
        #expect(abs((taller.size.height - taller.stamp.maxY) - (usual.size.height - usual.stamp.maxY)) < 0.001)
        #expect(abs(taller.margin - usual.margin) < 0.001)
    }

    @Test func aLargerLetterFoldsAsTheUsualOneDoes() {
        // Half the compose window at its usual size sets the look: a
        // panel swinging toward the reader grows by about a third.
        let usualPanel: CGFloat = 283
        let usual = SendOffView.eyeDistance(forPanelHeight: usualPanel)
        #expect(usual == 1100)
        #expect(SendOffView.eyeDistance(forPanelHeight: 215) == usual)
        // A taller panel is seen from farther away, so it grows no more
        // than that.
        for height in [300, 348, 442, 600, 1200] as [CGFloat] {
            let eye = SendOffView.eyeDistance(forPanelHeight: height)
            #expect(eye / (eye - height) <= usual / (usual - usualPanel) + 0.0001, "a \(height) pt panel looms")
        }
    }
}

#if canImport(Sweetbriar)
@MainActor
private final class Announcements {
    var messages: [String] = []
}

/// The sounds an envelope asked for, in order.
@MainActor
private final class Cues {
    var played: [SendOffSound.Cue] = []
}

@MainActor
private func sendOffEventually(seconds: Int = 10, _ predicate: @MainActor () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while !(await predicate()) {
        if ContinuousClock.now >= deadline { return false }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return true
}

@MainActor
private func isIdle(_ controller: ComposeWindowController) -> Bool {
    if case .idle = controller.sendModel?.state { return true }
    return false
}

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor
struct SendOffWindowTests {
    /// The demo's Work reply in a compose window that is ready to send.
    private func makeWindow(
        _ source: SendOffDemoSource, heard: Announcements = Announcements(), reduceMotion: Bool = true
    ) async throws -> ComposeWindowController {
        let controller = await SendOffDemo.makeWindow(source: source, turn: 0) { heard.messages.append($0) }
        controller.reduceMotion = { reduceMotion }
        controller.showWindow(nil)
        try #require(await sendOffEventually { controller.sendButton.isEnabled })
        return controller
    }

    @Test func everySoundIsInTheApp() {
        for cue in SendOffSound.Cue.allCases {
            #expect(
                Bundle.main.url(forResource: cue.resource, withExtension: "caf") != nil,
                "\(cue.resource).caf is missing from the app")
        }
    }

    @Test func aHeldSendIsAnEnvelopeAndUndoSendBringsTheEditorBack() async throws {
        let source = SendOffDemoSource(cue: .wash, undoSeconds: 30)
        let heard = Announcements()
        let controller = try await makeWindow(source, heard: heard)
        controller.window?.makeFirstResponder(controller.textView)
        controller.textView.setSelectedRange(NSRange(location: 3, length: 0))

        controller.sendButton.performClick(nil)
        try #require(await sendOffEventually { controller.sendOff != nil })
        let envelope = try #require(controller.sendOff)

        // The envelope stands where the editor was and has the keyboard.
        #expect(controller.textView.isHiddenOrHasHiddenAncestor)
        #expect(controller.window?.firstResponder === envelope)
        #expect(envelope.statusLabel.stringValue == "Sending in 30 s")
        #expect(
            envelope.envelopeElement.accessibilityLabel()
                == "Envelope from Mara Lindqvist <mara.lindqvist@northfieldsurvey.example>, Work. "
                + "To Jonas Weber <jonas.weber@halvorsen-partners.example> and 1 more. "
                + "Subject: Re: Site visit on Thursday")
        #expect(envelope.scene.letter.accountName == "Work")
        #expect(envelope.scene.snapshot != nil)
        #expect(
            heard.messages.last
                == "Sending as Work, mara.lindqvist@northfieldsurvey.example, to Jonas Weber "
                + "<jonas.weber@halvorsen-partners.example> and 1 more, in 30 seconds. Undo is available.")

        try #require(await sendOffEventually { envelope.phase == .held })
        #expect(envelope.undoButton.isEnabled)
        envelope.undoButton.performClick(nil)

        try #require(await sendOffEventually { controller.sendOff == nil })
        #expect(isIdle(controller))
        #expect(await source.queued == 1)
        #expect(await source.cancelled == 1)
        // The editor is back as it was left: visible, focused, the caret
        // where it stood, and ready to send again.
        #expect(!controller.textView.isHiddenOrHasHiddenAncestor)
        #expect(controller.window?.firstResponder === controller.textView)
        #expect(controller.textView.selectedRange() == NSRange(location: 3, length: 0))
        #expect(controller.sendButton.isEnabled)
        #expect(heard.messages.last == "Send cancelled. Editing restored.")
        #expect(controller.window?.isVisible == true)
        _ = await controller.closeAndWait()
    }

    @Test func editUndoIsUndoSendWhileTheEnvelopeHasTheKeyboard() async throws {
        let source = SendOffDemoSource(cue: .wash, undoSeconds: 30)
        let controller = try await makeWindow(source)
        controller.sendButton.performClick(nil)
        try #require(await sendOffEventually { controller.sendOff?.phase == .held })
        let envelope = try #require(controller.sendOff)

        let item = NSMenuItem(title: "Undo", action: #selector(EditUndoCommands.undo(_:)), keyEquivalent: "z")
        #expect(envelope.validateMenuItem(item))
        #expect(item.title == "Undo Send")

        // Edit → Undo goes to the first responder, the envelope, before
        // the window's own undo manager could take it.
        let window = try #require(controller.window)
        #expect(window.firstResponder === envelope)
        #expect(window.firstResponder?.tryToPerform(#selector(EditUndoCommands.undo(_:)), with: item) == true)
        try #require(await sendOffEventually { controller.sendOff == nil })
        #expect(await source.cancelled == 1)
        #expect(!envelope.validateMenuItem(item))
        _ = await controller.closeAndWait()
    }

    @Test func theEnvelopeLeavesAndTheWindowClosesWhenTheHoldEnds() async throws {
        let source = SendOffDemoSource(cue: .wash, undoSeconds: 5)
        let heard = Announcements()
        let controller = try await makeWindow(source, heard: heard)
        var closed = false
        controller.onClosed = { closed = true }

        controller.sendButton.performClick(nil)
        try #require(await sendOffEventually { controller.sendOff != nil })
        let envelope = try #require(controller.sendOff)
        #expect(envelope.statusLabel.stringValue == "Sending in 5 s")

        var phases: Set<SendOffView.Phase> = []
        try #require(
            await sendOffEventually(seconds: 15) {
                phases.insert(envelope.phase)
                return closed
            })
        // It left; it never unfolded, and nothing said the send was
        // cancelled.
        #expect(envelope.phase == .gone)
        #expect(phases.contains(.departing))
        #expect(!phases.contains(.returning))
        #expect(!heard.messages.contains("Send cancelled. Editing restored."))
        #expect(await source.queued == 1)
        #expect(await source.cancelled == 0)
        #expect(controller.window?.isVisible != true)
    }

    @Test func anUndoThatComesTooLateSendsTheEnvelopeOff() async throws {
        let source = SendOffDemoSource(cue: .wash, undoSeconds: 30, undo: .tooLate)
        let heard = Announcements()
        let controller = try await makeWindow(source, heard: heard)
        controller.sendButton.performClick(nil)
        try #require(await sendOffEventually { controller.sendOff?.phase == .held })
        let envelope = try #require(controller.sendOff)

        envelope.undoButton.performClick(nil)
        try #require(await sendOffEventually { controller.sendOff == nil })

        // The letter went: nothing claims the send was cancelled, and
        // the window says why Undo Send did nothing.
        #expect(envelope.phase == .gone)
        #expect(heard.messages.contains("Send cancelled. Editing restored.") == false)
        guard case .committed = controller.sendModel?.state else {
            Issue.record("the send should have failed to undo")
            return
        }
        #expect(await source.cancelled == 0)
        #expect(!controller.textView.isHiddenOrHasHiddenAncestor)
        _ = await controller.closeAndWait()
    }

    /// Space going down, repeating or coming up in `window`, with
    /// nothing else held.
    private func space(_ type: NSEvent.EventType, repeating: Bool = false, in window: NSWindow) throws -> NSEvent {
        try #require(
            NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: repeating, keyCode: 49))
    }

    /// A key the way the app passes it on: past the Space hold's
    /// monitor, then to the window. (The app's own `sendEvent` gives
    /// keys only to the key window, which a test host can't count on
    /// being.)
    private func deliver(_ event: NSEvent, to window: NSWindow) {
        guard let event = SpaceHold.filter(event) else { return }
        window.sendEvent(event)
    }

    @Test func holdingSpaceShowsTheLetterAndKeepsTheCountdown() async throws {
        let source = SendOffDemoSource(cue: .wash, undoSeconds: 30)
        let heard = Announcements()
        let controller = try await makeWindow(source, heard: heard)
        let window = try #require(controller.window)
        controller.sendButton.performClick(nil)
        try #require(await sendOffEventually { controller.sendOff?.phase == .held })
        let envelope = try #require(controller.sendOff)
        #expect(!envelope.isPeeking)
        #expect(envelope.peekPlate.isHidden)

        // Undo Send takes clicks where it shows.
        let host = try #require(envelope.superview)
        let onButton = host.convert(
            CGPoint(x: envelope.undoButton.frame.midX, y: envelope.undoButton.frame.midY), from: envelope)
        try #require(await sendOffEventually { envelope.hitTest(onButton) === envelope.undoButton })

        envelope.keyDown(with: try space(.keyDown, in: window))
        #expect(envelope.isPeeking)
        // Faded out under the letter, it takes none: a click on the
        // message must not cancel the send.
        #expect(envelope.hitTest(onButton) === envelope)
        // The time left stays in sight, and the envelope keeps the
        // keyboard: Escape and Edit → Undo still take the letter back.
        #expect(!envelope.peekPlate.isHidden)
        #expect(envelope.peekStatus.stringValue.hasPrefix("Sending in "))
        #expect(envelope.peekStatus.stringValue == envelope.statusLabel.stringValue)
        #expect(window.firstResponder === envelope)

        envelope.keyUp(with: try space(.keyUp, in: window))
        #expect(!envelope.isPeeking)
        #expect(envelope.peekPlate.isHidden)

        // Undo Send with the letter showing: the editor is simply there.
        envelope.keyDown(with: try space(.keyDown, in: window))
        #expect(envelope.isPeeking)
        envelope.undoButton.performClick(nil)
        try #require(await sendOffEventually { controller.sendOff == nil })
        #expect(!envelope.isPeeking)
        #expect(envelope.phase == .gone)
        #expect(await source.cancelled == 1)
        #expect(!controller.textView.isHiddenOrHasHiddenAncestor)
        #expect(heard.messages.last == "Send cancelled. Editing restored.")
        deliver(try space(.keyUp, in: window), to: window)
        #expect(!SpaceHold.isHolding)
        _ = await controller.closeAndWait()
    }

    @Test func spaceStillDownAfterUndoSendTypesNothing() async throws {
        let source = SendOffDemoSource(cue: .wash, undoSeconds: 30)
        let controller = try await makeWindow(source)
        let window = try #require(controller.window)
        window.makeFirstResponder(controller.textView)
        controller.sendButton.performClick(nil)
        try #require(await sendOffEventually { controller.sendOff?.phase == .held })
        let envelope = try #require(controller.sendOff)

        deliver(try space(.keyDown, in: window), to: window)
        #expect(envelope.isPeeking)
        // Undo Send clicked while the letter shows: the editor is back
        // with the keyboard, and Space is still down and repeating.
        envelope.undoButton.performClick(nil)
        try #require(await sendOffEventually { controller.sendOff == nil })
        #expect(window.firstResponder === controller.textView)
        #expect(SpaceHold.isHolding)
        let letter = controller.textView.string
        deliver(try space(.keyDown, repeating: true, in: window), to: window)
        deliver(try space(.keyDown, repeating: true, in: window), to: window)
        #expect(controller.textView.string == letter)

        // Once it has come up, Space types again.
        deliver(try space(.keyUp, in: window), to: window)
        #expect(!SpaceHold.isHolding)
        deliver(try space(.keyDown, in: window), to: window)
        #expect(controller.textView.string.count == letter.count + 1)
        _ = await controller.closeAndWait()
    }

    @Test func aLetterBeingReadStillLeavesWhenTheHoldEnds() async throws {
        let source = SendOffDemoSource(cue: .wash, undoSeconds: 5)
        let controller = try await makeWindow(source)
        let window = try #require(controller.window)
        var closed = false
        controller.onClosed = { closed = true }
        controller.sendButton.performClick(nil)
        try #require(await sendOffEventually { controller.sendOff?.phase == .held })
        let envelope = try #require(controller.sendOff)

        envelope.keyDown(with: try space(.keyDown, in: window))
        #expect(envelope.isPeeking)
        try #require(await sendOffEventually(seconds: 15) { closed })
        #expect(!envelope.isPeeking)
        #expect(envelope.peekPlate.isHidden)
        #expect(envelope.phase == .gone)
        #expect(await source.cancelled == 0)
        // The window has closed with Space still down: its repeats stop
        // short of the window that has the keyboard now, the main
        // window's list, until it comes up.
        #expect(SpaceHold.filter(try space(.keyDown, repeating: true, in: window)) == nil)
        #expect(SpaceHold.filter(try space(.keyUp, in: window)) != nil)
        #expect(!SpaceHold.isHolding)
    }

    /// A key going down, repeating or coming up, in no window.
    private func key(_ type: NSEvent.EventType, _ code: UInt16, repeating: Bool = false) throws -> NSEvent {
        let character = code == 49 ? " " : "a"
        return try #require(
            NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                characters: character, charactersIgnoringModifiers: character, isARepeat: repeating, keyCode: code))
    }

    // The Space hold's own tests run in this serialized suite: the hold
    // is app-wide, and the envelope tests above hold Space too.
    @Test func aHeldKeysRepeatsStopUntilItComesUp() throws {
        defer { SpaceHold.end() }
        SpaceHold.begin(try key(.keyDown, 49))
        #expect(SpaceHold.isHolding)
        #expect(SpaceHold.filter(try key(.keyDown, 49, repeating: true)) == nil)
        // Other keys pass, repeats and all.
        #expect(SpaceHold.filter(try key(.keyDown, 0, repeating: true)) != nil)
        #expect(SpaceHold.filter(try key(.keyUp, 0)) != nil)
        #expect(SpaceHold.isHolding)
        // The key coming up passes and ends the hold.
        #expect(SpaceHold.filter(try key(.keyUp, 49)) != nil)
        #expect(!SpaceHold.isHolding)
        #expect(SpaceHold.filter(try key(.keyDown, 49, repeating: true)) != nil)
    }

    @Test func aFreshPressEndsAHoldWhoseKeyCameUpElsewhere() throws {
        defer { SpaceHold.end() }
        SpaceHold.begin(try key(.keyDown, 49))
        // Its key-up went to another app or a menu: this press is a new
        // one, and so are its repeats.
        #expect(SpaceHold.filter(try key(.keyDown, 49)) != nil)
        #expect(!SpaceHold.isHolding)
        #expect(SpaceHold.filter(try key(.keyDown, 49, repeating: true)) != nil)
    }

    @Test func undoSendGivesAFieldItsSelectionBack() async throws {
        let source = SendOffDemoSource(cue: .wash, undoSeconds: 30)
        let controller = try await makeWindow(source)
        let window = try #require(controller.window)
        try #require(window.makeFirstResponder(controller.subjectField))
        let typing = try #require(controller.subjectField.currentEditor())
        // "Site" in "Re: Site visit on Thursday".
        typing.selectedRange = NSRange(location: 4, length: 4)

        controller.sendButton.performClick(nil)
        try #require(await sendOffEventually { controller.sendOff?.phase == .held })
        let envelope = try #require(controller.sendOff)
        #expect(window.firstResponder === envelope)
        envelope.undoButton.performClick(nil)
        try #require(await sendOffEventually { controller.sendOff == nil })

        // The subject has the keyboard again, with the same word
        // selected: not everything, which one keystroke would replace.
        let editor = try #require(controller.subjectField.currentEditor())
        #expect(window.firstResponder === editor)
        #expect(controller.subjectField.stringValue == "Re: Site visit on Thursday")
        #expect(editor.selectedRange == NSRange(location: 4, length: 4))
        _ = await controller.closeAndWait()
    }

    /// Send as the menu and the keyboard ask for it: past the button's
    /// own enabled state, to the window's admission check.
    private func askToSend(_ controller: ComposeWindowController) throws {
        let action = try #require(controller.sendButton.action)
        NSApplication.shared.sendAction(action, to: controller.sendButton.target, from: nil)
    }

    @Test func sendWaitsUntilTheLetterIsBackInTheEditor() async throws {
        let source = SendOffDemoSource(cue: .wash, undoSeconds: 30)
        let heard = Announcements()
        let controller = try await makeWindow(source, heard: heard, reduceMotion: false)
        controller.sendButton.performClick(nil)
        try #require(await sendOffEventually { controller.sendOff?.phase == .held })
        let envelope = try #require(controller.sendOff)

        envelope.undoButton.performClick(nil)
        try #require(await sendOffEventually { envelope.phase == .returning })
        // Still unfolding: a second Send now would start a hold that the
        // returning letter's end then reports as cancelled.
        #expect(!controller.sendButton.isEnabled)
        try askToSend(controller)

        try #require(await sendOffEventually { controller.sendOff == nil })
        #expect(await source.queued == 1)
        #expect(isIdle(controller))
        #expect(heard.messages.last == "Send cancelled. Editing restored.")
        #expect(controller.window?.firstResponder === controller.textView)
        // Once the editor is back, Send is too.
        #expect(controller.sendButton.isEnabled)
        _ = await controller.closeAndWait()
    }

    @Test func sendIsRefusedWhileTheEnvelopeLeaves() async throws {
        let source = SendOffDemoSource(cue: .wash, undoSeconds: 5)
        let controller = try await makeWindow(source)
        var closed = false
        controller.onClosed = { closed = true }
        controller.sendButton.performClick(nil)
        try #require(await sendOffEventually { controller.sendOff != nil })
        let envelope = try #require(controller.sendOff)

        // The hold is over and the window is about to close: a Send
        // admitted here would be held behind a closed window.
        try #require(await sendOffEventually(seconds: 15) { envelope.phase == .departing })
        try askToSend(controller)
        try #require(await sendOffEventually { closed })
        #expect(await source.queued == 1)
    }

    @Test func aHoldThatEndsWhileTheWindowIsClosingNeverUnfolds() async throws {
        let source = SendOffDemoSource(cue: .wash, undoSeconds: 5)
        let heard = Announcements()
        let controller = try await makeWindow(source, heard: heard)
        let window = try #require(controller.window)
        var closed = false
        controller.onClosed = { closed = true }
        controller.sendButton.performClick(nil)
        try #require(await sendOffEventually { controller.sendOff?.phase == .held })
        let envelope = try #require(controller.sendOff)

        // A close that cannot finish yet: it waits on a catalog read.
        await source.holdCatalog()
        controller.identityControls.startDiscovery()
        #expect(!controller.windowShouldClose(window))
        try #require(controller.isClosing)

        // The hold runs out underneath it.
        var phases: Set<SendOffView.Phase> = []
        try #require(
            await sendOffEventually(seconds: 15) {
                phases.insert(envelope.phase)
                return isIdle(controller)
            })
        for _ in 0..<50 {
            phases.insert(envelope.phase)
            try await Task.sleep(for: .milliseconds(10))
        }
        // The letter is on its way, so nothing unfolds it or calls the
        // send cancelled; the closing window keeps its envelope.
        #expect(!closed)
        #expect(controller.isClosing)
        #expect(!phases.contains(.returning))
        #expect(controller.sendOff === envelope)
        #expect(controller.textView.isHiddenOrHasHiddenAncestor)

        await source.releaseCatalog()
        try #require(await sendOffEventually { closed })
        #expect(!heard.messages.contains("Send cancelled. Editing restored."))
        #expect(await source.queued == 1)
        #expect(await source.cancelled == 0)
    }

    /// A mouse event on the envelope, `down` points below its middle.
    private func mouse(
        _ type: NSEvent.EventType, on envelope: SendOffView, down: CGFloat = 0
    ) throws -> NSEvent {
        let window = try #require(envelope.window)
        let grip = CGPoint(x: envelope.envelopeFrame.midX, y: envelope.envelopeFrame.midY - down)
        return try #require(
            NSEvent.mouseEvent(
                with: type, location: envelope.convert(grip, to: nil), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    @Test func anEnvelopeLetGoAfterTheHoldEndedStillLeaves() async throws {
        let source = SendOffDemoSource(cue: .wash, undoSeconds: 30)
        let controller = try await makeWindow(source, reduceMotion: false)
        controller.sendButton.performClick(nil)
        try #require(await sendOffEventually { controller.sendOff?.phase == .held })
        let envelope = try #require(controller.sendOff)
        let resting = envelope.envelopeCenter

        envelope.mouseDown(with: try mouse(.leftMouseDown, on: envelope))
        envelope.mouseDragged(with: try mouse(.leftMouseDragged, on: envelope, down: 30))
        #expect(envelope.envelopeCenter.y < resting.y)

        // The hold ends with the envelope still in hand.
        let leaving = Task { await envelope.depart() }
        try #require(await sendOffEventually { envelope.phase == .departing })
        let bound = envelope.envelopeCenter
        #expect(bound.y > envelope.bounds.maxY)
        // Letting go must not call it back to the middle of the window.
        envelope.mouseUp(with: try mouse(.leftMouseUp, on: envelope, down: 30))
        #expect(envelope.envelopeCenter == bound)
        #expect(!envelope.isSettling)
        await leaving.value
        #expect(envelope.phase == .gone)
        _ = await controller.closeAndWait()
    }

    /// A pull far enough to ask for Undo Send puts the status line and
    /// Undo Send back, so a slow undo reads "Undoing Send…".
    @Test func aPullThatUndoesBringsTheStatusLineBack() async throws {
        let source = SendOffDemoSource(cue: .wash, undoSeconds: 30)
        let controller = try await makeWindow(source)
        controller.sendButton.performClick(nil)
        try #require(await sendOffEventually { controller.sendOff?.phase == .held })
        let envelope = try #require(controller.sendOff)

        envelope.mouseDown(with: try mouse(.leftMouseDown, on: envelope))
        envelope.mouseDragged(with: try mouse(.leftMouseDragged, on: envelope, down: 70))
        #expect(envelope.statusLabel.alphaValue == 0)
        envelope.mouseUp(with: try mouse(.leftMouseUp, on: envelope, down: 70))
        #expect(envelope.statusLabel.alphaValue == 1)
        #expect(envelope.undoButton.alphaValue == 1)

        try #require(await sendOffEventually { controller.sendOff == nil })
        #expect(await source.cancelled == 1)
        _ = await controller.closeAndWait()
    }

    @Test func anEnvelopeCaughtWhileItSpringsBackFollowsTheHand() async throws {
        let source = SendOffDemoSource(cue: .wash, undoSeconds: 30)
        let controller = try await makeWindow(source, reduceMotion: false)
        controller.sendButton.performClick(nil)
        try #require(await sendOffEventually { controller.sendOff?.phase == .held })
        let envelope = try #require(controller.sendOff)
        let resting = envelope.envelopeCenter

        // A short pull, let go: it springs back and the send stands.
        envelope.mouseDown(with: try mouse(.leftMouseDown, on: envelope))
        envelope.mouseDragged(with: try mouse(.leftMouseDragged, on: envelope, down: 30))
        envelope.mouseUp(with: try mouse(.leftMouseUp, on: envelope, down: 30))
        #expect(envelope.isSettling)
        #expect(envelope.envelopeCenter == resting)
        #expect(envelope.phase == .held)

        // Caught again in mid-spring, it is in the hand, not the spring.
        envelope.mouseDown(with: try mouse(.leftMouseDown, on: envelope))
        #expect(!envelope.isSettling)
        envelope.mouseDragged(with: try mouse(.leftMouseDragged, on: envelope, down: 40))
        #expect(envelope.envelopeCenter.y < resting.y)
        envelope.mouseUp(with: try mouse(.leftMouseUp, on: envelope, down: 40))
        #expect(await source.cancelled == 0)
        _ = await controller.closeAndWait()
    }

    @Test func theFoldedLetterUnfoldsBackWithMotionOn() async throws {
        let source = SendOffDemoSource(cue: .strong, undoSeconds: 30)
        let controller = try await makeWindow(source, reduceMotion: false)
        controller.sendButton.performClick(nil)
        try #require(await sendOffEventually { controller.sendOff?.phase == .held })
        let envelope = try #require(controller.sendOff)
        #expect(!envelope.scene.reduceMotion)
        // With the letter's picture taken, Undo Send unfolds it rather
        // than dissolving to it.
        #expect(envelope.scene.snapshot != nil)

        // Pulling is asked for with the mouse; here Escape's button.
        #expect(envelope.undoButton.keyEquivalent == "\u{1b}")
        let cues = Cues()
        envelope.playSound = { cues.played.append($0) }
        envelope.undoButton.performClick(nil)
        try #require(await sendOffEventually { controller.sendOff == nil })
        #expect(envelope.phase == .gone)
        #expect(cues.played == [.unfold])
        #expect(envelope.envelopeOpacity == 0)
        #expect(isIdle(controller))
        _ = await controller.closeAndWait()
    }

    @Test func anUndoBeforeTheLetterSettlesFadesTheEnvelopeOut() async throws {
        let source = SendOffDemoSource(cue: .strong, undoSeconds: 30)
        let controller = try await makeWindow(source, reduceMotion: false)
        controller.sendButton.performClick(nil)
        try #require(await sendOffEventually { controller.sendOff != nil })
        let envelope = try #require(controller.sendOff)
        try #require(envelope.phase == .arriving)
        let cues = Cues()
        envelope.playSound = { cues.played.append($0) }

        // Edit → Undo while the letter still folds: no unfolding, the
        // letter fades back in and the envelope out.
        envelope.undo(nil)
        try #require(await sendOffEventually { controller.sendOff == nil })
        #expect(envelope.phase == .gone)
        #expect(!cues.played.contains(.unfold))
        #expect(envelope.envelopeOpacity == 0)
        #expect(isIdle(controller))
        _ = await controller.closeAndWait()
    }
}
#endif
#endif
