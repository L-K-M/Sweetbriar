import SwiftUI
import SweetbriarBridge

/// Settings → Accounts (spec/08 "Settings"; spec/07 "Account
/// management"): one row per stored account with its name, state and
/// server commands, plus the notification previews toggle (spec/10).
struct AccountsSettingsView: View {
    enum Action {
        case inspect
        case mutate
    }

    let model: AccountsSettingsModel
    let diagnostics: DiagnosticsModel
    let editor: ArchiveWriteTasks
    let editorRevision: UInt64
    /// The accounts' colors for each row's chip; nil keeps them neutral.
    var appearance: AppearanceModel?
    let onSignInAgain: @MainActor (Account) -> Void
    /// File → Add Proton Account… and Add IMAP Account…, offered here
    /// too: Settings → Accounts is where people look for them.
    var onAddProtonAccount: @MainActor () -> Void = {}
    var onAddImapAccount: @MainActor () -> Void = {}
    var onAddGraphAccount: @MainActor () -> Void = {}
    /// File → Import Accounts…, offered here too: account settings can
    /// come from a backup instead of being typed.
    var onImportAccounts: @MainActor () -> Void = {}
    /// Reads the list again when an account is added on the main window.
    var refresh: AccountsRefresh?
    /// Read-only archives still expose account diagnostics and status.
    var canWrite = true

