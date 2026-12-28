import Foundation
import SweetbriarBridge

/// Says what became of a sent or scheduled message when the user can't
/// know (spec/10 "Notifications"): Sweetbriar wasn't open to send it,
/// someone replied before it went out, or nobody has replied to it.
@MainActor
final class OutBoxNotifier {
    /// The `userInfo` key that leads a tap to the Out Box.
    nonisolated static let outBoxKey = "outBox"

    private let source: any SendSource
    private let poster: any NewMailPoster
    private var loop: Task<Void, Never>?
    /// What was already announced, for the session.
    private var announced: Set<String> = []
    /// Which attempt each delivered identifier belongs to.
    private var attemptByNotification: [String: String] = [:]
    /// Answers found before this are old news.
    private let started: Date

    init(source: any SendSource, poster: any NewMailPoster, started: Date = Date()) {
        self.source = source
        self.poster = poster
        self.started = started
    }

    deinit { loop?.cancel() }

    /// Look now and every minute. The clock runs on while the Mac sleeps,
    /// so a time missed asleep is noticed soon after it wakes.
    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.check()
                try? await Task.sleep(for: .seconds(60), tolerance: .seconds(20))
            }
        }
    }

    /// Stop, and wait for a read under way: the archive is about to close.
    func stop() async {
        let running = loop
        loop = nil
        running?.cancel()
        await running?.value
    }

    /// Announce each piece of news once. A failed read is tried again with
    /// the next look.
    func check() async {
        guard let box = try? await source.outBox() else { return }
        let notifications = (box.live + box.history).compactMap { notification(for: $0) }
        let current = Set(notifications.map(\.identifier))
        for identifier in announced.subtracting(current).sorted() {
            announced.remove(identifier)
            attemptByNotification.removeValue(forKey: identifier)
            await poster.withdraw(identifier: identifier)
        }
        for notification in notifications where !announced.contains(notification.identifier) {
            guard await poster.requestAuthorization(), !Task.isCancelled else { return }
            announced.insert(notification.identifier)
            if let attempt = notification.userInfo[Self.outBoxKey] {
                attemptByNotification[notification.identifier] = attempt
            }
            await poster.post(notification)
        }
    }

    /// A tap opened the Out Box: withdraw every entry for that attempt,
    /// but keep the condition announced so the next poll does not show
    /// the same banner again.
    func withdraw(attemptId: String) async {
        for identifier in attemptByNotification
            .filter({ $0.value == attemptId })
            .map(\.key)
            .sorted()
        {
            attemptByNotification.removeValue(forKey: identifier)
            await poster.withdraw(identifier: identifier)
        }
    }

    /// Without the subject: previews may be off (spec/10).
    private func notification(for row: OutBoxRow) -> NewMailNotification? {
        if row.missed {
            return Self.notification(
                "missed-send.\(row.attemptId)", row, title: "A scheduled message wasn't sent",
                body: "Sweetbriar wasn't open at \(Self.formatted(row.sendAtMs)). "
                    + "Send or cancel it in the Out Box.")
        }
        if row.unanswered {
            // Each time asked for is news of its own.
            return Self.notification(
                "no-reply.\(row.attemptId).\(row.remindAtMs ?? 0)", row, title: "Nobody has replied",
                body: "You asked to be reminded of a message you sent on "
                    + "\(Self.formatted(row.sendRequestedAtMs ?? row.createdAtMs)).")
        }
        if row.state == .cancelled, let answeredAtMs = row.answeredAtMs,
            Double(answeredAtMs) / 1000 >= started.timeIntervalSince1970
        {
            return Self.notification(
                "answered-send.\(row.attemptId)", row, title: "A scheduled message was cancelled",
                body: "Someone replied first. The message scheduled for "
                    + "\(Self.formatted(row.sendAtMs)) is back in Drafts.")
        }
        return nil
    }

    private static func notification(
        _ identifier: String, _ row: OutBoxRow, title: String, body: String
    ) -> NewMailNotification {
        NewMailNotification(
            identifier: identifier, threadIdentifier: "out-box", title: title, subtitle: nil,
            body: body, userInfo: [outBoxKey: row.attemptId])
    }

    private static func formatted(_ milliseconds: Int64?) -> String {
        SendLater.formatted(Date(timeIntervalSince1970: TimeInterval(milliseconds ?? 0) / 1000))
    }
}
