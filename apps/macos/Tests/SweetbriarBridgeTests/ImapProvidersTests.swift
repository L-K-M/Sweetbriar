// `ImapProviders` (spec/08 "IMAP account setup"): the table's documented
// settings and notes, the domain lookup, and how a pasted password is
// cleaned. No expectation shows a password: each one compares a Bool.

import Foundation
import Testing
@testable import SweetbriarBridge

/// The settings every listed domain with a password documents.
private func documented() -> [String: (host: String, port: UInt16, security: EndpointSecurity)] {
    [
        "icloud.com": ("imap.mail.me.com", 993, .tls),
        "me.com": ("imap.mail.me.com", 993, .tls),
        "mac.com": ("imap.mail.me.com", 993, .tls),
        "gmail.com": ("imap.gmail.com", 993, .tls),
        "googlemail.com": ("imap.gmail.com", 993, .tls),
        "yahoo.com": ("imap.mail.yahoo.com", 993, .tls),
        "ymail.com": ("imap.mail.yahoo.com", 993, .tls),
        "rocketmail.com": ("imap.mail.yahoo.com", 993, .tls),
        "aol.com": ("export.imap.aol.com", 993, .tls),
        "fastmail.com": ("imap.fastmail.com", 993, .tls),
        "fastmail.fm": ("imap.fastmail.com", 993, .tls),
        "gmx.net": ("imap.gmx.net", 993, .tls),
        "gmx.de": ("imap.gmx.net", 993, .tls),
        "gmx.at": ("imap.gmx.net", 993, .tls),
        "gmx.ch": ("imap.gmx.net", 993, .tls),
        "gmx.com": ("imap.gmx.com", 993, .tls),
        "web.de": ("imap.web.de", 993, .tls),
        "mailbox.org": ("imap.mailbox.org", 993, .tls),
        "posteo.de": ("posteo.de", 993, .tls),
        "posteo.net": ("posteo.de", 993, .tls),
        "bluewin.ch": ("imaps.bluewin.ch", 993, .tls),
        "ik.me": ("mail.infomaniak.com", 993, .tls),
    ]
}

private let oauthDomains = ["outlook.com", "hotmail.com", "live.com", "msn.com"]

/// Compare a password with what it should be without putting either
/// value into a failure message (spec/10).
private func expectPassword(_ password: String, is expected: String,
                            sourceLocation: SourceLocation = #_sourceLocation) {
    let same = password.utf8.elementsEqual(expected.utf8)
    #expect(same, "the password isn't the expected one", sourceLocation: sourceLocation)
}

@Test func theTableListsExactlyTheDocumentedDomains() {
    let listed = ImapProviders.entries.flatMap(\.domains)
    let expected = Set(documented().keys).union(oauthDomains)
    #expect(Set(listed) == expected)
    #expect(listed.count == expected.count, "a domain is listed twice")
}

@Test func eachDomainResolvesToItsDocumentedSettings() {
    for (domain, expected) in documented() {
        let settings = ImapProviders.provider(forDomain: domain)?.settings
        #expect(settings?.host == expected.host, "\(domain) host")
        #expect(settings?.port == expected.port, "\(domain) port")
        #expect(settings?.security == expected.security, "\(domain) security")
    }
}

@Test func microsoftDomainsGetANoteAndNoSettings() {
    for domain in oauthDomains {
        let provider = ImapProviders.provider(forDomain: domain)
        #expect(provider?.settings == nil, "\(domain) has no password settings")
        #expect(provider?.note == "Microsoft doesn't accept a password for this address, "
            + "so it can't be added here.")
    }
}

