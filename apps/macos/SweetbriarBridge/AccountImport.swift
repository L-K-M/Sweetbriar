// Native onboarding (M2.19). A preview is deliberately incapable of
// signing in. Only the normal IMAP form can turn a row into a request.
import Foundation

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
        let fields = [name, host, username, email, senderName]
        guard fields.allSatisfy({ field in
            field.utf8.count <= 512 && !field.unicodeScalars.contains {
                $0.properties.isBidiControl || CharacterSet.controlCharacters.contains($0)
                    || CharacterSet.newlines.contains($0)
            }
        }) else { return nil }

        let server = host.trimmingCharacters(in: .whitespaces).lowercased()
        let login = username.trimmingCharacters(in: .whitespaces)
        let primary = email.trimmingCharacters(in: .whitespaces)
        let address = primary.isEmpty ? login : primary
        let parts = address.split(separator: "@", omittingEmptySubsequences: false)
        guard Self.isServerName(server), let port = UInt16(exactly: port), port > 0,
              !login.isEmpty, parts.count == 2, parts.allSatisfy({ !$0.isEmpty }),
              !address.contains(where: \.isWhitespace) else { return nil }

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

public struct AccountImportPreview: Sendable {
    public let accounts: [ImportedImapAccount]
    public let skipped: Int
    private var existing: Set<String> = []
    private var completed: Set<String> = []

    init(rows: [ImportedImapAccount?]) {
        accounts = rows.compactMap { $0 }
        skipped = rows.count - accounts.count
    }

    public func alreadyAdded(_ account: ImportedImapAccount) -> Bool {
        completed.contains(account.retryKey) || existing.contains(account.email.lowercased())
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
        return accounts.contains { !updated.alreadyAdded($0) }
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
        let rows: [ImportedImapAccount?]
        switch source {
        case .mailMaven(let url): rows = try MailMavenBackup.read(url)
        case .appleMail(let pid): rows = try AppleMailAccounts.read(processID: pid)
        case .thunderbird(let profile): rows = try ThunderbirdProfile.read(profile: profile)
        }
        try Task.checkCancellation()
        var preview = Self(rows: rows)
        guard !preview.accounts.isEmpty else { return preview }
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
