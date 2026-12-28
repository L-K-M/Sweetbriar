import Foundation
import Observation
import SweetbriarBridge

/// The Settings → Accounts tab's logic (spec/08 "Settings"; spec/07
/// "Account management"; spec/10 "Notifications"): the stored account
/// list, the rename, pause/resume and disconnect commands, and the
/// notification previews setting. It talks to the core through
/// `AccountSettingsSource`, so tests substitute a fake.
@MainActor
@Observable
final class AccountsSettingsModel {
    /// The stored accounts, by sort order then id.
    private(set) var accounts: [Account] = []
    /// The mailboxes of each account whose Archive and Trash folders the
    /// user can choose, by account id.
    private(set) var mailboxes: [String: [Mailbox]] = [:]
    /// Why an account's folder list could not be read, by account id.
    /// The account's last good list stays in `mailboxes`.
    private(set) var mailboxErrors: [String: String] = [:]
    /// True while a list read runs; the view shows a spinner only
    /// until the first list lands.
    private(set) var isLoading = false
    /// Why the list read failed; the last good list stays shown.
    private(set) var loadError: String?
    /// The last command's failure, shown until the next command.
    private(set) var commandError: String?
    /// The last command's short success text, shown until the next.
    private(set) var commandStatus: String?
    /// The account a command is running for; its buttons disable.
    private(set) var busyAccountId: String?
    /// `notifications.previews` (spec/10): off unless the user turns it
    /// on; the read setting confirms it.
    private(set) var previewsEnabled = false
    private(set) var previewsError: String?
    /// The latest `load`. Settings starts another when an account is
    /// added, and a replaced load's late list, error or end must not land
    /// over the newer one's.
    private var loadGeneration: UInt64 = 0
    /// A previews write invalidates reads already under way, while a
    /// newer write supersedes an older one's answer.
    private var previewsReadGeneration: UInt64 = 0
    private var previewsWriteGeneration: UInt64 = 0

    /// Called after a command lands, so the main window re-reads what
    /// names and shows the accounts (the sidebar, the window subtitle
    /// and the rows' account chips). A rename only moves the account's
    /// revision, not the list generation the sidebar watches, so
    /// nothing else would tell it.
    var onAccountsChanged: @MainActor () -> Void = {}

    private let source: any AccountSettingsSource

    init(source: any AccountSettingsSource) {
        self.source = source
    }

    /// spec/10's previews setting key and its two values.
    static let previewsSettingKey = "notifications.previews"
    private static let previewsOn = "on"
    private static let previewsOff = "off"

    /// spec/07's display-name bound, in UTF-8 bytes once trimmed.
    static let maxDisplayNameBytes = 128

