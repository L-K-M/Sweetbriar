// Known IMAP providers (spec/08 "IMAP account setup"): the static table
// the sheet fills the server fields from, the note shown under the
// password field, and how a pasted password is cleaned. Free of AppKit
// so the bridge tests exercise it.
//
// The table lists only providers whose own help pages name the IMAP
// server and that accept a password over IMAP (checked in December
// 2026). A provider that needs OAuth gets a note and no settings.
// Nothing here contacts a server or opens a link.

import Foundation

/// One provider's published IMAP settings and its setup note.
public struct ImapProvider: Sendable, Equatable {
    /// The server, port and security the provider documents; `nil`
    /// when it takes no password over IMAP.
    public struct Settings: Sendable, Equatable {
        public let host: String
        public let port: UInt16
        public let security: EndpointSecurity
    }

    /// The name its note speaks of.
    public let name: String
    public let settings: Settings?
    /// One plain-text sentence for the password field, or `nil` when
    /// the provider needs nothing said.
    public let note: String?
    /// True when the provider shows app passwords in space-separated
    /// groups of four, so a pasted one carries spaces that the server
    /// never sees.
    public let groupsAppPasswords: Bool

    init(name: String, settings: Settings? = nil, note: String? = nil,
         groupsAppPasswords: Bool = false) {
        self.name = name
        self.settings = settings
        self.note = note
        self.groupsAppPasswords = groupsAppPasswords
    }
}

/// The provider table and the decisions taken from it.
public enum ImapProviders {
    struct Entry: Sendable {
        let domains: [String]
        let provider: ImapProvider
    }

    /// Every listed provider documents implicit TLS on 993.
    private static func tls(_ host: String) -> ImapProvider.Settings {
        ImapProvider.Settings(host: host, port: 993, security: .tls)
    }

    static let entries: [Entry] = [
        Entry(domains: ["icloud.com", "me.com", "mac.com"], provider: ImapProvider(
            name: "iCloud", settings: tls("imap.mail.me.com"),
            note: "iCloud needs an app-specific password. Create one at account.apple.com."
        )),
        Entry(domains: ["gmail.com", "googlemail.com"], provider: ImapProvider(
            name: "Gmail", settings: tls("imap.gmail.com"),
            note: "Gmail needs an app password. Create one in your Google Account settings.",
            groupsAppPasswords: true
        )),
        Entry(domains: ["yahoo.com", "ymail.com", "rocketmail.com"], provider: ImapProvider(
            name: "Yahoo", settings: tls("imap.mail.yahoo.com"),
            note: "Yahoo needs an app password. Create one in your Yahoo account security settings.",
            groupsAppPasswords: true
        )),
        Entry(domains: ["aol.com"], provider: ImapProvider(
            name: "AOL", settings: tls("export.imap.aol.com"),
            note: "AOL needs an app password. Create one in your AOL account security settings.",
            groupsAppPasswords: true
        )),
        Entry(domains: ["fastmail.com", "fastmail.fm"], provider: ImapProvider(
            name: "Fastmail", settings: tls("imap.fastmail.com"),
            note: "Fastmail needs an app password. Create one in your Fastmail settings."
        )),
        Entry(domains: ["gmx.net", "gmx.de", "gmx.at", "gmx.ch"], provider: ImapProvider(
            name: "GMX", settings: tls("imap.gmx.net"), note: gmxNote
        )),
        Entry(domains: ["gmx.com"], provider: ImapProvider(
            name: "GMX", settings: tls("imap.gmx.com"), note: gmxNote
        )),
        Entry(domains: ["web.de"], provider: ImapProvider(
            name: "WEB.DE", settings: tls("imap.web.de"),
            note: "Turn on IMAP access in WEB.DE's email settings first."
        )),
        Entry(domains: ["mailbox.org"], provider: ImapProvider(
            name: "mailbox.org", settings: tls("imap.mailbox.org")
        )),
        Entry(domains: ["posteo.de", "posteo.net"], provider: ImapProvider(
            name: "Posteo", settings: tls("posteo.de")
        )),
        Entry(domains: ["bluewin.ch"], provider: ImapProvider(
            name: "Bluewin", settings: tls("imaps.bluewin.ch")
        )),
        Entry(domains: ["ik.me"], provider: ImapProvider(
            name: "Infomaniak", settings: tls("mail.infomaniak.com"),
            note: "Infomaniak needs a device password. Create one in its Mail web app, under Devices."
        )),
        Entry(domains: ["outlook.com", "hotmail.com", "live.com", "msn.com"], provider: ImapProvider(
            name: "Microsoft",
            note: "Microsoft doesn't accept a password for this address, so it can't be added here."
        )),
    ]

    private static let gmxNote = "Turn on IMAP access in GMX's email settings first."

    private static let byDomain: [String: ImapProvider] = {
        var byDomain: [String: ImapProvider] = [:]
        for entry in entries {
            for domain in entry.domains { byDomain[domain] = entry.provider }
        }
        return byDomain
    }()

    /// The provider for a domain such as `gmail.com`, matched without
    /// regard to case.
    public static func provider(forDomain domain: String) -> ImapProvider? {
        byDomain[domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
    }

    /// The provider for an address's domain; `nil` when the text has no
    /// `@` or its domain is not listed.
    public static func provider(forAddress address: String) -> ImapProvider? {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let at = address.lastIndex(of: "@") else { return nil }
        return provider(forDomain: String(address[address.index(after: at)...]))
    }

    /// The password as the server should receive it. Surrounding
    /// whitespace and line breaks go, as they do for every field. A
    /// provider that shows app passwords in groups also gets its inner
    /// spaces removed, but only when exactly 16 ASCII letters or digits
    /// remain, so a password the user typed with a space in it stays
    /// as typed.
    public static func cleanedPassword(_ password: String, for provider: ImapProvider?) -> String {
        let trimmed = password.trimmingCharacters(in: .whitespacesAndNewlines)
        guard provider?.groupsAppPasswords == true else { return trimmed }
        let joined = trimmed.filter { !$0.isWhitespace }
        guard joined.count == 16,
              joined.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) })
        else { return trimmed }
        return joined
    }
}
