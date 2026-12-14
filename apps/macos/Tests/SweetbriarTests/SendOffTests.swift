// The send-off (docs/design/postmark.md): what the envelope says and
// how its postmark dries.

#if canImport(Sweetbriar)
@testable import Sweetbriar
#endif
#if canImport(AppKit)
import AppKit
import Foundation
import SweetbriarBridge
import Testing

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
#endif