    /// The stored form of a display name (spec/07): trimmed, 1–128
    /// UTF-8 bytes, no control characters; nil refuses the name
    /// without a call. "Control" is the core's `char::is_control`,
    /// general category Cc only: `CharacterSet.controlCharacters` also
    /// holds the Cf format characters, so it would refuse a name the
    /// core stores, such as an emoji joined by U+200D.
    static func validDisplayName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxDisplayNameBytes else { return nil }
        guard !trimmed.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { return nil }
        return trimmed
    }

    /// The local archive has no server, so the UI offers it no
    /// pause/resume (spec/07).
    static func offersPause(_ account: Account) -> Bool { account.kind != .local }

    /// One button's title follows the state: an active account pauses,
    /// a paused one resumes. A `needs_attention` or `disconnected`
    /// account is not paused, so it shows "Pause" disabled.
    static func pauseTitle(for account: Account) -> String {
        account.state == .paused ? "Resume" : "Pause"
    }

    /// Only an active or paused server account can toggle (spec/07):
    /// `needs_attention` and `disconnected` need "Sign in again".
    static func canTogglePause(_ account: Account) -> Bool {
        account.kind != .local && (account.state == .active || account.state == .paused)
    }

    /// Only a Proton account that is not already disconnected
    /// (spec/07); the local archive and IMAP accounts are refused.
    static func offersDisconnect(_ account: Account) -> Bool {
        account.kind == .proton && account.state != .disconnected
    }

    /// Proton and Microsoft 365 accounts offer "Sign in again". It is
    /// essential once the account needs attention or is disconnected. A
    /// generic IMAP account changes its password instead.
    static func offersSignInAgain(_ account: Account) -> Bool {
        account.kind == .proton || account.kind == .graph || account.changesPassword
    }

    /// Only a generic IMAP account's folders can be chosen (spec/07
    /// `choose_folder`), once a sync has listed them.
    func offersFolders(_ account: Account) -> Bool {
        account.changesPassword && mailboxes[account.accountId]?.isEmpty == false
    }

    /// The folders that can play `role`: the ones that play no other.
    static func folderChoices(for role: FolderRole, in mailboxes: [Mailbox]) -> [Mailbox] {
        mailboxes.filter {
            $0.kind == .folder && $0.selectable && !$0.gone
                && ($0.role == nil || $0.role == role.mailboxRole)
        }
    }

    /// The folder the user chose for `role`, or nil for the automatic one.
    static func chosenFolder(for role: FolderRole, in mailboxes: [Mailbox]) -> Mailbox? {
        mailboxes.first { $0.role == role.mailboxRole && $0.roleChosen && !$0.gone }
    }

    /// The choice that follows the server, naming the folder it means.
    /// While another is chosen, that folder isn't known.
    static func automaticTitle(for role: FolderRole, in mailboxes: [Mailbox]) -> String {
        if chosenFolder(for: role, in: mailboxes) != nil { return "Automatic" }
        let found =
            switch role {
            case .archive: FilingDestinations.archive(in: mailboxes)
            case .trash: mailboxes.first { $0.kind == .folder && $0.role == .trash }
            }
        return "Automatic (\(found?.name ?? "none found"))"
    }

    /// Read the account list and the previews setting.
    func load() async {
        loadGeneration &+= 1
        let generation = loadGeneration
        isLoading = true
        loadError = nil
        mailboxErrors = [:]
        defer { if generation == loadGeneration { isLoading = false } }
        do {
            let listed = try await source.accounts()
            guard generation == loadGeneration else { return }
            accounts = listed
            await readMailboxes(of: listed, generation: generation)
        } catch {
            guard generation == loadGeneration else { return }
            // A cancelled read (the tab went away) is no failure to show.
            if !(error is CancellationError) { loadError = error.localizedDescription }
        }
        // The previews toggle reads its own setting, so a failed list
        // read doesn't leave it showing a default.
        await loadPreviews()
    }

    /// Read each account's folders independently. A failed account keeps
    /// its last good list and records its own error; the others still land.
    private func readMailboxes(of accounts: [Account], generation: UInt64) async {
        var read: [String: [Mailbox]] = [:]
        var errors: [String: String] = [:]
        for account in accounts where account.changesPassword {
            do {
                let listed = try await source.mailboxes(accountId: account.accountId).mailboxes
                guard generation == loadGeneration else { return }
                read[account.accountId] = listed
            } catch {
                guard generation == loadGeneration else { return }
                if error is CancellationError { return }
                errors[account.accountId] = error.localizedDescription
                if let previous = mailboxes[account.accountId] {
                    read[account.accountId] = previous
                }
            }
        }
        guard generation == loadGeneration else { return }
        mailboxes = read
        mailboxErrors = errors
    }

    /// Re-read the previews setting; a failure keeps the last value.
    func loadPreviews() async {
        previewsReadGeneration &+= 1
        let readGeneration = previewsReadGeneration
        let current = { readGeneration == self.previewsReadGeneration }
        previewsError = nil
        do {
            let settings = try await source.settings()
            guard current() else { return }
            guard let setting = settings.first(where: { $0.key == Self.previewsSettingKey }) else {
                throw CoreFailure.internalError(
                    detail: "The \(Self.previewsSettingKey) setting is missing.")
            }
            switch setting.value {
            case Self.previewsOn: previewsEnabled = true
            case Self.previewsOff: previewsEnabled = false
            default:
                throw CoreFailure.internalError(
                    detail: "The \(Self.previewsSettingKey) setting is neither on nor off.")
            }
        } catch {
            guard current(), !(error is CancellationError) else { return }
            previewsError = error.localizedDescription
        }
    }

    /// Write the previews setting. The toggle snaps back on failure.
    func setPreviews(_ enabled: Bool) async {
        // A read that began before this write must not put the old
        // value back after the write lands.
        previewsReadGeneration &+= 1
        previewsWriteGeneration &+= 1
        let writeGeneration = previewsWriteGeneration
        previewsError = nil
        let value = enabled ? Self.previewsOn : Self.previewsOff
        do {
            _ = try await source.setSetting(key: Self.previewsSettingKey, value: value)
            guard writeGeneration == previewsWriteGeneration else { return }
            previewsEnabled = enabled
        } catch {
            guard writeGeneration == previewsWriteGeneration else { return }
            previewsError = error.localizedDescription
        }
    }

    /// Rename an account. An invalid name is refused here, before a
    /// call; the core's `InvalidInput` still surfaces if it refuses.
    func rename(accountId: String, displayName raw: String) async {
        guard let name = Self.validDisplayName(raw) else {
            commandError = "Enter a name of 1 to 128 bytes with no control characters."
            commandStatus = nil
            return
        }
        await run(accountId: accountId, status: "Renamed") {
            _ = try await self.source.updateAccount(accountId: accountId, displayName: name)
        }
    }

    /// File `role`'s messages into the folder `mailboxId` names, or into
    /// the one the server or its name suggests.
    func chooseFolder(accountId: String, role: FolderRole, mailboxId: Int64?) async {
        let status = role == .archive ? "Archive folder changed" : "Trash folder changed"
        await run(accountId: accountId, status: status) {
            _ = try await self.source.chooseFolder(
                accountId: accountId, role: role, mailboxId: mailboxId)
        }
    }

    /// Pause an active account, resume a paused one.
    func togglePause(accountId: String) async {
        guard let account = accounts.first(where: { sameStoredID($0.accountId, accountId) }) else {
            commandError = "That account is no longer listed."
            commandStatus = nil
            return
        }
        guard Self.canTogglePause(account) else {
            commandError = "Only an active or paused account can be paused or resumed."
            commandStatus = nil
            return
        }
        let pausing = account.state != .paused
        await run(accountId: accountId, status: pausing ? "Paused" : "Resumed") {
            if pausing {
                _ = try await self.source.pauseAccount(accountId: accountId)
            } else {
                _ = try await self.source.resumeAccount(accountId: accountId)
            }
        }
    }

    /// Disconnect a Proton account, keeping its rows and local mail.
    func disconnect(accountId: String) async {
        await run(accountId: accountId, status: "Disconnected") {
            try await self.source.disconnectAccount(accountId: accountId)
        }
    }

    /// Run one command under the busy flag, then re-read the list so it
    /// shows the stored state. A failure keeps the last good list and
    /// shows the error.
    private func run(
        accountId: String, status: String, _ work: @escaping @MainActor () async throws -> Void
    ) async {
        guard busyAccountId == nil else {
            commandError = "Wait for the current change to finish."
            commandStatus = nil
            return
        }
        // An older list load must not land an Active snapshot after this
        // command has changed the account.
        loadGeneration &+= 1
        isLoading = false
        busyAccountId = accountId
        commandError = nil
        commandStatus = nil
        defer { busyAccountId = nil }
        do {
            try await work()
        } catch is CancellationError {
            commandError = "The command was interrupted. Check the account's state."
            return
        } catch {
            commandError = error.localizedDescription
            return
        }
        // The command landed: the main window follows even when this
        // list's re-read below fails.
        // A read started during the command may still see the old state.
        loadGeneration &+= 1
        let generation = loadGeneration
        isLoading = false
        onAccountsChanged()
        do {
            let listed = try await source.accounts()
            guard generation == loadGeneration else { return }
            accounts = listed
            loadError = nil
            await readMailboxes(of: listed, generation: generation)
            guard generation == loadGeneration else { return }
        } catch {
            guard generation == loadGeneration else { return }
            // The command landed; only the list is stale.
            commandError = "\(status), but the account list didn't refresh: "
                + error.localizedDescription
            return
        }
        // The status lands only once the stored list has replaced the
        // old one, so a control re-enabled by it is safe to use.
        commandStatus = status
    }
}
