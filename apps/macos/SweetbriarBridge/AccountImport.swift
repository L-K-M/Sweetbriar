// Native onboarding (M2.19). A preview is deliberately incapable of
// signing in. Only the normal IMAP form or Microsoft 365 sign-in can turn
// a row into a request.
import Foundation

/// What every imported account is held to before it is shown.
private enum ImportedText {
    /// Short text without control, line break or direction characters.
    static func isPlain(_ fields: [String]) -> Bool {
        fields.allSatisfy { field in
            field.utf8.count <= 512 && !field.unicodeScalars.contains {
                $0.properties.isBidiControl || CharacterSet.controlCharacters.contains($0)
                    || CharacterSet.newlines.contains($0)
            }
        }
    }

    /// The primary address, or the username where there is none.
    static func address(primary: String, username: String) -> String? {
        let primary = primary.trimmingCharacters(in: .whitespaces)
        let address = primary.isEmpty ? username.trimmingCharacters(in: .whitespaces) : primary
        let parts = address.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty }),
              !address.contains(where: \.isWhitespace) else { return nil }
        return address
    }
}

public struct ImportedImapAccount: Sendable, Equatable {
    // A fresh form on Back must still replay a possibly committed add
    // for this row. Other rows have independent keys and credentials.
    fileprivate let retryKey = UUID().uuidString
    public let displayName: String
    public let host: String
    public let port: UInt16
    public let security: EndpointSecurity
    public let username: String
    public let email: String
    public let senderName: String

    init?(name: String, host: String, port: Int, ssl: Bool,
          username: String, email: String, senderName: String) {
        guard ImportedText.isPlain([name, host, username, email, senderName]) else { return nil }

        let server = host.trimmingCharacters(in: .whitespaces).lowercased()
        let login = username.trimmingCharacters(in: .whitespaces)
        guard Self.isServerName(server), let port = UInt16(exactly: port), port > 0, !login.isEmpty,
              let address = ImportedText.address(primary: email, username: username) else { return nil }

        self.displayName = name.trimmingCharacters(in: .whitespaces)
        self.host = server
        self.port = port
        // A source without implicit TLS must still negotiate STARTTLS.
        self.security = ssl && port != ImapAccountSetupModel.startTlsPort ? .tls : .startTls
        self.username = login
        self.email = address
        self.senderName = senderName.trimmingCharacters(in: .whitespaces)
    }

    // Accept DNS names only. In particular, don't offer a local Proton
    // Bridge endpoint, an IP literal, or a URL with embedded credentials.
    private static func isServerName(_ host: String) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard host.utf8.count <= 253, labels.count > 1, let last = labels.last,
              last != "localhost", last.first?.isLetter == true else { return false }
        return labels.allSatisfy { label in
            (1...63).contains(label.utf8.count) && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
    }

    @MainActor
    public func review(using source: any ImapAccountSetupSource) -> ImapAccountSetupModel {
        let model = ImapAccountSetupModel(source: source, idempotencyKey: retryKey)
        model.displayName = displayName
        model.host = host
        model.security = security
        model.port = port
        model.username = username
        model.email = email
        model.senderName = senderName
        return model
    }
}

/// An Exchange mailbox set up in another app. Sweetbriar reaches those in
/// Microsoft 365, with Microsoft's sign-in (spec/04-sync-graph).
public struct ImportedExchangeAccount: Sendable, Equatable, Identifiable {
    public enum Server: Sendable, Equatable {
        case microsoft365
        /// Outlook.com, whose personal accounts can't use Microsoft 365
        /// sign-in as Sweetbriar has it.
        case personal
        /// An organization's own Exchange server, which Sweetbriar has no
        /// way to read.
        case own(String)
    }

    public let id = UUID()
    public let displayName: String
    public let email: String
    public let server: Server

    /// `host` is nil where the source names no server of its own.
    init?(name: String, host: String?, username: String, email: String) {
        guard ImportedText.isPlain([name, host ?? "", username, email]),
              let address = ImportedText.address(primary: email, username: username) else { return nil }
        self.displayName = name.trimmingCharacters(in: .whitespaces)
        self.email = address
        let host = host?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        if !host.isEmpty, !Self.isMicrosoft365(host) {
            self.server = .own(host)
        } else {
            self.server = Self.isPersonal(address) ? .personal : .microsoft365
        }
    }

    /// An address Microsoft gives out itself, such as `outlook.com`,
    /// `hotmail.co.uk` or `live.nl`.
    private static func isPersonal(_ address: String) -> Bool {
        guard let domain = address.lowercased().split(separator: "@").last else { return false }
        return domain.wholeMatch(of: /(outlook|hotmail|live|msn)\.(com|[a-z]{2}|com?\.[a-z]{2})/) != nil
    }

    /// The public cloud only. Microsoft's national clouds have other
    /// names, and Sweetbriar can't sign in there.
    private static func isMicrosoft365(_ host: String) -> Bool {
        ["office365.com", "office.com", "outlook.com"].contains { host == $0 || host.hasSuffix("." + $0) }
    }
}

