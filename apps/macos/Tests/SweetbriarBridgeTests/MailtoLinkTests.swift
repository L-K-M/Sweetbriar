// A `mailto:` URL's fields (spec/08 "mailto links", spec/10 "Hostile
// content"): RFC 6068's fields, percent-decoding, what is ignored, the
// control characters that never reach a field, and the limits that
// refuse a link instead of cutting it.

import Foundation
import Testing

@testable import SweetbriarBridge

/// The composer's address parser, reduced to its contract: one mailbox
/// per input, or a refusal that keeps no private text.
private actor FakeRecipientSource: RecipientSource {
    /// Inputs that answer two mailboxes, as a decoded comma would.
    private var doubled: Set<String> = []
    private(set) var asked: [String] = []

    func answerTwoMailboxes(for inputs: Set<String>) { doubled = inputs }

    func parseDraftRecipients(text: String) async throws -> [DraftRecipient] {
        asked.append(text)
        if doubled.contains(text) {
            return [
                DraftRecipient(address: "one@example.org", name: nil),
                DraftRecipient(address: "two@example.org", name: nil),
            ]
        }
        let parts = text.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[1].contains("."),
            !parts[0].contains(","), !parts[1].contains(",")
        else {
            throw CoreFailure.invalidInput(field: "recipients", message: "unusable")
        }
        return [DraftRecipient(address: text, name: nil)]
    }

    func recipientCompletions(prefix: String, limit: UInt32) async throws -> [DraftRecipient] { [] }
}

