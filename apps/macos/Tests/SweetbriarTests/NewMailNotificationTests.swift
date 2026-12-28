import Foundation
import SweetbriarBridge
import Testing
import UserNotifications
@testable import Sweetbriar

/// The new-mail notification text and the notifier's previews read
/// (spec/10 "Notifications"): the account's name is always there,
/// sender and subject only for one unseen message whose headers were
/// read, and a missing, unknown or failed previews setting means off.
/// One account keeps one entry, its count runs until the entry is
/// withdrawn or tapped, and what the app shows of the Inboxes decides
/// which entries go.
@MainActor
@Suite("New mail notifications")
struct NewMailNotificationTests {
    private static let accountName = "Owner"
    private static let sender = "Alice Example"
    private static let subject = "Quarterly Secret Subject"

    @Test func previewsOffHidesTheSenderAndSubject() {
        let mail = Self.mail(count: 1)
        let text = NewMailNotificationText.make(
            accountName: Self.accountName, mail: mail, unseen: 1, preview: nil)

        #expect(Self.allFields(text).contains { $0.contains(Self.accountName) })
        for field in Self.allFields(text) {
            #expect(!field.contains(Self.sender))
            #expect(!field.contains(Self.subject))
        }
    }

    @Test func previewsOnShowTheSenderAndSubjectForOneMessage() {
        let mail = Self.mail(count: 1)
        let text = NewMailNotificationText.make(
            accountName: Self.accountName, mail: mail, unseen: 1,
            preview: MessagePreview(sender: Self.sender, subject: Self.subject))

        #expect(text.title.contains(Self.subject))
        #expect(text.subtitle?.contains(Self.sender) == true)
        #expect(text.body.contains(Self.accountName))
    }

    @Test func severalMessagesSummarizeTheCountWithoutAPreview() {
        let mail = Self.mail(count: 3)
        let text = NewMailNotificationText.make(
            accountName: Self.accountName, mail: mail, unseen: 3,
            preview: MessagePreview(sender: Self.sender, subject: Self.subject))

        #expect(text.title.contains(Self.accountName))
        #expect(text.body.contains("3 new messages"))
        for field in Self.allFields(text) {
            #expect(!field.contains(Self.sender))
            #expect(!field.contains(Self.subject))
        }
    }

    @Test func aCountBeyondTheNewestIdsSummarizesTheFullCount() {
        let ids = (1...20).map { Int64($0) }
        let text = NewMailNotificationText.make(
            accountName: Self.accountName, mail: Self.mail(count: 25, messageIds: ids), unseen: 25,
            preview: MessagePreview(sender: Self.sender, subject: Self.subject))

        #expect(text.body.contains("25 new messages"))
        #expect(text.userInfo["count"] == "25")
        for field in Self.allFields(text) {
            #expect(!field.contains(Self.sender))
            #expect(!field.contains(Self.subject))
        }
    }

    /// A user who denied notifications pays no core reads per arrival:
    /// authorization is settled before the previews setting, the
    /// message headers and the account are read.
    @Test func aDeniedAuthorizationReadsNothingFromTheCore() async {
        let source = FakeNewMailSource(
            settings: Self.previews("on"), accounts: [Self.account()], message: Self.message())
        let poster = FakePoster(grants: [false])
        let notifier = NewMailNotifier(source: source, poster: poster)

        await notifier.handle(Self.mail(count: 1))
        #expect(await poster.notifications.isEmpty, "denied: nothing posts")
        #expect(await source.settingsReads == 0)
        #expect(await source.accountsReads == 0)
        #expect(await source.messageReads == 0)
    }

