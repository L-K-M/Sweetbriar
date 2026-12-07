// Generic IMAP account setup across the L1 boundary (plan M2.18;
// spec/07 `add_imap_account`, spec/10 "Generic IMAP"): the request the
// sheet builds, its mapping onto the generated record, and the one call
// the sheet makes. App code never imports `SweetbriarCore`.

import Foundation
import SweetbriarCore

/// `add_imap_account`'s parameters (spec/07). `password` is the IMAP
/// password as UTF-8 bytes; the core stores it in the Keychain and
/// never in the archive.
public struct ImapAccountRequest: Sendable, Equatable {
    public var displayName: String
    public var host: String
    public var username: String
    public var password: Data
    public var imapPort: UInt16
    public var imapSecurity: EndpointSecurity
    public var identities: [BridgeIdentity]

    public init(
        displayName: String, host: String, username: String, password: Data,
        imapPort: UInt16, imapSecurity: EndpointSecurity, identities: [BridgeIdentity]
    ) {
        self.displayName = displayName
        self.host = host
        self.username = username
        self.password = password
        self.imapPort = imapPort
        self.imapSecurity = imapSecurity
        self.identities = identities
    }
}

extension ImapAccountRequest: CustomStringConvertible, CustomDebugStringConvertible {
    /// Never the password (spec/10): logs and test failures print this.
    public var description: String {
        "ImapAccountRequest(\(displayName), \(host):\(imapPort) \(imapSecurity), \(username), "
            + "password: [redacted], identities: \(identities.count))"
    }

    public var debugDescription: String { description }
}

/// The setup call the IMAP account sheet needs (spec/07). `CoreBridge`
/// adopts it; tests substitute a fake. Adding is the connection test:
/// the core logs in and reads the mailboxes before it stores anything.
public protocol ImapAccountSetupSource: Sendable {
    func addImapAccount(idempotencyKey: String, request: ImapAccountRequest) async throws
        -> BridgeAccountAdded
}

extension ImapAccountRequest {
    /// Map onto the generated record field by field.
    var generated: SweetbriarCore.ImapAccountParams {
        SweetbriarCore.ImapAccountParams(
            displayName: displayName,
            host: host,
            username: username,
            password: password,
            imapPort: imapPort,
            imapSecurity: imapSecurity.generated,
            identities: identities.map { identity in
                SweetbriarCore.BridgeIdentity(
                    email: identity.email,
                    displayName: identity.displayName,
                    isDefault: identity.isDefault,
                    sendable: {
                        switch identity.sendable {
                        case .validated: .validated
                        case .provisional: .provisional
                        case .unavailable: .unavailable
                        }
                    }()
                )
            }
        )
    }
}
