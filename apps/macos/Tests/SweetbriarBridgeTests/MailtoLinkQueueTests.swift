// Email links that arrive before the archive is open (spec/08 "mailto
// links"): kept in order, a few at most, until the session is ready or
// the archive turns out to be unavailable.

import Foundation
import Testing

@testable import SweetbriarBridge

@Suite("mailto link queue")
struct MailtoLinkQueueTests {
    private func link(_ number: Int) -> MailtoLink {
        MailtoLink(to: ["user\(number)@example.org"])
    }

    @Test func aNewQueueIsEmpty() {
        let queue = MailtoLinkQueue()
        #expect(queue.pending.isEmpty)
        #expect(MailtoLinkQueue.capacity == 5)
    }

    @Test func linksWaitInTheOrderTheyWereOpened() {
        var queue = MailtoLinkQueue()
        for number in 1...3 {
            let kept = queue.keep(link(number))
            #expect(kept)
        }
        #expect(queue.pending == [link(1), link(2), link(3)])
        let taken = queue.take()
        #expect(taken == [link(1), link(2), link(3)])
        #expect(queue.pending.isEmpty, "taking hands every link over")
    }

    @Test func aFullQueueRefusesTheNextLinkAndKeepsTheOlderOnes() {
        var queue = MailtoLinkQueue()
        for number in 1...MailtoLinkQueue.capacity {
            let kept = queue.keep(link(number))
            #expect(kept)
        }
        let full = queue.pending
        let refused = queue.keep(link(99))
        #expect(!refused, "a further link is refused, not swapped in")
        #expect(queue.pending == full)
        let taken = queue.take()
        #expect(taken == full)
    }

    @Test func anEmptiedQueueAcceptsLinksAgain() {
        var queue = MailtoLinkQueue()
        let kept = queue.keep(link(1))
        #expect(kept)
        let dropped = queue.take()
        #expect(dropped == [link(1)], "an archive that can't open drops its links by taking them")
        #expect(queue.pending.isEmpty)
        let keptAgain = queue.keep(link(2))
        #expect(keptAgain)
        #expect(queue.pending == [link(2)])
    }

    @Test func takingAnEmptyQueueIsNothing() {
        var queue = MailtoLinkQueue()
        let taken = queue.take()
        #expect(taken.isEmpty)
        #expect(queue.pending.isEmpty)
    }
}