    @Test func aDeniedAuthorizationIsReadAgainOnTheNextArrival() async {
        let source = FakeNewMailSource(
            settings: Self.previews("off"), accounts: [Self.account()], message: nil)
        let poster = FakePoster(grants: [false, true])
        let notifier = NewMailNotifier(source: source, poster: poster)

        await notifier.handle(Self.mail(count: 1))
        #expect(await poster.notifications.isEmpty, "denied: nothing posts")

        await notifier.handle(Self.mail(count: 1))
        await notifier.handle(Self.mail(count: 1))
        #expect(await poster.notifications.count == 2, "granted later in System Settings")
        #expect(await poster.authorizationRequests == 2, "a grant is not re-read")
    }

    @Test func aTappedNotificationNamesItsAccount() {
        let key = NewMailNotificationTarget.accountIDKey
        #expect(NewMailNotificationTarget.accountID(from: [key: "account-7"]) == "account-7")
        #expect(NewMailNotificationTarget.accountID(from: [key: ""]) == nil)
        #expect(NewMailNotificationTarget.accountID(from: [key: 42]) == nil)
        #expect(NewMailNotificationTarget.accountID(from: ["other": "account-7"]) == nil)
    }

    @Test func anAccountsNotificationIdentifierIsStable() {
        #expect(
            NewMailNotificationTarget.identifier(forAccountId: "account-7") == "new-mail.account-7")
        #expect(NewMailNotificationTarget.identifier(forAccountId: "other") == "new-mail.other")
    }

    @Test func anAccountKeepsOneEntry() async {
        let source = FakeNewMailSource(
            settings: Self.previews("on"), accounts: [Self.account()], message: Self.message())
        let poster = FakePoster()
        let notifier = NewMailNotifier(source: source, poster: poster)

        await notifier.handle(Self.mail(count: 1))
        await notifier.handle(Self.mail(count: 3))

        let posted = await poster.notifications
        #expect(posted.map(\.identifier) == ["new-mail.proton-1", "new-mail.proton-1"])
        #expect(posted.allSatisfy { $0.threadIdentifier == "proton-1" })
    }

    @Test func aReplacementCountsEveryUnseenMessage() async throws {
        let source = FakeNewMailSource(
            settings: Self.previews("on"), accounts: [Self.account()], message: Self.message())
        let poster = FakePoster()
        let notifier = NewMailNotifier(source: source, poster: poster)

        await notifier.handle(Self.mail(count: 1))
        await notifier.handle(Self.mail(count: 3))

        let posted = try #require(await poster.notifications.last)
        #expect(posted.title == Self.accountName)
        #expect(posted.body == "4 new messages")
        #expect(posted.userInfo["count"] == "4")
        for field in Self.allFields(posted) {
            #expect(!field.contains(Self.sender))
            #expect(!field.contains(Self.subject))
        }
        #expect(await source.messageReads == 1, "the second arrival reads no headers")
    }

    @Test func aDeniedArrivalAddsNothingToTheCount() async throws {
        let source = FakeNewMailSource(
            settings: Self.previews("off"), accounts: [Self.account()], message: nil)
        let poster = FakePoster(grants: [false, true])
        let notifier = NewMailNotifier(source: source, poster: poster)

        await notifier.handle(Self.mail(count: 2))
        await notifier.handle(Self.mail(count: 1))

        let posted = try #require(await poster.notifications.first)
        #expect(await poster.notifications.count == 1)
        #expect(posted.body == "1 new message")
    }

    @Test func showingTheInboxWhileActiveWithdrawsTheNotification() async throws {
        let source = FakeNewMailSource(
            settings: Self.previews("off"), accounts: [Self.account()], message: nil)
        let poster = FakePoster()
        let notifier = NewMailNotifier(source: source, poster: poster)

        await notifier.handle(Self.mail(count: 1))
        await notifier.handle(Self.mail(count: 1))
        await notifier.updateInboxState(
            NewMailInboxState(isActive: true, shownAccountIds: ["proton-1"]))
        #expect(await poster.withdrawals == ["proton-1"])

        await notifier.updateInboxState(
            NewMailInboxState(isActive: false, shownAccountIds: ["proton-1"]))
        await notifier.handle(Self.mail(count: 1))
        let posted = try #require(await poster.notifications.last)
        #expect(posted.body == "1 new message", "the count starts again")
    }

    @Test func anInactiveAppKeepsTheNotificationForTheShownInbox() async {
        let source = FakeNewMailSource(
            settings: Self.previews("off"), accounts: [Self.account()], message: nil)
        let poster = FakePoster()
        let notifier = NewMailNotifier(source: source, poster: poster)

        await notifier.handle(Self.mail(count: 1))
        await notifier.updateInboxState(
            NewMailInboxState(isActive: false, shownAccountIds: ["proton-1"]))

        #expect(await poster.withdrawals.isEmpty)
        #expect(await poster.notifications.count == 1)
    }

    @Test func anotherAccountsStateLeavesTheNotificationAlone() async {
        let source = FakeNewMailSource(
            settings: Self.previews("off"), accounts: [Self.account()], message: nil)
        let poster = FakePoster()
        let notifier = NewMailNotifier(source: source, poster: poster)

        await notifier.handle(Self.mail(count: 1))
        await notifier.updateInboxState(NewMailInboxState(
            isActive: true, shownAccountIds: ["imap-2"], unreadByAccount: ["imap-2": 0]))

        #expect(await poster.withdrawals.isEmpty)
        #expect(await poster.notifications.count == 1)
    }

    @Test func anInboxWithNoUnreadMessageLeftWithdrawsTheNotification() async throws {
        let source = FakeNewMailSource(
            settings: Self.previews("off"), accounts: [Self.account()], message: nil)
        let poster = FakePoster()
        let notifier = NewMailNotifier(source: source, poster: poster)

        await notifier.handle(Self.mail(count: 2))
        await notifier.updateInboxState(NewMailInboxState(unreadByAccount: ["proton-1": 3]))
        #expect(await poster.withdrawals.isEmpty, "unread messages keep it")
        await notifier.updateInboxState(NewMailInboxState(unreadByAccount: [:]))
        #expect(await poster.withdrawals.isEmpty, "an unknown Inbox keeps it")
        await notifier.updateInboxState(NewMailInboxState(unreadByAccount: ["proton-1": 0]))
        #expect(await poster.withdrawals == ["proton-1"])

        await notifier.handle(Self.mail(count: 1))
        let posted = try #require(await poster.notifications.last)
        #expect(posted.body == "1 new message", "the count starts again")
    }

    /// The sidebar's count trails an arrival: a zero it read before the
    /// message came must not take the message's notification away.
    @Test func aCountFromBeforeTheArrivalKeepsTheNotification() async {
        let source = FakeNewMailSource(
            settings: Self.previews("off"), accounts: [Self.account()], message: nil)
        let poster = FakePoster()
        let notifier = NewMailNotifier(source: source, poster: poster)

        await notifier.updateInboxState(NewMailInboxState(unreadByAccount: ["proton-1": 0]))
        await notifier.handle(Self.mail(count: 1))
        await notifier.updateInboxState(
            NewMailInboxState(isActive: true, unreadByAccount: ["proton-1": 0]))
        #expect(await poster.withdrawals.isEmpty)

        await notifier.updateInboxState(NewMailInboxState(unreadByAccount: ["proton-1": 1]))
        await notifier.updateInboxState(NewMailInboxState(unreadByAccount: ["proton-1": 0]))
        #expect(await poster.withdrawals == ["proton-1"])
    }

    @Test func anArrivalInTheShownInboxWhileActivePostsNothing() async throws {
        let source = FakeNewMailSource(
            settings: Self.previews("on"), accounts: [Self.account()], message: Self.message())
        let poster = FakePoster()
        let notifier = NewMailNotifier(source: source, poster: poster)

        await notifier.updateInboxState(
            NewMailInboxState(isActive: true, shownAccountIds: ["proton-1"]))
        await notifier.handle(Self.mail(count: 2))

        #expect(await poster.notifications.isEmpty)
        #expect(await poster.authorizationRequests == 0)
        #expect(await source.settingsReads == 0)
        #expect(await source.accountsReads == 0)
        #expect(await source.messageReads == 0)

        // The app went to the background: the next arrival counts from one.
        await notifier.updateInboxState(
            NewMailInboxState(isActive: false, shownAccountIds: ["proton-1"]))
        await notifier.handle(Self.mail(count: 1))
        let posted = try #require(await poster.notifications.first)
        #expect(posted.userInfo["count"] == "1")
    }

    /// The first arrival may wait on the permission prompt, and every
    /// arrival on its reads: what the app shows can change meanwhile.
    @Test func anInboxOpenedWhileTheArrivalIsReadPostsNothing() async throws {
        let source = FakeNewMailSource(
            settings: Self.previews("off"), accounts: [Self.account()], message: nil)
        let poster = FakePoster()
        let notifier = NewMailNotifier(source: source, poster: poster)

        await source.onNextAccountsRead {
            await notifier.updateInboxState(
                NewMailInboxState(isActive: true, shownAccountIds: ["proton-1"]))
        }
        await notifier.handle(Self.mail(count: 2))
        #expect(await poster.notifications.isEmpty)

        await notifier.updateInboxState(
            NewMailInboxState(isActive: false, shownAccountIds: ["proton-1"]))
        await notifier.handle(Self.mail(count: 1))
        let posted = try #require(await poster.notifications.first)
        #expect(posted.body == "1 new message", "the seen messages don't count")
    }

    @Test func cancellingDuringAnAccountReadSuppressesTheNotification() async {
        let source = FakeNewMailSource(
            settings: Self.previews("off"), accounts: [Self.account()], message: nil)
        let poster = FakePoster()
        let notifier = NewMailNotifier(source: source, poster: poster)
        await source.onNextAccountsRead {
            withUnsafeCurrentTask { task in task?.cancel() }
        }
        let arrival = Task { await notifier.handle(Self.mail(count: 1)) }
        await arrival.value
        #expect(arrival.isCancelled)
        #expect(await poster.notifications.isEmpty)
    }

    @Test func aTapWhileTheNextArrivalIsReadRestartsItsCount() async throws {
        let source = FakeNewMailSource(
            settings: Self.previews("on"), accounts: [Self.account()], message: Self.message())
        let poster = FakePoster()
        let notifier = NewMailNotifier(source: source, poster: poster)

        await notifier.handle(Self.mail(count: 2))
        await source.onNextAccountsRead {
            await notifier.notificationTapped(accountId: "proton-1")
        }
        await notifier.handle(Self.mail(count: 1))

        let posted = try #require(await poster.notifications.last)
        #expect(posted.userInfo["count"] == "1")
        #expect(posted.title.contains(Self.subject), "one unseen message has its preview")
    }

    @Test func aTappedNotificationWithdrawsAndRestartsTheCount() async throws {
        let source = FakeNewMailSource(
            settings: Self.previews("off"), accounts: [Self.account()], message: nil)
        let poster = FakePoster()
        let notifier = NewMailNotifier(source: source, poster: poster)

        await notifier.handle(Self.mail(count: 2))
        await notifier.notificationTapped(accountId: "proton-1")
        #expect(await poster.withdrawals == ["proton-1"])

        await notifier.handle(Self.mail(count: 1))
        let posted = try #require(await poster.notifications.last)
        #expect(posted.body == "1 new message")
    }

    @Test func aTapForAnAccountWithoutAnOutstandingCountStillWithdraws() async {
        let source = FakeNewMailSource(settings: [], accounts: [], message: nil)
        let poster = FakePoster()
        let notifier = NewMailNotifier(source: source, poster: poster)

        await notifier.notificationTapped(accountId: "proton-1")

        #expect(await poster.withdrawals == ["proton-1"])
    }

    @Test func theWithdrawalRule() {
        let state = NewMailInboxState(
            isActive: false, shownAccountIds: ["proton-1"],
            unreadByAccount: ["proton-1": 1, "imap-2": 0])
        #expect(!state.showsInbox("proton-1"), "an inactive app shows nothing")
        #expect(state.unread("imap-2") == 0)
        #expect(state.unread("graph-3") == nil, "an unknown Inbox")

        var active = state
        active.isActive = true
        #expect(active.showsInbox("proton-1"))
        #expect(!active.showsInbox("imap-2"))
    }

    @Test func theShownInboxesFollowTheList() {
        let mailboxes: [String: [Mailbox]] = [
            "proton-1": [
                Self.mailbox(id: 1, accountId: "proton-1", role: .inbox, unread: 2),
                Self.mailbox(id: 2, accountId: "proton-1", role: .sent, unread: 5),
            ],
            "imap-2": [Self.mailbox(id: 11, accountId: "imap-2", role: .inbox, unread: 0)],
        ]

        #expect(NewMailInboxState.shownInboxAccountIds(
            for: .unified(.inbox), mailboxes: mailboxes) == ["proton-1", "imap-2"])
        #expect(NewMailInboxState.shownInboxAccountIds(
            for: .mailbox(1), mailboxes: mailboxes) == ["proton-1"])
        #expect(NewMailInboxState.shownInboxAccountIds(
            for: .mailbox(2), mailboxes: mailboxes) == [], "Sent is not an Inbox")
        #expect(NewMailInboxState.shownInboxAccountIds(
            for: .unified(.sent), mailboxes: mailboxes) == [])
        #expect(NewMailInboxState.shownInboxAccountIds(
            for: .flagged, mailboxes: mailboxes) == [])
        #expect(NewMailInboxState.shownInboxAccountIds(
            for: nil, mailboxes: mailboxes) == [])
        #expect(NewMailInboxState.unreadInboxByAccount(
            in: mailboxes) == ["proton-1": 2, "imap-2": 0])
    }

    @Test func theAppDelegateAnswersTheNotificationDelegateSelectors() {
        // The Objective-C runtime only routes the completion-handler
        // selectors; an async or mislabelled Swift method compiles and
        // is never called.
        let delegate = AppDelegate()
        #expect(delegate.responds(
            to: NSSelectorFromString("userNotificationCenter:willPresentNotification:withCompletionHandler:")))
        #expect(delegate.responds(
            to: NSSelectorFromString("userNotificationCenter:didReceiveNotificationResponse:withCompletionHandler:")))
    }

    @Test func willPresentSuppressesSoundWhileTheAppIsActive() {
        // A notification that arrives while Sweetbriar is frontmost
        // shows a banner and lands in Notification Center, but does
        // not play a sound: the user is already looking at the app.
        let active = AppDelegate.notificationPresentationOptions(appActive: true)
        #expect(active.contains(.banner))
        #expect(active.contains(.list))
        #expect(!active.contains(.sound))

        let inactive = AppDelegate.notificationPresentationOptions(appActive: false)
        #expect(inactive.contains(.banner))
        #expect(inactive.contains(.list))
        #expect(inactive.contains(.sound))
    }

    @Test func previewsOnShowsTheHeadersAndAsksAuthorizationOnce() async throws {
        let source = FakeNewMailSource(
            settings: Self.previews("on"),
            accounts: [Self.account()],
            message: Self.message())
        let poster = FakePoster()
        let notifier = NewMailNotifier(source: source, poster: poster)

        await notifier.handle(Self.mail(count: 1))
        await notifier.handle(Self.mail(count: 1))

        let posted = try #require(await poster.notifications.first)
        #expect(posted.title.contains(Self.subject))
        #expect(posted.subtitle?.contains(Self.sender) == true)
        #expect(await poster.notifications.count == 2)
        #expect(await poster.authorizationRequests == 1, "one ask serves every arrival")
    }

    @Test func anUnknownOrMissingPreviewsSettingMeansOff() async throws {
        let cases: [[Setting]?] = [
            nil,
            [],
            Self.previews("sometimes"),
        ]
        for settings in cases {
            let source = FakeNewMailSource(
                settings: settings ?? [], accounts: [Self.account()], message: Self.message())
            let poster = FakePoster()
            let notifier = NewMailNotifier(source: source, poster: poster)

            await notifier.handle(Self.mail(count: 1))

            let posted = try #require(await poster.notifications.first)
            for field in Self.allFields(posted) {
                #expect(!field.contains(Self.sender))
                #expect(!field.contains(Self.subject))
            }
            #expect(await poster.authorizationRequests == 1)
        }
    }

    @Test func aFailedPreviewsReadMeansOff() async throws {
        let source = FakeNewMailSource(
            settings: Self.previews("on"),
            accounts: [Self.account()],
            message: Self.message())
        await source.setSettingsError(CoreFailure.unavailable(reason: "store closed"))
        let poster = FakePoster()
        let notifier = NewMailNotifier(source: source, poster: poster)

        await notifier.handle(Self.mail(count: 1))

        let posted = try #require(await poster.notifications.first)
        for field in Self.allFields(posted) {
            #expect(!field.contains(Self.sender))
            #expect(!field.contains(Self.subject))
        }
    }

    @Test func aFailedPreviewReadFallsBackToTheNoPreviewText() async throws {
        let source = FakeNewMailSource(
            settings: Self.previews("on"),
            accounts: [Self.account()],
            message: Self.message())
        await source.setMessageError(CoreFailure.notFound(what: "message"))
        let poster = FakePoster()
        let notifier = NewMailNotifier(source: source, poster: poster)

        await notifier.handle(Self.mail(count: 1))

        let posted = try #require(await poster.notifications.first)
        for field in Self.allFields(posted) {
            #expect(!field.contains(Self.sender))
            #expect(!field.contains(Self.subject))
        }
        #expect(Self.allFields(posted).contains { $0.contains(Self.accountName) })
    }

    @Test func aFailingSubscribeNeverAsksForAuthorization() async {
        let source = FakeNewMailSource(settings: [], accounts: [], message: nil)
        let poster = FakePoster()
        let notifier = NewMailNotifier(source: source, poster: poster)

        notifier.start()
        // The fixture's subscribeNewMail() throws, so no arrival and no
        // permission request: the app never asks at launch.
        await notifier.stop()
        #expect(await poster.authorizationRequests == 0)
    }

    @Test func theLoopPostsEachArrivalUntilStopped() async throws {
        let source = FakeNewMailSource(
            settings: Self.previews("off"), accounts: [Self.account()], message: nil,
            stream: FakeNewMailStream(mails: [Self.mail(count: 1)]))
        let poster = FakePoster()
        let notifier = NewMailNotifier(source: source, poster: poster)

        notifier.start()
        try #require(await poster.waitForNotifications(1))
        await notifier.stop()

        #expect(await poster.authorizationRequests == 1)
        let posted = try #require(await poster.notifications.first)
        #expect(Self.allFields(posted).contains { $0.contains(Self.accountName) })
    }

    private static func allFields(_ notification: NewMailNotification) -> [String] {
        [notification.title, notification.body, notification.subtitle ?? ""]
            + notification.userInfo.values
    }

    private static func previews(_ value: String) -> [Setting] {
        [Setting(key: "notifications.previews", value: value, isDefault: false)]
    }

    private static func mail(count: UInt32, messageIds: [Int64]? = nil) -> NewMail {
        NewMail(
            accountId: "proton-1", count: count,
            messageIds: messageIds ?? (count == 1 ? [7] : [9, 8, 7]))
    }

    private static func mailbox(
        id: Int64, accountId: String, role: MailboxRole, unread: UInt64
    ) -> Mailbox {
        Mailbox(
            mailboxId: id, accountId: accountId, name: "Mailbox \(id)", delimiter: nil,
            role: role, kind: .folder, selectable: true, total: unread, unread: unread)
    }

    private static func account() -> Account {
        Account(
            accountId: "proton-1", kind: .proton, displayName: Self.accountName,
            state: .active, stateReason: nil, sortOrder: 1,
            username: "owner@example.test")
    }

    private static func message() -> ReaderMessage {
        ReaderMessage(
            messageId: 7,
            headers: ReaderHeaders(
                from: [ReaderAddress(name: Self.sender, address: "alice@example.test")],
                to: [], cc: [], date: nil, subject: Self.subject,
                messageId: "<7@example.test>"),
            accountId: "proton-1", accountDisplayName: Self.accountName,
            occurrences: [], threadId: nil, tags: [], note: nil,
            bodyAvailability: .notAcquired)
    }
}

