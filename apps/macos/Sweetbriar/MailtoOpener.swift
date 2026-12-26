import Foundation
import Observation
import SweetbriarBridge

/// Opens `mailto:` links in compose windows (spec/08 "mailto links"). A
/// link can come before a draft can be written, as when its click launched
/// the app, or during a restore. It waits until then.
@MainActor
final class MailtoOpener {
    /// Whether a draft can be written.
    enum Admission: Equatable {
        case now
        case later
        /// Not before the user does something about the archive.
        case never(reason: String)
    }

    private let admission: @MainActor () -> Admission
    private let compose: @MainActor (MailtoLink) -> Void
    private let refuse: @MainActor (any Error) -> Void
    private var waiting = MailtoLinkQueue()
    private var isWatching = false
    private var failure: (any Error)?

    /// `admission` reads observable state only, so that a change of it
    /// opens the waiting links.
    init(
        admission: @escaping @MainActor () -> Admission,
        compose: @escaping @MainActor (MailtoLink) -> Void,
        refuse: @escaping @MainActor (any Error) -> Void
    ) {
        self.admission = admission
        self.compose = compose
        self.refuse = refuse
    }

    /// Whether the link opened or waits; a refusal says why.
    func open(_ url: URL) -> Bool {
        do {
            let link = try MailtoLink.parse(url)
            if let failure { throw failure }
            switch admission() {
            case .now:
                compose(link)
            case .later:
                guard waiting.keep(link) else {
                    throw CoreFailure.localRefusal(
                        reason: "Sweetbriar is already waiting to open "
                            + "\(MailtoLinkQueue.capacity) email links.")
                }
                watch()
            case .never(let reason):
                throw CoreFailure.unavailable(reason: reason)
            }
            return true
        } catch {
            refuse(error)
            return false
        }
    }

    /// The archive couldn't open or has closed: no link opens any more, and
    /// the waiting ones are dropped with one message.
    func fail(_ error: any Error) {
        failure = error
        if !waiting.take().isEmpty { refuse(error) }
    }

    private func watch() {
        guard !isWatching else { return }
        isWatching = true
        withObservationTracking {
            _ = admission()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.admissionChanged() }
        }
    }

    private func admissionChanged() {
        isWatching = false
        guard !waiting.pending.isEmpty else { return }
        switch admission() {
        case .now:
            for link in waiting.take() { compose(link) }
        case .later:
            watch()
        case .never(let reason):
            _ = waiting.take()
            refuse(CoreFailure.unavailable(reason: reason))
        }
    }
}
