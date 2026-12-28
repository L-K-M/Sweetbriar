import Foundation
import SweetbriarBridge
import UserNotifications

/// One new-mail notification as the poster shows it (spec/10
/// "Notifications"): its identifiers and its finished title, subtitle,
/// body and userInfo, already redacted by the formatter.
extension Notification.Name {
    /// New mail arrived in some account; compose windows reread their
    /// recipient check (spec/08 "Recipient check").
    static let sweetbriarMailArrived = Notification.Name("ch.lkmc.Sweetbriar.mailArrived")
}

struct NewMailNotification: Sendable, Equatable {
    /// The request identifier; one per account, so a later arrival
    /// replaces the earlier entry.
    var identifier: String
    /// The account's id, which groups the account's entries.
    var threadIdentifier: String
    var title: String
    var subtitle: String?
    var body: String
    var userInfo: [String: String]
}

/// The one message's headers a preview shows (spec/10).
struct MessagePreview: Sendable, Equatable {
    var sender: String?
    var subject: String?
}

/// Builds one arrival's notification text (spec/10). Pure Foundation
/// only: no notification center, no I/O, so tests drive it directly.
/// The account's display name always appears; sender and subject only
/// when one message is unseen and its preview was read. `unseen`
/// counts every message that arrived since the account's notification
/// was last withdrawn or tapped, so a replacement says more than the
/// newest batch.
enum NewMailNotificationText {
    static func make(
        accountName: String, mail: NewMail, unseen: UInt32, preview: MessagePreview?
    ) -> NewMailNotification {
        let userInfo = [
            NewMailNotificationTarget.accountIDKey: mail.accountId,
            "count": String(unseen),
        ]
        let identifier = NewMailNotificationTarget.identifier(forAccountId: mail.accountId)
        guard let preview, unseen == 1 else {
            let summary = unseen == 1 ? "1 new message" : "\(unseen) new messages"
            return NewMailNotification(
                identifier: identifier, threadIdentifier: mail.accountId,
                title: accountName, subtitle: nil, body: summary, userInfo: userInfo)
        }
        let subject = preview.subject.flatMap { $0.isEmpty ? nil : $0 }
        return NewMailNotification(
            identifier: identifier, threadIdentifier: mail.accountId,
            title: subject ?? "New message",
            subtitle: preview.sender.flatMap { $0.isEmpty ? nil : $0 },
            body: accountName,
            userInfo: userInfo)
    }
}

/// What the app shows of the accounts' Inboxes, as far as the
/// withdrawal rule needs it (spec/10 "Notifications"). Pure
/// Foundation, so tests drive the rule without a window.
struct NewMailInboxState: Sendable, Equatable {
    /// Whether the app is active.
    var isActive: Bool
    /// The accounts whose Inbox the main window shows.
    var shownAccountIds: Set<String>
    /// Each account's unread Inbox messages, as the sidebar last read
    /// them. An account that is absent is unknown and keeps its
    /// notification.
    var unreadByAccount: [String: UInt64]

    init(
        isActive: Bool = false, shownAccountIds: Set<String> = [],
        unreadByAccount: [String: UInt64] = [:]
    ) {
        self.isActive = isActive
        self.shownAccountIds = shownAccountIds
        self.unreadByAccount = unreadByAccount
    }

    /// Whether the reader is looking at the account's Inbox: the app
    /// is active and shows it.
    func showsInbox(_ accountId: String) -> Bool {
        isActive && shownAccountIds.contains { sameStoredID($0, accountId) }
    }

    /// The account's unread Inbox messages; nil when unknown.
    func unread(_ accountId: String) -> UInt64? {
        unreadByAccount.first { sameStoredID($0.key, accountId) }?.value
    }

    /// The accounts whose Inbox a shown list holds: every account's
    /// for the All Inboxes view, the one account's for its own Inbox
    /// mailbox, none for any other list.
    static func shownInboxAccountIds(
        for spec: WindowSpec?, mailboxes: [String: [Mailbox]]
    ) -> Set<String> {
        guard let spec else { return [] }
        switch spec {
        case .unified(.inbox):
            return Set(mailboxes.keys)
        case .mailbox(let mailboxId):
            var shown: Set<String> = []
            for (accountId, list) in mailboxes
            where list.contains(where: { $0.mailboxId == mailboxId && $0.role == .inbox }) {
                shown.insert(accountId)
            }
            return shown
        default:
            return []
        }
    }

