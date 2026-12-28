// `ImapPasswordModel`: the "Change Password…" sheet's state (spec/08
// "Changing the password"; spec/07 `update_imap_password`), free of
// AppKit so the bridge tests exercise it.

import Foundation
import Observation

/// The one call the sheet makes. `CoreBridge` adopts it; tests
/// substitute a fake.
public protocol ImapPasswordSource: Sendable {
    func updateImapPassword(idempotencyKey: String, accountId: String, password: Data) async throws
}

@MainActor
@Observable
public final class ImapPasswordModel {
    public enum Phase: Sendable, Equatable {
        case editing
        case submitting
        case changed
    }

    /// Cleared once the server accepted it.
    public var password = ""
    public private(set) var phase: Phase = .editing
    /// Why the last attempt failed, as a sentence.
    public private(set) var failure: String?

    public let account: Account
    /// The sheet's one idempotency key (spec/07): a resubmit after a
    /// lost answer replays the change.
    public let idempotencyKey: String

    private let source: any ImapPasswordSource
    /// The provider the account's primary address names, or its
    /// username's domain when no identity address is known.
    private let provider: ImapProvider?

    public init(
        source: any ImapPasswordSource, account: Account,
        address: String? = nil, idempotencyKey: String = UUID().uuidString
    ) {
        self.source = source
        self.account = account
        let primary = address?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let username = account.username?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        provider = ImapProviders.provider(forAddress: primary.isEmpty ? username : primary)
        self.idempotencyKey = idempotencyKey
    }

    /// The provider's one-sentence setup note, or `nil` when none is
    /// needed.
    public var providerNote: String? { provider?.note }

    /// A pasted password carries no line break or outer space; a
    /// provider's grouped app password also loses its inner spaces.
    private var cleaned: String { ImapProviders.cleanedPassword(password, for: provider) }

    public var canSubmit: Bool { phase == .editing && !cleaned.isEmpty }

    /// Log in with the new password and store it. A failure keeps the
    /// field and the old password.
    public func submit() async {
        guard canSubmit else { return }
        phase = .submitting
        failure = nil
        do {
            try await source.updateImapPassword(
                idempotencyKey: idempotencyKey, accountId: account.accountId,
                password: Data(cleaned.utf8)
            )
            password = ""
            phase = .changed
        } catch is CancellationError {
            phase = .editing
        } catch {
            failure = Self.explain(error)
            phase = .editing
        }
    }

    private static func explain(_ error: any Error) -> String {
        switch error as? CoreFailure {
        case .invalidInput(_, let message):
            ImapAccountSetupModel.sentence(message)
        case .unavailable(let reason):
            ImapAccountSetupModel.sentence(reason)
        default:
            error.localizedDescription
        }
    }
}
