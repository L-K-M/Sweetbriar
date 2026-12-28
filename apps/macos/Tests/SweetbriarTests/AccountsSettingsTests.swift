import AppKit
import SwiftUI
import SweetbriarBridge
import Testing
@testable import Sweetbriar

/// The Settings → Accounts model (spec/08 "Settings"; spec/07
/// "Account management"; spec/10 "Notifications"): display-name
/// validation, the pause/resume button's title and enablement, the
/// re-read after a command, and a failure that keeps the last list.
@MainActor
@Suite("Accounts settings")
struct AccountsSettingsTests {
    @Test func readOnlyKeepsDiagnosticsAvailable() {
        #expect(AccountsSettingsView.allows(.inspect, canWrite: false))
        #expect(AccountsSettingsView.allows(.inspect, canWrite: true))
        #expect(!AccountsSettingsView.allows(.mutate, canWrite: false))
        #expect(AccountsSettingsView.allows(.mutate, canWrite: true))
    }

    @Test func renameValidationRefusesWithoutACall() async {
        let account = Self.account(state: .active)
        let source = FakeAccountSettingsSource(accounts: [account])
        let model = AccountsSettingsModel(source: source)
        await model.load()

        for bad in ["", "   ", String(repeating: "x", count: 129), "a\nb", "a\u{0}b"] {
            await model.rename(accountId: account.accountId, displayName: bad)
            #expect(model.commandError != nil)
            #expect(model.commandStatus == nil)
        }
        #expect(await source.calls.isEmpty, "an invalid name makes no call")

        // The bound is UTF-8 bytes, and only Cc characters are controls,
        // as in the core: a U+200D-joined emoji is a valid name.
        #expect(AccountsSettingsModel.validDisplayName(String(repeating: "é", count: 64)) != nil)
        #expect(AccountsSettingsModel.validDisplayName(String(repeating: "é", count: 65)) == nil)
        let family = "Family \u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"
        #expect(AccountsSettingsModel.validDisplayName(family) == family)

        await model.rename(accountId: account.accountId, displayName: "  Owner  ")
        #expect(
            await source.calls == [.update(accountId: account.accountId, displayName: "Owner")])
        #expect(model.commandError == nil)
        #expect(model.commandStatus == "Renamed")
        #expect(model.accounts.first?.displayName == "Owner")
    }

    @Test func pauseAndResumeTitlesAndEnablementFollowStateAndKind() {
        let cases: [Account] = [
            Self.account(id: "local", kind: .local, state: .active),
            Self.account(id: "proton-active", state: .active),
            Self.account(id: "proton-paused", state: .paused),
            Self.account(id: "proton-attention", state: .needsAttention),
            Self.account(id: "proton-disconnected", state: .disconnected),
            Self.account(id: "bridge", kind: .imap, state: .active),
            Self.account(id: "imap", kind: .imap, state: .active, username: "owner@example.org"),
        ]
        var found: [String: Account] = [:]
        for account in cases { found[account.accountId] = account }

        func check(
            _ id: String, offersPause: Bool, title: String, canToggle: Bool,
            disconnect: Bool, signIn: Bool
        ) {
            guard let account = found[id] else {
                Issue.record("missing \(id)")
                return
            }
            #expect(AccountsSettingsModel.offersPause(account) == offersPause)
            #expect(AccountsSettingsModel.pauseTitle(for: account) == title)
            #expect(AccountsSettingsModel.canTogglePause(account) == canToggle)
            #expect(AccountsSettingsModel.offersDisconnect(account) == disconnect)
            #expect(AccountsSettingsModel.offersSignInAgain(account) == signIn)
        }

        // The local archive has no server: no pause, no disconnect, no sign-in.
        check("local", offersPause: false, title: "Pause", canToggle: false,
              disconnect: false, signIn: false)
        check("proton-active", offersPause: true, title: "Pause", canToggle: true,
              disconnect: true, signIn: true)
        check("proton-paused", offersPause: true, title: "Resume", canToggle: true,
              disconnect: true, signIn: true)
        // These need "Sign in again"; the button shows but stays disabled.
        check("proton-attention", offersPause: true, title: "Pause", canToggle: false,
              disconnect: true, signIn: true)
        check("proton-disconnected", offersPause: true, title: "Pause", canToggle: false,
              disconnect: false, signIn: true)
        check("bridge", offersPause: true, title: "Pause", canToggle: true,
              disconnect: false, signIn: false)
        // Its password can be changed here; Bridge's comes from Bridge.
        check("imap", offersPause: true, title: "Pause", canToggle: true,
              disconnect: false, signIn: true)
    }

    @Test func aGenericAccountsArchiveAndTrashFoldersCanBeChosen() async throws {
        let account = Self.account(id: "imap", kind: .imap, state: .active, username: "owner")
        let bridge = Self.account(id: "bridge", kind: .imap, state: .active)
        let source = FakeAccountSettingsSource(accounts: [account, bridge])
        let model = AccountsSettingsModel(source: source)
        #expect(!model.offersFolders(account), "nothing is known before the first read")
        await source.list([
            Self.folder(1, "INBOX", .inbox), Self.folder(2, "Archive", .archive),
            Self.folder(3, "Old mail"), Self.folder(4, "Trash", .trash),
            Self.folder(5, "Projects", selectable: false),
        ])
        await model.load()
        #expect(model.offersFolders(account) && !model.offersFolders(bridge))

        var listed = try #require(model.mailboxes["imap"])
        #expect(
            AccountsSettingsModel.folderChoices(for: .archive, in: listed).map(\.name)
                == ["Archive", "Old mail"])
        #expect(AccountsSettingsModel.automaticTitle(for: .archive, in: listed) == "Automatic (Archive)")
        #expect(AccountsSettingsModel.chosenFolder(for: .archive, in: listed) == nil)

        await model.chooseFolder(accountId: "imap", role: .archive, mailboxId: 3)
        #expect(
            await source.calls == [.chooseFolder(accountId: "imap", role: .archive, mailboxId: 3)])
        #expect(model.commandStatus == "Archive folder changed")
        listed = try #require(model.mailboxes["imap"])
        #expect(AccountsSettingsModel.chosenFolder(for: .archive, in: listed)?.name == "Old mail")
        #expect(AccountsSettingsModel.automaticTitle(for: .archive, in: listed) == "Automatic")

        var gone = Self.folder(9, "Gone")
        gone.gone = true
        #expect(AccountsSettingsModel.folderChoices(for: .archive, in: [gone]).isEmpty)

        var goneChosen = Self.folder(8, "Old mail", .archive)
        goneChosen.roleChosen = true
        goneChosen.gone = true
        #expect(AccountsSettingsModel.chosenFolder(for: .archive, in: [goneChosen]) == nil)
        #expect(
            AccountsSettingsModel.automaticTitle(for: .archive, in: [goneChosen])
                == "Automatic (none found)")

        let bare = [Self.folder(1, "INBOX", .inbox), Self.folder(3, "Old mail")]
        #expect(AccountsSettingsModel.automaticTitle(for: .trash, in: bare) == "Automatic (none found)")
        var allMail = Self.folder(4, "All Mail", .all)
        allMail.kind = .virtual
        allMail.takesArchived = true
        #expect(
            AccountsSettingsModel.automaticTitle(for: .archive, in: bare + [allMail])
                == "Automatic (All Mail)")
    }

    @Test func aCommandReReadsAccounts() async {
        let account = Self.account(state: .active)
        let source = FakeAccountSettingsSource(accounts: [account])
        let model = AccountsSettingsModel(source: source)
        await model.load()
        #expect(await source.reads == 1)

        await model.togglePause(accountId: account.accountId)
        #expect(await source.reads == 2, "a command re-reads the stored list")
        #expect(model.accounts.first?.state == .paused)
        #expect(model.commandStatus == "Paused")

        await model.togglePause(accountId: account.accountId)
        #expect(await source.reads == 3)
        #expect(model.accounts.first?.state == .active)
        #expect(model.commandStatus == "Resumed")
    }

    @Test func aFailedCommandShowsItsErrorAndKeepsTheList() async {
        let account = Self.account(state: .active)
        let source = FakeAccountSettingsSource(accounts: [account])
        let model = AccountsSettingsModel(source: source)
        await model.load()
        await source.setFailure(CoreFailure.conflict(detail: "the account needs sign in again"))

        await model.togglePause(accountId: account.accountId)
        #expect(model.commandError?.contains("needs sign in again") == true)
        #expect(model.commandStatus == nil)
        #expect(model.accounts == [account])
        #expect(await source.reads == 1, "a failed command keeps the last good list")
    }

    @Test func aLandedCommandTellsTheMainWindowAndAFailedOneDoesNot() async {
        let account = Self.account(state: .active)
        let source = FakeAccountSettingsSource(accounts: [account])
        let model = AccountsSettingsModel(source: source)
        let calls = CallCount()
        model.onAccountsChanged = { calls.value += 1 }
        await model.load()
        #expect(calls.value == 0, "reading the list changes nothing")

        await model.rename(accountId: account.accountId, displayName: "Renamed")
        #expect(calls.value == 1, "a rename")
        await model.togglePause(accountId: account.accountId)
        #expect(calls.value == 2, "a pause")
        await model.togglePause(accountId: account.accountId)
        #expect(calls.value == 3, "a resume")
        await model.disconnect(accountId: account.accountId)
        #expect(calls.value == 4, "a disconnect")

        await model.rename(accountId: account.accountId, displayName: "   ")
        #expect(calls.value == 4, "a name refused before any call")
        await source.setFailure(CoreFailure.conflict(detail: "refused"))
        await model.rename(accountId: account.accountId, displayName: "Again")
        #expect(calls.value == 4, "a refused command")

        await source.setFailure(nil)
        await source.setListFailure(CoreFailure.internalError(detail: "the list is unreadable"))
        await model.rename(accountId: account.accountId, displayName: "Landed")
        #expect(calls.value == 5, "a landed command whose list re-read failed")
    }

    @Test func aFailedListReadStillLoadsThePreviewsSetting() async {
        let source = FakeAccountSettingsSource(accounts: [])
        await source.storePreviews("on")
        await source.setListFailure(CoreFailure.internalError(detail: "the list is unreadable"))
        let model = AccountsSettingsModel(source: source)
        await model.load()
        #expect(model.loadError != nil)
        #expect(model.previewsEnabled == true, "the toggle shows the stored value")
        #expect(model.previewsError == nil)
    }

    /// A load a newer one replaced leaves no error behind: Settings
    /// restarts its load when an account is added, and the core answers
    /// the replaced one `CancellationError`.
    @Test func aCancelledListReadShowsNoError() async {
        let source = FakeAccountSettingsSource(accounts: [])
        await source.setListFailure(CancellationError())
        let model = AccountsSettingsModel(source: source)
        await model.load()
        #expect(model.loadError == nil)
    }

    /// Settings starts a new load when an account is added. A replaced
    /// load that answers after the newer one, with the list from before
    /// the addition, lands nothing.
    @Test func aReplacedLoadsLateListDoesNotLand() async throws {
        let source = FakeAccountSettingsSource(accounts: [Self.account(state: .active)])
        let model = AccountsSettingsModel(source: source)
        await source.holdLists(2)
        let replaced = Task { await model.load() }
        try #require(await heldLists(1, in: source))
        await source.add(Self.account(id: "imap-2", kind: .imap, state: .active, name: "Work"))
        let newer = Task { await model.load() }
        try #require(await heldLists(2, in: source))

        await source.releaseLastList()
        await newer.value
        #expect(model.accounts.map(\.accountId) == ["proton-1", "imap-2"])
        await source.releaseFirstList()
        await replaced.value
        #expect(model.accounts.map(\.accountId) == ["proton-1", "imap-2"], "the older list landed")
        #expect(!model.isLoading)
    }

    /// A replaced load that ends while the newer one still reads leaves
    /// the tab loading, rather than showing "No accounts available."
    @Test func aReplacedLoadLeavesTheNewerOneLoading() async throws {
        let source = FakeAccountSettingsSource(accounts: [])
        let model = AccountsSettingsModel(source: source)
        await source.holdLists(2)
        let replaced = Task { await model.load() }
        try #require(await heldLists(1, in: source))
        let newer = Task { await model.load() }
        try #require(await heldLists(2, in: source))

        await source.releaseFirstList()
        await replaced.value
        #expect(model.isLoading, "the replaced load ended the newer one's loading state")
        await source.releaseLastList()
        await newer.value
        #expect(!model.isLoading)
    }

    @Test func aCommandInvalidatesAnOlderListLoad() async throws {
        let account = Self.account(state: .active)
        let source = FakeAccountSettingsSource(accounts: [account])
        let model = AccountsSettingsModel(source: source)
        await model.load()

        await source.holdLists(1)
        let stale = Task { await model.load() }
        try #require(await heldLists(1, in: source))
        await model.togglePause(accountId: account.accountId)
        #expect(model.accounts.first?.state == .paused)

        await source.releaseFirstList()
        await stale.value
        #expect(model.accounts.first?.state == .paused, "the older Active snapshot landed")
        #expect(!model.isLoading)
        #expect(model.commandStatus == "Paused")
    }

    @Test func aPreviewsWriteInvalidatesAnOlderRead() async throws {
        let source = FakeAccountSettingsSource(accounts: [])
        let model = AccountsSettingsModel(source: source)
        await model.load()

        await source.holdSettings(1)
        let stale = Task { await model.loadPreviews() }
        try #require(await heldSettings(1, in: source))
        await model.setPreviews(true)
        #expect(model.previewsEnabled)

        await source.releaseFirstSetting()
        await stale.value
        #expect(model.previewsEnabled, "the older Off read landed")
    }

    @Test func aSuccessfulCommandClearsAStaleLoadError() async {
        let account = Self.account(state: .active)
        let source = FakeAccountSettingsSource(accounts: [account])
        let model = AccountsSettingsModel(source: source)
        await model.load()
        await source.setListFailure(CoreFailure.internalError(detail: "temporarily unreadable"))
        await model.load()
        #expect(model.loadError != nil)

        await source.setListFailure(nil)
        await model.rename(accountId: account.accountId, displayName: "Renamed")
        #expect(model.loadError == nil)
        #expect(model.commandStatus == "Renamed")
    }

    /// A previews read the core answers `CancellationError` (the load was
    /// replaced or the tab went away) shows no error under the toggle.
    @Test func aCancelledPreviewsReadShowsNoError() async {
        let source = FakeAccountSettingsSource(accounts: [])
        await source.setSettingsFailure(CancellationError())
        let model = AccountsSettingsModel(source: source)
        await model.load()
        #expect(model.previewsError == nil)
    }

    @Test func aCommandThatLandedSaysSoWhenTheListDoesNotRefresh() async {
        let account = Self.account(state: .active)
        let source = FakeAccountSettingsSource(accounts: [account])
        let model = AccountsSettingsModel(source: source)
        await model.load()
        await source.setListFailure(CoreFailure.internalError(detail: "the list is unreadable"))

        await model.rename(accountId: account.accountId, displayName: "Renamed")
        #expect(model.commandError?.hasPrefix("Renamed, but") == true, "\(model.commandError ?? "")")
        #expect(model.commandStatus == nil)
    }

    @Test func aStaleListCannotPauseAnAccountThatNeedsSignIn() async {
        let account = Self.account(state: .needsAttention)
        let source = FakeAccountSettingsSource(accounts: [account])
        let model = AccountsSettingsModel(source: source)
        await model.load()

        await model.togglePause(accountId: account.accountId)
        #expect(model.commandError != nil)
        #expect(await source.calls.isEmpty, "no pause or resume call")
    }

    @Test func aFailedMailboxReadKeepsOtherAccountsAndLastGoodFolders() async throws {
        let archive = Self.account(
            id: "imap-a", kind: .imap, state: .active, username: "a@example.org")
        let trash = Self.account(
            id: "imap-b", kind: .imap, state: .active, username: "b@example.org")
        let source = FakeAccountSettingsSource(accounts: [archive, trash])
        await source.list([Self.folder(1, "Archive", .archive)], for: "imap-a")
        await source.list([Self.folder(2, "Trash", .trash)], for: "imap-b")
        let model = AccountsSettingsModel(source: source)

        await model.load()
        #expect(model.mailboxErrors.isEmpty)
        #expect(model.mailboxes["imap-a"]?.map(\.mailboxId) == [1])
        #expect(model.mailboxes["imap-b"]?.map(\.mailboxId) == [2])

        await source.setMailboxFailure(
            CoreFailure.internalError(detail: "the folder index is unreadable"), for: "imap-a")
        await source.list([Self.folder(3, "Recent Trash", .trash)], for: "imap-b")
        await model.load()
        #expect(model.loadError == nil)
        #expect(model.mailboxErrors["imap-a"]?.contains("the folder index is unreadable") == true)
        #expect(model.mailboxErrors["imap-b"] == nil)
        #expect(model.mailboxes["imap-a"]?.map(\.mailboxId) == [1])
        #expect(model.mailboxes["imap-b"]?.map(\.mailboxId) == [3])

        await model.rename(accountId: "imap-a", displayName: "Archive Team")
        #expect(model.commandStatus == "Renamed")
        #expect(model.accounts.first?.displayName == "Archive Team")
        #expect(model.mailboxErrors["imap-a"] != nil)

        await source.setMailboxFailure(nil, for: "imap-a")
        await model.load()
        #expect(model.mailboxErrors.isEmpty)
        #expect(model.mailboxes["imap-a"]?.map(\.mailboxId) == [1])
        #expect(model.mailboxes["imap-b"]?.map(\.mailboxId) == [3])
    }

    @Test func aFailedAccountListReadCanBeRetried() async {
        let account = Self.account(state: .active)
        let source = FakeAccountSettingsSource(accounts: [account])
        await source.setListFailure(CoreFailure.internalError(detail: "the list is unreadable"))
        let model = AccountsSettingsModel(source: source)
        await model.load()
        #expect(model.loadError?.contains("the list is unreadable") == true)
        #expect(model.accounts.isEmpty)

        await source.setListFailure(nil)
        await model.load()
        #expect(model.loadError == nil)
        #expect(model.accounts.map(\.accountId) == [account.accountId])
    }

    @Test func previewsToggleWritesOnAndOff() async {
        let source = FakeAccountSettingsSource(accounts: [])
        let model = AccountsSettingsModel(source: source)
        await model.loadPreviews()
        #expect(model.previewsEnabled == false)

        await model.setPreviews(true)
        #expect(
            await source.calls == [.setSetting(key: "notifications.previews", value: "on")])
        #expect(model.previewsEnabled == true)

        await model.setPreviews(false)
        #expect(model.previewsEnabled == false)
        #expect(
            await source.calls == [
                .setSetting(key: "notifications.previews", value: "on"),
                .setSetting(key: "notifications.previews", value: "off"),
            ])
    }

    /// An account an Add Account sheet added on the main window shows
    /// in an open Settings → Accounts: the refresh reads the list again.
    @Test func aRefreshRereadsTheListTheOpenTabShows() async throws {
        let source = FakeAccountSettingsSource(accounts: [Self.account(state: .active)])
        let model = AccountsSettingsModel(source: source)
        let refresh = AccountsRefresh()
        let view = AccountsSettingsView(
            model: model, diagnostics: DiagnosticsModel(source: NoDiagnostics()),
            editor: ArchiveWriteTasks(), editorRevision: 0, onSignInAgain: { _ in },
            refresh: refresh)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 500),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.orderFront(nil)
        defer { window.close() }
        try #require(await listedEventually { model.accounts.count == 1 })

        await source.add(Self.account(id: "imap-1", kind: .imap, state: .active, name: "Work"))
        refresh.request()

        try #require(await listedEventually { model.accounts.count == 2 })
        #expect(await source.reads == 2)
    }

    private static func folder(
        _ id: Int64, _ name: String, _ role: MailboxRole? = nil, selectable: Bool = true
    ) -> Mailbox {
        Mailbox(
            mailboxId: id, accountId: "imap", name: name, delimiter: "/", role: role, kind: .folder,
            selectable: selectable, total: 0, unread: 0)
    }

    private static func account(
        id: String = "proton-1", kind: AccountKind = .proton,
        state: AccountState, name: String = "Owner", username: String? = nil
    ) -> Account {
        Account(
            accountId: id, kind: kind, displayName: name, state: state,
            stateReason: nil, sortOrder: 1,
            username: username ?? (kind == .proton ? "owner@example.org" : nil)
        )
    }
}