    /// Each account's unread Inbox messages; an account without an
    /// Inbox is absent.
    static func unreadInboxByAccount(in mailboxes: [String: [Mailbox]]) -> [String: UInt64] {
        var unread: [String: UInt64] = [:]
        for (accountId, list) in mailboxes {
            guard let inbox = list.first(where: { $0.role == .inbox }) else { continue }
            unread[accountId] = inbox.unread
        }
        return unread
    }
}

/// Posts one new-mail notification (spec/10). Tests substitute a fake.
protocol NewMailPoster: Sendable {
    /// Ask for notification authorization on the first arrival; later
    /// calls while it is denied only re-read the user's decision.
    func requestAuthorization() async -> Bool
    /// Show one notification; one whose identifier is already in
    /// Notification Center replaces that entry.
    func post(_ notification: NewMailNotification) async
    /// Take the account's notification out of Notification Center.
    func withdraw(accountId: String) async
    /// Take one exact notification out of Notification Center.
    func withdraw(identifier: String) async
}

/// Posts through `UNUserNotificationCenter` (spec/10).
struct UNUserNotificationCenterPoster: NewMailPoster {
    func requestAuthorization() async -> Bool {
        do {
            return try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound])
        } catch {
            return false
        }
    }

    func post(_ notification: NewMailNotification) async {
        let content = UNMutableNotificationContent()
        content.title = notification.title
        content.subtitle = notification.subtitle ?? ""
        content.body = notification.body
        content.threadIdentifier = notification.threadIdentifier
        content.userInfo = notification.userInfo
        let request = UNNotificationRequest(
            identifier: notification.identifier, content: content, trigger: nil)
        do {
            try await UNUserNotificationCenter.current().add(request)
        } catch {
            // A notification that can't be shown is not worth an alert
            // of its own; the next arrival is a fresh chance.
            print("new-mail notification: \(error.localizedDescription)")
        }
    }

    func withdraw(accountId: String) async {
        UNUserNotificationCenter.current().removeDeliveredNotifications(
            withIdentifiers: [NewMailNotificationTarget.identifier(forAccountId: accountId)])
    }

    func withdraw(identifier: String) async {
        UNUserNotificationCenter.current().removeDeliveredNotifications(
            withIdentifiers: [identifier])
    }
}

/// Watches the accounts' Inbox arrivals and keeps one notification
/// per account in Notification Center (spec/10). The app starts it
/// once the archive session is open and stops it with the archive or
/// at termination.
@MainActor
final class NewMailNotifier {
    /// spec/10's previews setting key and its on value.
    static let previewsSettingKey = "notifications.previews"
    private static let previewsOn = "on"
    private static let fallbackAccountName = "Sweetbriar"

    private let source: any NewMailSource
    private let poster: any NewMailPoster
    private var loop: Task<Void, Never>?
    private var authorized = false
    /// The messages that arrived per account since its notification
    /// was last withdrawn or tapped. In memory for the session only
    /// (spec/10).
    private var unseenCounts: [String: UInt32] = [:]
    /// The accounts whose Inbox count has shown unread mail since their
    /// last arrival. The sidebar's count trails an arrival, so a zero
    /// from before it says nothing about the new message.
    private var countsCaughtUp: Set<String> = []
    /// What the app last showed of the accounts' Inboxes.
    private var inboxState = NewMailInboxState()

    init(source: any NewMailSource, poster: any NewMailPoster) {
        self.source = source
        self.poster = poster
    }

    deinit {
        loop?.cancel()
    }