/// One entry of a source, in its order.
enum ImportedRow: Sendable {
    case imap(ImportedImapAccount), exchange(ImportedExchangeAccount), skipped

    init(_ account: ImportedImapAccount?) {
        self = account.map(Self.imap) ?? .skipped
    }
}

public struct AccountImportPreview: Sendable {
    public let accounts: [ImportedImapAccount]
    public let exchange: [ImportedExchangeAccount]
    public let skipped: Int
    private var existing: Set<String> = []
    private var completed: Set<String> = []

    init(rows: [ImportedRow]) {
        accounts = rows.compactMap { if case .imap(let account) = $0 { account } else { nil } }
        exchange = rows.compactMap { if case .exchange(let account) = $0 { account } else { nil } }
        skipped = rows.count - accounts.count - exchange.count
    }

    public var isEmpty: Bool { accounts.isEmpty && exchange.isEmpty }

    /// Whether an account that can be added is still to be added.
    public var hasAnotherAccount: Bool {
        accounts.contains { !alreadyAdded($0) }
            || exchange.contains { $0.server == .microsoft365 && !alreadyAdded($0) }
    }

    public func alreadyAdded(_ account: ImportedImapAccount) -> Bool {
        completed.contains(account.retryKey) || existing.contains(account.email.lowercased())
    }

    public func alreadyAdded(_ account: ImportedExchangeAccount) -> Bool {
        existing.contains(account.email.lowercased())
    }

    /// Record the mailbox a Microsoft sign-in for `account` connected.
    /// Microsoft's page can sign in another one, whose address this
    /// returns; `account` is then still to be added.
    public mutating func recordSignIn(
        _ account: ImportedExchangeAccount, connected accountID: String, catalog: any ComposeCatalogSource
    ) async -> String? {
        let identities = try? await catalog.composeCatalog(preferredAccountId: nil).identities
        let addresses = (identities ?? []).filter { $0.accountId == accountID }.sorted { $0.isDefault && !$1.isDefault }
            .map(\.email)
        // Without an answer, trust the address Microsoft was asked for.
        guard let primary = addresses.first else {
            existing.insert(account.email.lowercased())
            return nil
        }
        existing.formUnion(addresses.map { $0.lowercased() })
        return alreadyAdded(account) ? nil : primary
    }

    @MainActor
    public mutating func recordAddition(_ model: ImapAccountSetupModel) {
        guard case .added = model.phase else { return }
        completed.insert(model.idempotencyKey)
        existing.insert(model.address.lowercased())
    }

    @MainActor
    public func hasAnotherAccount(after model: ImapAccountSetupModel) -> Bool {
        guard case .added = model.phase else { return false }
        var updated = self
        updated.recordAddition(model)
        return updated.hasAnotherAccount
    }

    public enum Source: Sendable, Equatable {
        case mailMaven(URL)
        case appleMail(processID: pid_t)
        /// Thunderbird's default profile, or the profile folder given.
        case thunderbird(profile: URL?)
    }

    public enum Failure: Error, LocalizedError {
        case unreadableBackup, invalidBackup, tooLarge, automationDenied, mailUnavailable, catalog
        case unreadableProfile, profileTooLarge

        public var errorDescription: String? {
            switch self {
            case .unreadableBackup:
                "Couldn’t read MailMaven’s settings. Choose MailAccounts.plist from its SettingsBackup folder."
            case .invalidBackup:
                "This file doesn’t contain MailMaven account settings. Choose MailAccounts.plist."
            case .tooLarge:
                "This backup is too large. Choose a MailAccounts.plist file under 4 MB with up to 256 accounts."
            case .automationDenied:
                "Allow Sweetbriar to access Mail in System Settings → Privacy & Security → Automation, then try again."
            case .mailUnavailable:
                "Couldn’t read Apple Mail accounts. Open Mail and try again."
            case .catalog:
                "Couldn’t check your existing accounts. Try again when the archive is available."
            case .unreadableProfile:
                "Couldn’t read Thunderbird’s profile. Check that ~/Library/Thunderbird "
                    + "holds a profile folder with a prefs.js file."
            case .profileTooLarge:
                "Thunderbird’s profile is too large. Sweetbriar reads a prefs.js under 16 MB with up to 256 accounts."
            }
        }
    }

    public static func load(_ source: Source, catalog: any ComposeCatalogSource) async throws -> Self {
        let rows: [ImportedRow]
        switch source {
        case .mailMaven(let url): rows = try MailMavenBackup.read(url)
        case .appleMail(let pid): rows = try AppleMailAccounts.read(processID: pid).map(ImportedRow.init)
        case .thunderbird(let profile): rows = try ThunderbirdProfile.read(profile: profile).map(ImportedRow.init)
        }
        try Task.checkCancellation()
        var preview = Self(rows: rows)
        guard !preview.isEmpty else { return preview }
        do {
            let catalog = try await catalog.composeCatalog(preferredAccountId: nil)
            for identity in catalog.identities where identity.accountKind != .local {
                preview.existing.insert(identity.email.lowercased())
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Failure.catalog
        }
        return preview
    }
}
