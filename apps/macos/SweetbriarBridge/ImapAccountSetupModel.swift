// `ImapAccountSetupModel`: the IMAP account sheet's state (plan M2.18;
// spec/07 `add_imap_account`, spec/10 "Generic IMAP"), free of AppKit so
// the bridge tests exercise it.
//
//   fields ─► submit ─► added (needsAttention?)
//                 └───► failed (field?) ─► fields kept for correction
//
// A known address's domain fills in the server fields the user has not
// typed in (ImapProviders), and its provider's note shows under the
// password field.
//
// Adding is the connection test: the core connects with the system's
// certificate checks, logs in and reads the mailboxes before it stores
// anything, so there is no separate test step that could pass while
// the add fails. One idempotency key serves the sheet's whole life, so
// a resubmit after a lost answer replays the first account instead of
// adding a second (spec/07).

import Foundation
import Observation

@MainActor
@Observable
public final class ImapAccountSetupModel {
    /// IMAP over implicit TLS and over STARTTLS (RFC 8314, RFC 3501).
    public static let tlsPort: UInt16 = 993
    nonisolated public static let startTlsPort: UInt16 = 143

    /// The fields the sheet tidies once the user leaves them.
    public enum Field: Sendable {
        case host
        case username
        case password
        case email
    }

    /// Where submission stands.
    public enum Phase: Sendable, Equatable {
        case editing
        case submitting
        /// The account exists; `needsAttention` when its password could
        /// not be stored (it waits in `needs_attention`, nothing lost).
        case added(accountId: String, needsAttention: CredentialPause?)
    }

    /// The account's name in the sidebar; empty uses the email address.
    public var displayName = ""
    public var host = ""
    public var port: UInt16 = ImapAccountSetupModel.tlsPort
    /// Switching security moves the port between the two standard
    /// ports, but never overrides a port the user typed.
    public var security: EndpointSecurity = .tls {
        didSet {
            guard security != oldValue, port == Self.standardPort(oldValue) else { return }
            port = Self.standardPort(security)
        }
    }
    /// The username; empty uses the email address.
    public var username = ""
    /// Cleared once the account exists.
    public var password = ""
    /// The account's address; empty uses the username when it is one.
    public var email = ""
    /// The name the account's address goes by, trimmed; may be empty.
    public var senderName = ""

    public private(set) var phase: Phase = .editing
    /// The last submission failure.
    public private(set) var failure: CoreFailure?

    /// The sheet's one idempotency key (spec/07).
    public let idempotencyKey: String

    private let source: any ImapAccountSetupSource

    /// The server fields as the sheet itself last left them. A field
    /// that holds something else is the user's and is never replaced.
    private var sheetHost = ""
    private var sheetPort = ImapAccountSetupModel.tlsPort
    private var sheetSecurity: EndpointSecurity = .tls

    public init(source: any ImapAccountSetupSource, idempotencyKey: String = UUID().uuidString) {
        self.source = source
        self.idempotencyKey = idempotencyKey
    }

    /// What is still missing before Add can run, in field order; empty
    /// when the sheet can submit.
    public var missing: [String] {
        var missing: [String] = []
        if !address.contains("@") { missing.append("an email address") }
        if trimmed(host).isEmpty { missing.append("the server") }
        if port == 0 { missing.append("the port") }
        if cleanedPassword.isEmpty { missing.append("the password") }
        return missing
    }

    public var canSubmit: Bool { phase == .editing && missing.isEmpty }

    /// The address the account is known by: the email field, or the
    /// username when it is an address.
    public var address: String {
        let email = trimmed(email)
        return email.isEmpty ? trimmed(username) : email
    }

    /// The username the server gets.
    private var login: String {
        let username = trimmed(username)
        return username.isEmpty ? trimmed(email) : username
    }

    /// The provider the address's domain belongs to, or `nil`.
    public var provider: ImapProvider? {
        ImapProviders.provider(forAddress: address)
    }

    /// The provider's one-sentence setup note for the password field;
    /// `nil` for an unlisted domain or a provider that needs nothing
    /// said.
    public var providerNote: String? { provider?.note }