@Test func theNotesSayWhatEachProviderNeeds() {
    let notes: [String: String] = [
        "icloud.com": "iCloud needs an app-specific password. Create one at account.apple.com.",
        "gmail.com": "Gmail needs an app password. Create one in your Google Account settings.",
        "yahoo.com": "Yahoo needs an app password. Create one in your Yahoo account "
            + "security settings.",
        "aol.com": "AOL needs an app password. Create one in your AOL account security settings.",
        "fastmail.com": "Fastmail needs an app password. Create one in your Fastmail settings.",
        "gmx.net": "Turn on IMAP access in GMX's email settings first.",
        "gmx.com": "Turn on IMAP access in GMX's email settings first.",
        "web.de": "Turn on IMAP access in WEB.DE's email settings first.",
        "ik.me": "Infomaniak needs a device password. Create one in its Mail web app, "
            + "under Devices.",
    ]
    for (domain, expected) in notes {
        #expect(ImapProviders.provider(forDomain: domain)?.note == expected, "\(domain)")
    }
    for domain in ["mailbox.org", "posteo.de", "bluewin.ch"] {
        #expect(ImapProviders.provider(forDomain: domain)?.note == nil, "\(domain)")
    }
}

@Test func theLookupIgnoresCaseAndSurroundingSpace() {
    #expect(ImapProviders.provider(forDomain: " GMX.DE ")?.settings?.host == "imap.gmx.net")
    #expect(ImapProviders.provider(forAddress: " Owner@Gmail.COM ")?.name == "Gmail")
    #expect(ImapProviders.provider(forAddress: "owner") == nil, "a username alone names no domain")
    #expect(ImapProviders.provider(forAddress: "owner@example.org") == nil)
    #expect(ImapProviders.provider(forAddress: "") == nil)
}

@Test func surroundingWhitespaceAndLineBreaksGo() {
    let posteo = ImapProviders.provider(forDomain: "posteo.de")
    expectPassword(ImapProviders.cleanedPassword("  secret\n", for: nil), is: "secret")
    expectPassword(ImapProviders.cleanedPassword("\t secret \r\n", for: posteo), is: "secret")
    expectPassword(ImapProviders.cleanedPassword(" \n ", for: nil), is: "")
    expectPassword(ImapProviders.cleanedPassword("two words", for: nil), is: "two words")
}

@Test func groupedAppPasswordsLoseTheirInnerSpaces() {
    for domain in ["gmail.com", "yahoo.com", "aol.com"] {
        let provider = ImapProviders.provider(forDomain: domain)
        expectPassword(
            ImapProviders.cleanedPassword("abcd efgh ijkl mnop", for: provider),
            is: "abcdefghijklmnop"
        )
        expectPassword(
            ImapProviders.cleanedPassword(" abcd efgh\nijkl mnop ", for: provider),
            is: "abcdefghijklmnop"
        )
        expectPassword(
            ImapProviders.cleanedPassword("ABCD 1234 efgh 5678", for: provider),
            is: "ABCD1234efgh5678"
        )
        expectPassword(
            ImapProviders.cleanedPassword("abcdefghijklmnop", for: provider), is: "abcdefghijklmnop"
        )
    }
}

@Test func onlySixteenLettersOrDigitsAreJoined() {
    let gmail = ImapProviders.provider(forDomain: "gmail.com")
    expectPassword(
        ImapProviders.cleanedPassword("abcd efgh ijkl mno", for: gmail), is: "abcd efgh ijkl mno"
    )
    expectPassword(
        ImapProviders.cleanedPassword("abcd efgh ijkl mnopq", for: gmail),
        is: "abcd efgh ijkl mnopq"
    )
    expectPassword(
        ImapProviders.cleanedPassword("abcd efgh ijkl mno!", for: gmail), is: "abcd efgh ijkl mno!"
    )
    expectPassword(
        ImapProviders.cleanedPassword("abcd-efgh-ijkl-mnop", for: gmail), is: "abcd-efgh-ijkl-mnop"
    )
    expectPassword(
        ImapProviders.cleanedPassword("abcd efgh ijkl mno\u{e9}", for: gmail),
        is: "abcd efgh ijkl mno\u{e9}"
    )
}

@Test func aPasswordWithAnInnerSpaceIsOtherwiseLeftAlone() {
    for domain in ["icloud.com", "fastmail.com", "posteo.de"] {
        let provider = ImapProviders.provider(forDomain: domain)
        expectPassword(
            ImapProviders.cleanedPassword("abcd efgh ijkl mnop", for: provider),
            is: "abcd efgh ijkl mnop"
        )
    }
    expectPassword(
        ImapProviders.cleanedPassword("abcd efgh ijkl mnop", for: nil), is: "abcd efgh ijkl mnop"
    )
}
