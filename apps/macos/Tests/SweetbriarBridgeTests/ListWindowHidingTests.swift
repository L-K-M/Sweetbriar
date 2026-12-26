// Rows a filing command takes out of the list while it runs, and the
// refreshes a burst of changes shares (spec/08 "Keyboard filing",
// "Message list").

import Foundation
import Testing
@testable import SweetbriarBridge

private struct ImmediateClock: FrameClock {
    func nextFrame() async { try? await Task.sleep(for: .milliseconds(1)) }
}

/// A model of a mailbox holding `ids`, its exact index and first page
/// read.
@MainActor
private func openMailbox(
    _ fake: FakeListWindowSource, ids: [Int64], refreshInterval: Duration = .milliseconds(1)
) async throws -> ListWindowModel {
    _ = await fake.fill(ids: ids)
    let model = ListWindowModel(
        source: fake, spec: .mailbox(1), clock: ImmediateClock(), refreshInterval: refreshInterval)
    try await model.open()
    model.setVisible(0 ..< min(50, ids.count))
    try #require(await eventually { await model.row(at: 0) != nil })
    return model
}

private func descending(_ count: Int64) -> [Int64] {
    (1 ... count).reversed().map { $0 }
}

@MainActor
@Suite("rows hidden while they are filed")
struct ListWindowHidingTests {
    @Test(.timeLimit(.minutes(1)))
    func hiddenRowsLeaveTheListAndTheSelectionAtOnce() async throws {
        let fake = FakeListWindowSource()
        let model = try await openMailbox(fake, ids: descending(1_000))
        model.select([999, 998, 500])
        #expect(model.wholeWindow != nil)
        let indexReads = await fake.indexReads.count

        _ = model.hide([999, 998])

        #expect(model.count == 998)
        #expect(Array(model.ids.prefix(3)) == [1_000, 997, 996])
        #expect(model.row(at: 1)?.occurrenceId == 997)
        #expect(model.index(of: 997) == 1)
        #expect(model.index(of: 998) == nil)
        #expect(model.selection == [500])
        // The token names the window's rows, which still hold these.
        #expect(model.wholeWindow == nil)
        #expect(await fake.indexReads.count == indexReads)
        await model.close()
    }