    @State private var renaming: [String: String] = [:]
    @State private var disconnectCandidate: Account?
    @State private var confirmDisconnect = false
    @State private var showDiagnostics = false
    @State private var admissionError: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Accounts").font(.title2.bold())
                if let loadError = model.loadError {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(loadError).foregroundStyle(.red)
                            .accessibilityIdentifier("accountLoadError")
                        Button("Retry") { Task { await model.load() } }
                            .disabled(model.isLoading)
                            .accessibilityIdentifier("accountLoadRetry")
                    }
                }
                if model.isLoading && model.accounts.isEmpty {
                    ProgressView("Loading accounts…")
                } else if model.accounts.isEmpty && model.loadError == nil {
                    Text("No accounts available.").foregroundStyle(.secondary)
                } else {
                    ForEach(model.accounts, id: \.accountId) { account in
                        accountRow(account)
                            .disabled(!Self.allows(.mutate, canWrite: canWrite))
                    }
                }
                Menu("Add Account") {
                    // File's commands, so they keep their identifiers
                    // (spec/08 "Menus and commands").
                    Button("Proton Account…") { onAddProtonAccount() }
                        .accessibilityIdentifier(MainMenuBuilder.ItemID.addProtonAccount.rawValue)
                    Button("Microsoft 365 Account…") { onAddGraphAccount() }
                        .accessibilityIdentifier(MainMenuBuilder.ItemID.addGraphAccount.rawValue)
                    Button("IMAP Account…") { onAddImapAccount() }
                        .accessibilityIdentifier(MainMenuBuilder.ItemID.addImapAccount.rawValue)
                    Button("Import Accounts…") { onImportAccounts() }
                        .accessibilityIdentifier(MainMenuBuilder.ItemID.importAccounts.rawValue)
                }
                .fixedSize()
                .disabled(!Self.allows(.mutate, canWrite: canWrite))
                .accessibilityIdentifier("accounts-add")
                if let commandError = model.commandError {
                    Text(commandError).foregroundStyle(.red)
                        .accessibilityIdentifier("accountCommandError")
                }
                if let commandStatus = model.commandStatus {
                    Text(commandStatus).foregroundStyle(.secondary)
                        .accessibilityIdentifier("accountCommandStatus")
                }
                if let admissionError {
                    Text(admissionError).foregroundStyle(.red)
                        .accessibilityIdentifier("accountAdmissionError")
                }
                Divider()
                previewsSection
                    .disabled(!Self.allows(.mutate, canWrite: canWrite))
                Divider()
                Button("Diagnostics…") { showDiagnostics = true }
                    .disabled(!Self.allows(.inspect, canWrite: canWrite))
                    .accessibilityIdentifier("accounts-diagnostics")
                Spacer(minLength: 0)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .task(id: refresh?.revision ?? 0) { await model.load() }
        .sheet(isPresented: $showDiagnostics) {
            DiagnosticsSheet(model: diagnostics)
        }
        .confirmationDialog(
            "Disconnect \(disconnectCandidate?.displayName ?? "this account")?",
            isPresented: $confirmDisconnect,
            presenting: disconnectCandidate
        ) { account in
            Button("Disconnect", role: .destructive) {
                run { await model.disconnect(accountId: account.accountId) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { account in
            Text(
                "Sweetbriar stops syncing \(account.displayName). "
                    + "Mail already on this device stays."
            )
        }
    }

    private func accountRow(_ account: Account) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            AccountChip(
                label: account.displayName, accountId: account.accountId,
                appearance: appearance?.appearance, identifier: "account-chip-\(account.accountId)"
            )
            .font(.headline)
            if account.kind == .graph {
                Text(account.graphCanFile
                     ? "Microsoft 365 · Login keychain"
                     : "Microsoft 365 · Read-only · Login keychain. Sign in again to enable filing and sending.")
                    .foregroundStyle(.secondary)
            }
            Text(stateText(account))
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("account-state-\(account.accountId)")
            if let reason = account.stateReason, !reason.isEmpty {
                Text(reason).font(.footnote).foregroundStyle(.secondary)
            }
            if let username = account.username, !username.isEmpty {
                Text(username).font(.footnote).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                TextField(
                    "Display name",
                    text: Binding(
                        get: { renaming[account.accountId] ?? account.displayName },
                        set: { renaming[account.accountId] = $0 }
                    )
                )
                .accessibilityIdentifier("account-name-\(account.accountId)")
                .onSubmit { rename(account) }
                Button("Rename") { rename(account) }
                .disabled(model.busyAccountId != nil)
                .accessibilityIdentifier("account-rename-\(account.accountId)")
            }
            if model.offersFolders(account), let mailboxes = model.mailboxes[account.accountId] {
                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                    folderRow("Archive folder", .archive, of: account, in: mailboxes)
                    folderRow("Trash folder", .trash, of: account, in: mailboxes)
                }
            }
            if let mailboxError = model.mailboxErrors[account.accountId] {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Folder list: \(mailboxError)")
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("accountMailboxError-\(account.accountId)")
                    Button("Retry") { Task { await model.load() } }
                        .disabled(model.isLoading)
                        .accessibilityIdentifier("accountMailboxRetry-\(account.accountId)")
                }
            }
            HStack(spacing: 8) {
                if AccountsSettingsModel.offersPause(account) {
                    Button(AccountsSettingsModel.pauseTitle(for: account)) {
                        run { await model.togglePause(accountId: account.accountId) }
                    }
                    .disabled(
                        !AccountsSettingsModel.canTogglePause(account)
                            || model.busyAccountId != nil
                    )
                    .accessibilityIdentifier("account-pause-\(account.accountId)")
                }
                if AccountsSettingsModel.offersDisconnect(account) {
                    Button("Disconnect") {
                        disconnectCandidate = account
                        confirmDisconnect = true
                    }
                    .disabled(model.busyAccountId != nil)
                    .accessibilityIdentifier("account-disconnect-\(account.accountId)")
                }
                if AccountsSettingsModel.offersSignInAgain(account) {
                    Button(account.signInTitle) { onSignInAgain(account) }
                        .accessibilityIdentifier("account-signin-\(account.accountId)")
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 6).stroke(.secondary))
    }

    private func rename(_ account: Account) {
        guard model.busyAccountId == nil else { return }
        run {
            await model.rename(
                accountId: account.accountId,
                displayName: renaming[account.accountId] ?? account.displayName
            )
        }
    }

    /// Where Archive or Move to Trash files this account's messages
    /// (spec/08 "Settings").
    private func folderRow(
        _ title: String, _ role: FolderRole, of account: Account, in mailboxes: [Mailbox]
    ) -> some View {
        GridRow {
            Text(title)
            Picker(
                title,
                selection: Binding(
                    get: { AccountsSettingsModel.chosenFolder(for: role, in: mailboxes)?.mailboxId },
                    set: { mailboxId in
                        run {
                            await model.chooseFolder(
                                accountId: account.accountId, role: role, mailboxId: mailboxId)
                        }
                    }
                )
            ) {
                Text(AccountsSettingsModel.automaticTitle(for: role, in: mailboxes))
                    .tag(Int64?.none)
                Divider()
                ForEach(
                    AccountsSettingsModel.folderChoices(for: role, in: mailboxes), id: \.mailboxId
                ) { mailbox in
                    Text(mailbox.name).tag(Int64?.some(mailbox.mailboxId))
                }
            }
            .labelsHidden()
            .fixedSize()
            .disabled(model.busyAccountId != nil)
            .accessibilityIdentifier(
                "account-\(role == .archive ? "archive" : "trash")-folder-\(account.accountId)")
        }
    }

    private var previewsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Notifications").font(.headline)
            Toggle(
                "Show sender and subject in notifications",
                isOn: Binding(
                    get: { model.previewsEnabled },
                    set: { value in run { await model.setPreviews(value) } }
                )
            )
            .accessibilityIdentifier("notifications-previews")
            Text("Off names only the account.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if let error = model.previewsError {
                Text(error).foregroundStyle(.red)
                    .accessibilityIdentifier("accountPreviewsError")
            }
        }
    }

    private func stateText(_ account: Account) -> String {
        switch account.state {
        case .active: return "Active"
        case .paused: return "Paused"
        case .needsAttention: return "Needs attention"
        case .disconnected: return "Disconnected"
        }
    }

    /// Admit a write through the window's editor, so a restore or a
    /// closed archive cannot be written against.
    private func run(_ work: @escaping @MainActor () async -> Void) {
        guard editor.run(revision: editorRevision, work) else {
            admissionError = "The archive changed. Reopen Settings before making changes."
            return
        }
        admissionError = nil
    }

    /// Diagnostics only reads the archive and may save a separate file,
    /// so a read-only archive keeps it available while mutations stop.
    static func allows(_ action: Action, canWrite: Bool) -> Bool {
        switch action {
        case .inspect: true
        case .mutate: canWrite
        }
    }
}

/// Asks an open Settings → Accounts to read the account list again.
/// Both Add Account sheets run on the main window, so an account they
/// add would otherwise appear here only once the tab is shown anew.
@MainActor
@Observable
final class AccountsRefresh {
    private(set) var revision: UInt64 = 0

    func request() { revision &+= 1 }
}