    /// Tidy the field the user left: surrounding whitespace and
    /// line breaks go, and an address field asks its provider for the
    /// server settings the sheet may still fill in.
    public func commit(_ field: Field) {
        switch field {
        case .host:
            host = trimmed(host)
        case .username:
            username = trimmed(username)
            fillServerFields()
        case .password:
            password = cleanedPassword
        case .email:
            email = trimmed(email)
            fillServerFields()
        }
    }

    /// The fields the sheet shows a refusal next to; any other refusal
    /// shows above the buttons.
    public static let inlineFields: Set<String> = [
        "display_name", "host", "imap_port", "imap_security", "certificate",
        "username", "password", "identities",
    ]

    /// The message for `field` when the last submission named it.
    public func failure(for field: String) -> String? {
        guard case .invalidInput(let failed, let message) = failure, failed == field else {
            return nil
        }
        return Self.sentence(message)
    }

    /// The last failure no field shows, as a sentence: a server that
    /// did not answer, a store failure, or a field the sheet lacks.
    public var generalFailure: String? {
        guard let failure else { return nil }
        switch failure {
        case .invalidInput(let field, let message):
            return Self.inlineFields.contains(field) ? nil : Self.sentence(message)
        case .unavailable(let reason):
            return Self.sentence(reason)
        default:
            return failure.errorDescription ?? "The account couldn't be added."
        }
    }

    /// Add the account. A failure leaves the fields for correction; the
    /// same idempotency key is reused, so a lost answer replays.
    public func submit() async {
        guard canSubmit else { return }
        phase = .submitting
        failure = nil
        let name = trimmed(displayName)
        let request = ImapAccountRequest(
            displayName: name.isEmpty ? address : name,
            host: trimmed(host),
            username: login,
            password: Data(cleanedPassword.utf8),
            imapPort: port,
            imapSecurity: security,
            // IMAP accounts cannot yet send (spec/00), so the
            // address is recorded for display and never offered in From.
            identities: [
                BridgeIdentity(
                    email: address,
                    displayName: trimmed(senderName),
                    isDefault: true,
                    sendable: .unavailable
                )
            ]
        )
        do {
            let added = try await source.addImapAccount(
                idempotencyKey: idempotencyKey, request: request
            )
            password = ""
            phase = .added(accountId: added.accountId, needsAttention: added.needsAttention)
        } catch is CancellationError {
            phase = .editing
        } catch let error as CoreFailure {
            failure = error
            phase = .editing
        } catch {
            failure = .internalError(detail: error.localizedDescription)
            phase = .editing
        }
    }

    /// The core's lower-case refusal as a sentence for the sheet.
    nonisolated public static func sentence(_ message: String) -> String {
        guard let first = message.first else { return message }
        let capitalized = first.uppercased() + message.dropFirst()
        return capitalized.hasSuffix(".") ? capitalized : capitalized + "."
    }

    /// Fill in the server fields for the address's provider: the host
    /// while it is empty or still holds what the sheet wrote, the port
    /// and security while both still hold what the sheet wrote. An
    /// address without settings clears what the sheet filled in and
    /// restores the standard choice; a value the user typed stays.
    private func fillServerFields() {
        guard let settings = provider?.settings else {
            clearServerFields()
            return
        }
        let currentHost = trimmed(host)
        if currentHost.isEmpty || currentHost == sheetHost {
            host = settings.host
            sheetHost = settings.host
        }
        if security == sheetSecurity, port == sheetPort {
            security = settings.security
            port = settings.port
            sheetSecurity = settings.security
            sheetPort = settings.port
        }
    }

    /// Undo the server fields the sheet filled in for a previous
    /// address. A field holding something else is the user's.
    private func clearServerFields() {
        if !sheetHost.isEmpty, trimmed(host) == sheetHost {
            host = ""
            sheetHost = ""
        }
        if security == sheetSecurity, port == sheetPort {
            security = .tls
            port = ImapAccountSetupModel.tlsPort
            sheetSecurity = .tls
            sheetPort = ImapAccountSetupModel.tlsPort
        }
    }

    private var cleanedPassword: String {
        ImapProviders.cleanedPassword(password, for: provider)
    }

    private static func standardPort(_ security: EndpointSecurity) -> UInt16 {
        switch security {
        case .tls: tlsPort
        case .startTls: startTlsPort
        }
    }

    private func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