    /// Pages count in the core's ranks, the list in the shown ones.
    @Test(.timeLimit(.minutes(1)))
    func pagesFollowTheRowsHiddenAboveThem() async throws {
        let fake = FakeListWindowSource()
        let model = try await openMailbox(fake, ids: descending(1_000))
        // Five of page 0's rows and the first of page 1's.
        _ = model.hide([1_000, 990, 980, 802, 801, 800])

        #expect(model.rows(inPage: 0) == 0 ..< 195)
        #expect(model.rows(inPage: 1) == 195 ..< 394)
        #expect(model.rows(inPage: 4) == 794 ..< 994)

        model.setVisible(190 ..< 400)
        try #require(await eventually {
            await MainActor.run { (190 ..< 400).allSatisfy { model.row(at: $0) != nil } }
        })
        for rank in 190 ..< 400 {
            #expect(model.row(at: rank)?.occurrenceId == model.ids[rank])
        }
        #expect(model.page(containing: 195).index == 1)
        #expect(model.page(containing: 194).index == 0)
        await model.close()
    }

    /// What is filed next is what the list shows, not what the core
    /// still lists at that rank.
    @Test(.timeLimit(.minutes(1)))
    func filingBelowHiddenRowsNamesTheShownOnes() async throws {
        let fake = FakeListWindowSource()
        let model = try await openMailbox(fake, ids: descending(300))
        _ = model.hide([300, 299])

        let selection = try await model.filingSelection(of: [298, 297])

        #expect(selection.parts.count == 1)
        guard case .occurrenceIds(let ids) = selection.parts[0].selection else {
            Issue.record("expected ids")
            return
        }
        #expect(Set(ids) == [298, 297])
        await #expect(throws: FilingRefusal.self) {
            try await model.filingSelection(of: [300])
        }
        await model.close()
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func aRefusalPutsTheRowsBack(selectsAnother: Bool) async throws {
        let fake = FakeListWindowSource()
        let model = try await openMailbox(fake, ids: descending(300))
        model.select([299, 298])
        let hidden = model.hide([299, 298])
        if selectsAnother { model.select([297]) }

        model.restore(hidden)

        #expect(model.ids == descending(300))
        #expect(model.row(at: 1)?.occurrenceId == 299)
        #expect(model.selection == (selectsAnother ? [297] : [299, 298]))
        #expect(model.wholeWindow != nil)
        await model.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func filedRowsStayOutUntilTheIndexAgrees() async throws {
        let fake = FakeListWindowSource()
        let model = try await openMailbox(fake, ids: descending(300))
        let hidden = model.hide([299])

        // An index from before the command still lists the row.
        let gate = ThrowingGate()
        await fake.gateNextIndexRead(gate)
        let before = await fake.fill(ids: descending(300))
        await fake.emit(.invalidated(generation: before))
        try #require(await eventually { await fake.indexReads.count == 2 })
        let after = await fake.fill(ids: descending(300).filter { $0 != 299 })
        var counts: Set<Int> = []
        model.onIndexChanged = { [weak model] in counts.insert(model?.count ?? -1) }
        model.settle(hidden)
        await gate.open()

        try #require(await eventually { await model.generation == after })
        #expect(model.count == 299)
        #expect(counts == [299])
        #expect(model.wholeWindow != nil)
        await model.close()
    }

    /// All Mail keeps an archived message: the core's word is final.
    @Test(.timeLimit(.minutes(1)))
    func aRowTheCoreStillListsReturns() async throws {
        let fake = FakeListWindowSource()
        let model = try await openMailbox(fake, ids: descending(300))
        let hidden = model.hide([299])

        model.settle(hidden)

        try #require(await eventually { await model.count == 300 })
        #expect(model.ids == descending(300))
        await model.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func aFailedRefreshShowsWhatTheListHad() async throws {
        let fake = FakeListWindowSource()
        let model = try await openMailbox(fake, ids: descending(300))
        let hidden = model.hide([299])
        await fake.failNextIndexRead(CoreFailure.notFound(what: "window"))

        model.settle(hidden)

        try #require(await eventually { await model.count == 300 })
        await model.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func eachCommandEndsItsOwnRows() async throws {
        let fake = FakeListWindowSource()
        let model = try await openMailbox(fake, ids: descending(300))
        let first = model.hide([299, 298])
        let second = model.hide([298, 297])
        #expect(model.count == 297)

        model.restore(second)
        #expect(Array(model.ids.prefix(2)) == [300, 297])
        model.restore(first)
        #expect(model.count == 300)
        model.restore(first)
        #expect(model.count == 300)
        await model.close()
    }
}

@MainActor
@Suite("refreshes for changes from elsewhere")
struct ListRefreshPacingTests {
    /// The first change is read at once and the rest of the burst once.
    @Test(.timeLimit(.minutes(1)))
    func aBurstOfChangesSharesARefresh() async throws {
        let fake = FakeListWindowSource()
        let model = try await openMailbox(
            fake, ids: descending(300), refreshInterval: .seconds(1))
        // Opening counted as a fetch: let the interval after it pass.
        try await Task.sleep(for: .milliseconds(1_100))
        let opened = await fake.indexReads.count

        var newest: UInt64 = 0
        for count in 301 ... 320 {
            newest = await fake.fill(count)
            await fake.emit(.invalidated(generation: newest))
        }
        let last = newest

        try #require(await eventually { await model.generation == last })
        #expect(model.count == 320)
        #expect(await fake.indexReads.count <= opened + 2)
        await model.close()
    }

    /// A read that fails waits for the next change; it isn't repeated
    /// for the one that asked for it.
    @Test(.timeLimit(.minutes(1)))
    func aFailedRefreshIsntRepeated() async throws {
        let fake = FakeListWindowSource()
        let model = try await openMailbox(fake, ids: descending(300))
        let opened = await fake.indexReads.count
        await fake.failNextIndexRead(CoreFailure.notFound(what: "window"))

        let changed = await fake.fill(301)
        await fake.emit(.invalidated(generation: changed))
        try #require(await eventually { await fake.indexReads.count == opened + 1 })
        try await Task.sleep(for: .milliseconds(100))
        #expect(await fake.indexReads.count == opened + 1)

        let next = await fake.fill(302)
        await fake.emit(.invalidated(generation: next))
        try #require(await eventually { await model.generation == next })
        await model.close()
    }

    /// A list that was hidden catches up when it shows again.
    @Test(.timeLimit(.minutes(1)))
    func aChangeWhilePausedIsReadOnResuming() async throws {
        let fake = FakeListWindowSource()
        let model = try await openMailbox(fake, ids: descending(300))
        let opened = await fake.indexReads.count
        model.setPaused(true)

        let changed = await fake.fill(301)
        await fake.emit(.invalidated(generation: changed))
        try await Task.sleep(for: .milliseconds(100))
        #expect(await fake.indexReads.count == opened)

        model.setPaused(false)
        try #require(await eventually { await model.generation == changed })
        #expect(model.count == 301)
        await model.close()
    }
}