/// Wait until `count` list reads are held, or give up after 5 s.
private func heldLists(_ count: Int, in source: FakeAccountSettingsSource) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(5)
    while await source.heldListCount < count {
        if ContinuousClock.now >= deadline { return false }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return true
}

private func heldSettings(_ count: Int, in source: FakeAccountSettingsSource) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(5)
    while await source.heldSettingCount < count {
        if ContinuousClock.now >= deadline { return false }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return true
}

private actor FakeAccountSettingsSource: AccountSettingsSource {
    enum Call: Equatable {
        case update(accountId: String, displayName: String)
        case chooseFolder(accountId: String, role: FolderRole, mailboxId: Int64?)
        case pause(accountId: String)
        case resume(accountId: String)
        case disconnect(accountId: String)
        case setSetting(key: String, value: String)
    }

    private var stored: [Account]
    private(set) var calls: [Call] = []
    private(set) var reads = 0
    private var failure: (any Error)?
    private var settingsList: [Setting]

    init(accounts: [Account]) {
        stored = accounts
        settingsList = [Setting(key: "notifications.previews", value: "off", isDefault: true)]
    }

    private var listFailure: (any Error)?
    private var settingsFailure: (any Error)?
    /// List reads still to hold, and those held: each takes the list as
    /// it is called, then waits for a release, as a slow core read does.
    private var listsToHold = 0
    private var heldLists: [CheckedContinuation<Void, Never>] = []
    var heldListCount: Int { heldLists.count }
    func holdLists(_ count: Int) { listsToHold = count }
    func releaseFirstList() { if !heldLists.isEmpty { heldLists.removeFirst().resume() } }
    func releaseLastList() { heldLists.popLast()?.resume() }
    private var settingsToHold = 0
    private var heldSettings: [CheckedContinuation<Void, Never>] = []
    var heldSettingCount: Int { heldSettings.count }
    func holdSettings(_ count: Int) { settingsToHold = count }
    func releaseFirstSetting() { if !heldSettings.isEmpty { heldSettings.removeFirst().resume() } }
    func setSettingsFailure(_ failure: (any Error)?) { settingsFailure = failure }

    func setFailure(_ failure: (any Error)?) { self.failure = failure }
    func add(_ account: Account) { stored.append(account) }
    func setListFailure(_ failure: (any Error)?) { listFailure = failure }
    func storePreviews(_ value: String) {
        settingsList = [Setting(key: "notifications.previews", value: value, isDefault: false)]
    }

    func accounts() async throws -> [Account] {
        reads += 1
        if let listFailure { throw listFailure }
        let listed = stored
        if listsToHold > 0 {
            listsToHold -= 1
            await withCheckedContinuation { heldLists.append($0) }
        }
        return listed
    }

    func updateAccount(accountId: String, displayName: String) async throws -> Receipt {
        calls.append(.update(accountId: accountId, displayName: displayName))
        if let failure { throw failure }
        stored = stored.map { account in
            guard account.accountId == accountId else { return account }
            return Account(
                accountId: account.accountId, kind: account.kind, displayName: displayName,
                state: account.state, stateReason: account.stateReason,
                sortOrder: account.sortOrder, username: account.username
            )
        }
        return Self.receipt("update_account")
    }

    private var mailboxList: [Mailbox] = []
    private var mailboxLists: [String: [Mailbox]] = [:]
    private var mailboxFailures: [String: any Error] = [:]
    func list(_ mailboxes: [Mailbox]) { mailboxList = mailboxes }
    func list(_ mailboxes: [Mailbox], for accountId: String) { mailboxLists[accountId] = mailboxes }
    func setMailboxFailure(_ failure: (any Error)?, for accountId: String) {
        mailboxFailures[accountId] = failure
    }
    func mailboxes(accountId: String) async throws -> Mailboxes {
        if let failure = mailboxFailures[accountId] { throw failure }
        return Mailboxes(generation: 1, mailboxes: mailboxLists[accountId] ?? mailboxList)
    }

    func chooseFolder(accountId: String, role: FolderRole, mailboxId: Int64?) async throws -> Receipt {
        calls.append(.chooseFolder(accountId: accountId, role: role, mailboxId: mailboxId))
        if let failure { throw failure }
        for index in mailboxList.indices {
            let isChosen = mailboxList[index].mailboxId == mailboxId
            if isChosen || mailboxList[index].role == role.mailboxRole {
                mailboxList[index].role = isChosen ? role.mailboxRole : nil
                mailboxList[index].roleChosen = isChosen
            }
        }
        return Self.receipt("choose_folder")
    }

    func pauseAccount(accountId: String) async throws -> Receipt {
        calls.append(.pause(accountId: accountId))
        if let failure { throw failure }
        stored = stored.map { account in
            account.accountId == accountId ? Self.withState(account, .paused) : account
        }
        return Self.receipt("pause_account")
    }

    func resumeAccount(accountId: String) async throws -> Receipt {
        calls.append(.resume(accountId: accountId))
        if let failure { throw failure }
        stored = stored.map { account in
            account.accountId == accountId ? Self.withState(account, .active) : account
        }
        return Self.receipt("resume_account")
    }

    func disconnectAccount(accountId: String) async throws {
        calls.append(.disconnect(accountId: accountId))
        if let failure { throw failure }
        stored = stored.map { account in
            account.accountId == accountId ? Self.withState(account, .disconnected) : account
        }
    }

    func settings() async throws -> [Setting] {
        if let settingsFailure { throw settingsFailure }
        let listed = settingsList
        if settingsToHold > 0 {
            settingsToHold -= 1
            await withCheckedContinuation { heldSettings.append($0) }
        }
        return listed
    }

    func setSetting(key: String, value: String) async throws -> Receipt {
        calls.append(.setSetting(key: key, value: value))
        if let failure { throw failure }
        settingsList = settingsList.filter { $0.key != key }
            + [Setting(key: key, value: value, isDefault: false)]
        return Self.receipt("set_setting")
    }

    private static func withState(_ account: Account, _ state: AccountState) -> Account {
        Account(
            accountId: account.accountId, kind: account.kind, displayName: account.displayName,
            state: state, stateReason: account.stateReason, sortOrder: account.sortOrder,
            username: account.username
        )
    }

    private static func receipt(_ command: String) -> Receipt {
        Receipt(command: command, resultJson: "{}", createdAtMs: 0)
    }
}

private struct NoDiagnostics: DiagnosticsSource {
    func diagnosticsPackage(appVersion: String, osVersion: String) async throws -> String { "{}" }
}

@MainActor
private func listedEventually(_ predicate: @MainActor () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(5)
    while !predicate() {
        if ContinuousClock.now >= deadline || Task.isCancelled { return false }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return true
}

/// How many times a callback ran; a box, so a main-actor closure can
/// count without capturing a mutable local.
@MainActor
private final class CallCount {
    var value = 0
}