private actor FakeNewMailSource: NewMailSource {
    private var settingsList: [Setting]
    private var settingsError: (any Error)?
    private var accountsList: [Account]
    private var message: ReaderMessage?
    private var messageError: (any Error)?
    private let stream: (any NewMailStream)?

    init(
        settings: [Setting], accounts: [Account], message: ReaderMessage?,
        stream: (any NewMailStream)? = nil
    ) {
        self.settingsList = settings
        self.accountsList = accounts
        self.message = message
        self.stream = stream
    }

    func setSettingsError(_ error: (any Error)?) { settingsError = error }
    func setMessageError(_ error: (any Error)?) { messageError = error }

    /// How often each read was asked for, so a test can see that a
    /// denied authorization costs none of them.
    private(set) var settingsReads = 0
    private(set) var accountsReads = 0
    private(set) var messageReads = 0

    private var accountsReadHook: (@Sendable () async -> Void)?
    /// Run `hook` once, inside the next `accounts()` read.
    func onNextAccountsRead(_ hook: @escaping @Sendable () async -> Void) {
        accountsReadHook = hook
    }

    func subscribeNewMail() async throws -> any NewMailStream {
        guard let stream else {
            throw CoreFailure.unavailable(reason: "no stream in this fixture")
        }
        return stream
    }

    func settings() async throws -> [Setting] {
        settingsReads += 1
        if let settingsError { throw settingsError }
        return settingsList
    }

    func accounts() async throws -> [Account] {
        accountsReads += 1
        let hook = accountsReadHook
        accountsReadHook = nil
        await hook?()
        return accountsList
    }

    func getMessage(messageId: Int64) async throws -> ReaderMessage {
        messageReads += 1
        if let messageError { throw messageError }
        guard let message else { throw CoreFailure.notFound(what: "message") }
        return message
    }
}