    /// Start the pull loop once; a second call is a no-op.
    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in await self?.pull() }
    }

    /// Cancel the loop and wait for the in-flight `next` to end, so no
    /// notification is posted after the archive closed.
    func stop() async {
        let running = loop
        loop = nil
        running?.cancel()
        await running?.value
    }

    private func pull() async {
        do {
            let stream = try await source.subscribeNewMail()
            while !Task.isCancelled {
                let mail = try await stream.next()
                guard !Task.isCancelled else { return }
                await handle(mail)
            }
        } catch is CancellationError {
            // stop() cancelled the loop.
        } catch {
            // The subscription is done (the archive is closing or the
            // core went away): stop rather than spin on a dead stream,
            // but leave a trace, since notifications stay off for the
            // rest of the session.
            print("new-mail subscription ended: \(error.localizedDescription)")
        }
    }

    /// Handle one arrival. Tests drive this directly so a previews
    /// read is observable without a notification center.
    func handle(_ mail: NewMail) async {
        // Compose windows reread their recipient check (spec/08).
        NotificationCenter.default.post(name: .sweetbriarMailArrived, object: nil)
        // The reader is looking at this account's Inbox: there is
        // nothing for a notification to point at, so nothing is read
        // or posted.
        guard !inboxState.showsInbox(mail.accountId) else { return }
        if !authorized {
            // The first call may prompt; once the user decided, the
            // call only reports the current decision, so a later
            // grant in System Settings takes effect without a relaunch.
            // Asked before anything is read: a user who denied
            // notifications pays no core reads per arrival, and a first
            // prompt isn't delayed behind them.
            authorized = await poster.requestAuthorization()
        }
        guard authorized, !Task.isCancelled else { return }
        let accountName = await accountName(for: mail.accountId)
        let previewEnabled = await previewsEnabled()
        // Nothing is awaited between this check and the count below
        // unless the message is the only unseen one and stays it.
        var preview: MessagePreview?
        if previewEnabled, unseenCounts[mail.accountId] == nil, mail.count == 1, mail.messageIds.count == 1 {
            preview = await loadPreview(messageId: mail.messageIds[0])
        }
        // The permission prompt and the reads take time. The Inbox may
        // have been opened, or the last notification tapped, since.
        guard !Task.isCancelled, !inboxState.showsInbox(mail.accountId) else { return }
        let unseen = Self.adding(mail.count, to: unseenCounts[mail.accountId] ?? 0)
        unseenCounts[mail.accountId] = unseen
        countsCaughtUp.remove(mail.accountId)
        let text = NewMailNotificationText.make(
            accountName: accountName, mail: mail, unseen: unseen, preview: preview)
        await poster.post(text)
    }

    /// Take what the app shows of the accounts' Inboxes (spec/10) and
    /// withdraw every outstanding notification that no longer has
    /// anything to point at.
    func updateInboxState(_ state: NewMailInboxState) async {
        inboxState = state
        for accountId in Array(unseenCounts.keys) {
            let unread = state.unread(accountId)
            if let unread, unread > 0 { countsCaughtUp.insert(accountId) }
            let allRead = unread == 0 && countsCaughtUp.contains(accountId)
            guard state.showsInbox(accountId) || allRead else { continue }
            unseenCounts[accountId] = nil
            await poster.withdraw(accountId: accountId)
        }
    }

    /// The account's notification was tapped: take it out of
    /// Notification Center and start its count again (spec/10).
    func notificationTapped(accountId: String) async {
        unseenCounts[accountId] = nil
        await poster.withdraw(accountId: accountId)
    }

    /// The running count saturates rather than wrapping: a count that
    /// wrapped would understate what arrived.
    private static func adding(_ count: UInt32, to total: UInt32) -> UInt32 {
        let sum = total.addingReportingOverflow(count)
        return sum.overflow ? UInt32.max : sum.partialValue
    }

    /// spec/10: previews only when the setting reads "on"; a missing
    /// setting, any other value or a failure is off.
    private func previewsEnabled() async -> Bool {
        guard let settings = try? await source.settings(),
            let setting = settings.first(where: { $0.key == Self.previewsSettingKey })
        else { return false }
        return setting.value == Self.previewsOn
    }

    /// The account's display name from `accounts()`; a read failure
    /// still names the app rather than dropping the notification.
    private func accountName(for accountId: String) async -> String {
        guard let accounts = try? await source.accounts(),
            let account = accounts.first(where: { sameStoredID($0.accountId, accountId) })
        else { return Self.fallbackAccountName }
        return account.displayName
    }

    /// Read one message's headers for a preview; a failed read falls
    /// back to the no-preview text (spec/10).
    private func loadPreview(messageId: Int64) async -> MessagePreview? {
        guard let message = try? await source.getMessage(messageId: messageId) else { return nil }
        let sender = message.headers.from.first
        let name = sender?.name.flatMap { $0.isEmpty ? nil : $0 }
        return MessagePreview(sender: name ?? sender?.address, subject: message.headers.subject)
    }
}
