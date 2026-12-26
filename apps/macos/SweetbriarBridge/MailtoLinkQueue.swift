// Email links that arrive before the archive is open (spec/08 "mailto
// links"): kept in the order they were opened, a few at most, until the
// session is ready or the archive turns out to be unavailable.

import Foundation

/// The waiting links. `keep` admits a link, `take` hands every kept link
/// over and empties the queue; a caller that takes them because the
/// archive can't open has dropped them.
public struct MailtoLinkQueue: Sendable, Equatable {
    /// How many links wait at most; a further link is refused, not
    /// swapped for an older one.
    public static let capacity = 5
    public private(set) var pending: [MailtoLink] = []

    public init() {}

    /// Keep `link` until the session is ready. False when the queue is
    /// full; the kept links are unchanged then.
    @discardableResult
    public mutating func keep(_ link: MailtoLink) -> Bool {
        guard pending.count < Self.capacity else { return false }
        pending.append(link)
        return true
    }

    /// Every kept link, oldest first; the queue is empty afterwards.
    public mutating func take() -> [MailtoLink] {
        let links = pending
        pending = []
        return links
    }
}