private actor FakePoster: NewMailPoster {
    private(set) var authorizationRequests = 0
    private(set) var notifications: [NewMailNotification] = []
    /// The accounts whose notification was withdrawn, in order.
    private(set) var withdrawals: [String] = []
    /// The answers to successive requests; granted once they run out.
    private var grants: [Bool]

    init(grants: [Bool] = []) {
        self.grants = grants
    }

    func requestAuthorization() async -> Bool {
        authorizationRequests += 1
        return grants.isEmpty ? true : grants.removeFirst()
    }

    func post(_ notification: NewMailNotification) async {
        notifications.append(notification)
    }

    func withdraw(accountId: String) async {
        withdrawals.append(accountId)
    }

    func withdraw(identifier: String) async {}

    /// Wait for `count` posts; the loop runs on the main actor, so the
    /// test's await lets it proceed.
    func waitForNotifications(_ count: Int) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while notifications.count < count {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }
}

/// A stream that yields its mails, then waits until cancelled.
private actor FakeNewMailStream: NewMailStream {
    private var mails: [NewMail]

    init(mails: [NewMail]) { self.mails = mails }

    func next() async throws -> NewMail {
        if !mails.isEmpty { return mails.removeFirst() }
        try await Task.sleep(for: .seconds(3_600))
        throw CancellationError()
    }
}