@Suite("mailto links")
struct MailtoLinkTests {
    @Test func pathAndHeadersFillTheFields() throws {
        let link = try MailtoLink.parse(
            "mailto:one@example.org,two@example.org?cc=three@example.org&bcc=four@example.org"
                + "&subject=Hello&body=Text")
        #expect(link == MailtoLink(
            to: ["one@example.org", "two@example.org"], cc: ["three@example.org"],
            bcc: ["four@example.org"], subject: "Hello", body: "Text"))
    }

    @Test func headerNamesIgnoreCaseAndRepeatsCombine() throws {
        let link = try MailtoLink.parse(
            "mailto:?TO=one@example.org&to=two@example.org&Cc=three@example.org"
                + "&CC=four@example.org&bcc=five@example.org&BCC=six@example.org"
                + "&Subject=First&SUBJECT=Second&Body=First body&body=Second body")
        #expect(link.to == ["one@example.org", "two@example.org"])
        #expect(link.cc == ["three@example.org", "four@example.org"])
        #expect(link.bcc == ["five@example.org", "six@example.org"])
        #expect(link.subject == "First", "the first subject wins")
        #expect(link.body == "First body", "the first body wins")
    }

    @Test func anEmptyLinkOpensAnEmptyMessage() throws {
        for text in ["mailto:", "mailto:?", "mailto:,,,", "MAILTO:"] {
            #expect(try MailtoLink.parse(text) == MailtoLink(), "\(text)")
        }
        let blank = try MailtoLink.parse("mailto:?subject=&body=")
        #expect(blank.subject == "" && blank.body == "")
    }

    @Test func anythingElseIsNotAnEmailLink() {
        let others = [
            "", "mailto", "https://example.org/mailto:a@example.org", "x-mailto:a@example.org",
        ]
        for text in others {
            #expect(throws: MailtoLinkError.notMailto) { try MailtoLink.parse(text) }
        }
    }

    @Test func aFoundationURLParsesLikeItsText() throws {
        let url = try #require(URL(string: "mailto:one@example.org?subject=Hi"))
        #expect(try MailtoLink.parse(url) == MailtoLink(to: ["one@example.org"], subject: "Hi"))
    }

    @Test func percentDecodingIsUtf8AndPlusStaysAPlus() throws {
        let link = try MailtoLink.parse(
            "mailto:%6Fne@example.org?subject=caf%C3%A9+tea%20100%25&body=%E6%9D%B1%E4%BA%AC+Kyoto")
        #expect(link.to == ["one@example.org"])
        #expect(link.subject == "café+tea 100%")
        #expect(link.body == "東京+Kyoto")

        // Unescaped text passes through as the UTF-8 it is, and a `%`
        // that begins no escape is a literal percent sign.
        let literal = try MailtoLink.parse("mailto:one@example.org?subject=naïve 50% off")
        #expect(literal.subject == "naïve 50% off")
    }

    @Test func bytesThatAreNotUtf8RefuseTheLink() {
        for text in ["mailto:?subject=%FF", "mailto:%C3%28@example.org", "mailto:?body=%E6%9D"] {
            #expect(throws: MailtoLinkError.invalidEncoding) { try MailtoLink.parse(text) }
        }
    }

    @Test func everyOtherHeaderAndAFragmentAreIgnored() throws {
        let link = try MailtoLink.parse(
            "mailto:one@example.org?attach=/etc/passwd&attachment=secret&from=me@example.org"
                + "&in-reply-to=%3Cid%40example.org%3E&reply-to=other@example.org"
                + "&to=two@example.org&subject=S&body=B#fragment=ignored")
        #expect(
            link == MailtoLink(to: ["one@example.org", "two@example.org"], subject: "S", body: "B"))

        // A field without a value names no header, and an encoded
        // header name is another name.
        let odd = try MailtoLink.parse("mailto:one@example.org?subject&sub%6Aect=S")
        #expect(odd == MailtoLink(to: ["one@example.org"]))
        #expect(try MailtoLink.parse("mailto:one@example.org#to=two@example.org")
            == MailtoLink(to: ["one@example.org"]))
    }

    @Test func controlCharactersCannotInjectAHeader() throws {
        let link = try MailtoLink.parse(
            "mailto:one@example.org%0D%0ABcc:%20hidden@example.org"
                + "?subject=Hi%0D%0ABcc:%20hidden@example.org"
                + "&cc=two@example.org%0A%00x&bcc=three@example.org%7F")
        #expect(link.to == ["one@example.orgBcc: hidden@example.org"])
        #expect(link.subject == "HiBcc: hidden@example.org")
        #expect(link.cc == ["two@example.orgx"])
        #expect(link.bcc == ["three@example.org"])

        // Raw control characters and a C1 control are removed the same way.
        let raw = try MailtoLink.parse("mailto:one@example.org?subject=a\r\nb\u{0}c\u{7F}d\u{85}e")
        #expect(raw.subject == "abcde")
    }

    @Test func surroundingWhitespaceAndEmptyEntriesAreNoAddress() throws {
        let link = try MailtoLink.parse("mailto:%20one@example.org%20, ,two@example.org,")
        #expect(link.to == ["one@example.org", "two@example.org"])
    }

    @Test func aCommaSeparatesBeforeDecoding() throws {
        // An encoded comma stays inside its address, so the link names
        // two addresses and not three.
        let link = try MailtoLink.parse("mailto:one%2Ctwo@example.org,three@example.org")
        #expect(link.to == ["one,two@example.org", "three@example.org"])
    }

    @Test func aBodyNormalizesLineBreaksAndKeepsOnlyTab() throws {
        let link = try MailtoLink.parse("mailto:?body=a%0D%0Ab%0Dc%0Ad%09e%00f%7Fg%C2%85h")
        #expect(link.body == "a\nb\nc\nd\tefgh")
        #expect(try MailtoLink.parse("mailto:?body=x%0D%0D%0Ay").body == "x\n\ny")
        #expect(try MailtoLink.parse("mailto:?body=z%0D").body == "z\n")
    }

    @Test func overLimitStopsBeforeDecodingLaterAddresses() throws {
        let path = Array(repeating: "a@example.org", count: 98).joined(separator: ",")
        let link = "mailto:\(path)?cc=b@example.org&bcc=%20,,c@example.org"
        #expect(try MailtoLink.parse(link).bcc == ["c@example.org"])
        #expect(throws: MailtoLinkError.tooManyRecipients) {
            try MailtoLink.parse(link + "&to=d@example.org,%FF")
        }
    }

    @Test func aHundredRecipientsAreAcceptedAndOneMoreRefusesTheLink() throws {
        let hundred = (0..<100).map { "user\($0)@example.org" }.joined(separator: ",")
        #expect(try MailtoLink.parse("mailto:\(hundred)").to.count == 100)

        let oneMore = (0..<101).map { "user\($0)@example.org" }.joined(separator: ",")
        #expect(throws: MailtoLinkError.tooManyRecipients) {
            try MailtoLink.parse("mailto:\(oneMore)")
        }

        // The limit counts all three fields together.
        let spread = (0..<40).map { "to\($0)@example.org" }.joined(separator: ",")
            + "?cc=" + (0..<40).map { "cc\($0)@example.org" }.joined(separator: ",")
            + "&bcc=" + (0..<21).map { "bcc\($0)@example.org" }.joined(separator: ",")
        #expect(throws: MailtoLinkError.tooManyRecipients) {
            try MailtoLink.parse("mailto:\(spread)")
        }
    }

    @Test func aSubjectOf998CharactersIsAcceptedAndOneMoreRefusesTheLink() throws {
        let accepted = String(repeating: "a", count: 998)
        #expect(try MailtoLink.parse("mailto:?subject=\(accepted)").subject == accepted)

        let refused = String(repeating: "a", count: 999)
        #expect(throws: MailtoLinkError.subjectTooLong) {
            try MailtoLink.parse("mailto:?subject=\(refused)")
        }

        // The limit counts decoded characters: 998 of them take more
        // bytes in the URL.
        let encoded = String(repeating: "%C3%A9", count: 998)
        #expect(try MailtoLink.parse("mailto:?subject=\(encoded)").subject?.count == 998)
    }

    @Test func aBodyOf64KiBIsAcceptedAndOneByteMoreRefusesTheLink() throws {
        let accepted = String(repeating: "a", count: 64 * 1024)
        #expect(try MailtoLink.parse("mailto:?body=\(accepted)").body == accepted)

        let refused = String(repeating: "a", count: 64 * 1024 + 1)
        #expect(throws: MailtoLinkError.bodyTooLarge) {
            try MailtoLink.parse("mailto:?body=\(refused)")
        }
    }

    @Test func aUrlOf128KiBIsAcceptedAndOneByteMoreRefusesTheLink() throws {
        // The padding sits in a header nothing reads, so only the URL's
        // own limit can refuse it.
        let prefix = "mailto:one@example.org?x="
        let accepted = prefix + String(repeating: "a", count: 128 * 1024 - prefix.utf8.count)
        #expect(accepted.utf8.count == 128 * 1024)
        #expect(try MailtoLink.parse(accepted) == MailtoLink(to: ["one@example.org"]))

        let refused = accepted + "a"
        #expect(throws: MailtoLinkError.urlTooLong) { try MailtoLink.parse(refused) }
    }

    @Test func everyRefusalNamesItselfWithoutTheLinksText() {
        let reasons: [MailtoLinkError] = [
            .notMailto, .urlTooLong, .tooManyRecipients, .subjectTooLong, .bodyTooLarge,
            .invalidEncoding, .unusableAddress,
        ]
        for reason in reasons {
            #expect(reason.errorDescription?.isEmpty == false)
            #expect(!(reason.errorDescription ?? "").contains("example.org"))
        }
    }

    @Test func theComposersParserChecksEveryAddress() async throws {
        let source = FakeRecipientSource()
        let link = try MailtoLink.parse(
            "mailto:one@example.org,two@example.org?cc=three@example.org&bcc=four@example.org")
        let recipients = try await link.checkedRecipients(source: source)
        #expect(recipients == MailtoRecipients(
            to: [DraftRecipient(address: "one@example.org", name: nil),
                DraftRecipient(address: "two@example.org", name: nil)],
            cc: [DraftRecipient(address: "three@example.org", name: nil)],
            bcc: [DraftRecipient(address: "four@example.org", name: nil)]))
        #expect(await source.asked == [
            "one@example.org", "two@example.org", "three@example.org", "four@example.org",
        ])
    }

    @Test func anAddressTheParserRefusesRefusesTheWholeLink() async throws {
        let source = FakeRecipientSource()
        let link = try MailtoLink.parse("mailto:one@example.org,broken?cc=three@example.org")
        await #expect(throws: CoreFailure.invalidInput(field: "recipients", message: "unusable")) {
            try await link.checkedRecipients(source: source)
        }
        #expect(await source.asked == ["one@example.org", "broken"], "no field is skipped")
    }

    @Test func anAddressThatIsNotOneMailboxRefusesTheWholeLink() async throws {
        let source = FakeRecipientSource()
        await source.answerTwoMailboxes(for: ["one,two@example.org"])
        let link = try MailtoLink.parse("mailto:one%2Ctwo@example.org")
        await #expect(throws: MailtoLinkError.unusableAddress) {
            try await link.checkedRecipients(source: source)
        }
    }
}
