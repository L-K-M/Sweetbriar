import Foundation
import SweetbriarBridge

/// Says that a scheduled message wasn't sent, because Sweetbriar wasn't
/// open in time (spec/05 step 2, spec/10 "Notifications"). The user may
/// take such a message for sent, so the Out Box alone isn't enough.
@MainActor
final class OutBoxNotifier {
    /// The `userInfo` key that leads a tap to the Out Box.
    nonisolated static let outBoxKey = "outBox"

    private let source: any SendSource
    private let poster: any NewMailPoster
    private var loop: Task<Void, Never>?
    /// The attempts already announced, for the session.
    private var announced: Set<String> = []

    init(source: any SendSource, poster: any NewMailPoster) {
        self.source = source
        self.poster = poster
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

    /// Announce each missed attempt once. A failed read is tried again
    /// with the next look.
    func check() async {
        guard let box = try? await source.outBox() else { return }
        for row in box.live where row.missed && !announced.contains(row.attemptId) {
            guard await poster.requestAuthorization(), !Task.isCancelled else { return }
            announced.insert(row.attemptId)
            await poster.post(Self.notification(for: row))
        }
    }

    /// Without the subject: previews may be off (spec/10).
    static func notification(for row: OutBoxRow) -> NewMailNotification {
        let time = Date(timeIntervalSince1970: TimeInterval(row.sendAtMs ?? 0) / 1000)
        return NewMailNotification(
            identifier: "missed-send.\(row.attemptId)", threadIdentifier: "missed-send",
            title: "A scheduled message wasn't sent", subtitle: nil,
            body: "Sweetbriar wasn't open at \(SendLater.formatted(time)). "
                + "Send or cancel it in the Out Box.",
            userInfo: [outBoxKey: row.attemptId])
    }
}
