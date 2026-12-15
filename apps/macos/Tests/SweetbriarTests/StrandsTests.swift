// Strands (spec/08 "Message list": Separate Accounts): the lanes' room,
// geometry, motion and words; one real list's lanes; and the window's
// room for them in the reader and its choice.

#if canImport(Sweetbriar)
@testable import Sweetbriar
#endif
#if canImport(AppKit)
import AppKit
import Carbon.HIToolbox
import SweetbriarBridge
import SwiftUI
import Testing

@Suite struct StrandsTests {
    @Test func lanesNeedRoomForTwoToFourAccounts() {
        #expect(Strands.room(accounts: 1, listWidth: 900, readerSpare: 500) == .unavailable(.tooFewAccounts))
        #expect(Strands.room(accounts: 5, listWidth: 2000, readerSpare: 0) == .unavailable(.tooManyAccounts(5)))
        #expect(Strands.room(accounts: 3, listWidth: 660, readerSpare: 0) == .fits)
        #expect(Strands.room(accounts: 3, listWidth: 600.5, readerSpare: 100) == .borrow(60))
        #expect(Strands.room(accounts: 3, listWidth: 500, readerSpare: 100) == .unavailable(.tooNarrow(accounts: 3)))
        #expect(Strands.fits(accounts: 2, width: 440))
        #expect(!Strands.fits(accounts: 2, width: 439))
        #expect(!Strands.fits(accounts: 5, width: 5_000))
        #expect(Strands.help(.tooNarrow(accounts: 3)) == "Make the window wider to separate 3 accounts.")
    }

    @Test func lanesShareTheWidthInWholePoints() {
        let lanes = Strands.lanes(count: 3, across: Strands.Span(x: 2, width: 700))
        #expect(
            lanes == [
                Strands.Span(x: 2, width: 233), Strands.Span(x: 235, width: 233), Strands.Span(x: 468, width: 234),
            ])
        #expect(Strands.lanes(count: 0, across: Strands.Span(x: 0, width: 100)).isEmpty)
        // The spine runs under the rows' rail marker.
        #expect(Strands.spineX(lane: lanes[1]) == 238)
    }

    @Test func aSlideStaggersOutwardFromWhereItStarts() {
        let slide = Strands.Motion.slide(from: .still(0), to: 1, start: 10, origin: 5)
        #expect(slide.progress(ofRow: 5, at: 10) == 0)
        #expect(abs(slide.progress(ofRow: 5, at: 10 + Strands.Timing.slide / 2) - 0.5) < 0.001)
        // A row further out begins 12 ms after its neighbor.
        #expect(slide.progress(ofRow: 6, at: 10.011) == 0)
        #expect(slide.progress(ofRow: 4, at: 10.1) < slide.progress(ofRow: 5, at: 10.1))
        #expect(slide.progress(ofRow: 7, at: 10.1) < slide.progress(ofRow: 6, at: 10.1))
        // Rows scrolled in from far away wait no longer than the reach.
        #expect(slide.progress(ofRow: 500, at: 10.2) == slide.progress(ofRow: 5 + Strands.staggerReach, at: 10.2))
        let end = 10 + Strands.Timing.slide + Strands.Timing.stagger * Double(Strands.staggerReach)
        #expect(slide.settled(at: end - 0.001) == slide)
        #expect(slide.settled(at: end) == .still(1))
        #expect(slide.overall(at: 10 + Strands.Timing.slide) == 1)
        #expect(slide.resting == 1)
    }

    @Test func aSlideTakesOverFromWhereTheRowsWere() {
        let out = Strands.Motion.slide(from: .still(0), to: 1, start: 0, origin: 0)
        let back = Strands.Motion.slide(from: out, to: 0, start: 0.12, origin: 0)
        #expect(abs(back.progress(ofRow: 0, at: 0.12) - out.progress(ofRow: 0, at: 0.12)) < 0.0001)
        #expect(back.progress(ofRow: 0, at: 0.12 + Strands.Timing.slide) == 0)
        #expect(back.resting == 0)
    }

    @Test func aPinchLeadsWithTheRowsUnderTheFingers() {
        let out = Strands.Motion.pinch(way: 0.4, to: 1, origin: 10)
        #expect(out.progress(ofRow: 10, at: 0) > out.progress(ofRow: 16, at: 0))
        #expect(out.progress(ofRow: 16, at: 0) > out.progress(ofRow: 40, at: 0))
        #expect(Strands.Motion.pinch(way: 1, to: 1, origin: 10).progress(ofRow: 40, at: 0) == 1)
        #expect(out.resting == 0)
        // Joining, the nearest rows leave their lanes first.
        let back = Strands.Motion.pinch(way: 0.4, to: 0, origin: 10)
        #expect(back.progress(ofRow: 10, at: 0) < back.progress(ofRow: 40, at: 0))
        #expect(back.resting == 1)
        #expect(abs(back.overall(at: 0) - 0.6) < 0.0001)
        #expect(Strands.pinchWay(magnification: 0.25, separating: true) == 0.5)
        #expect(Strands.pinchWay(magnification: 0.25, separating: false) == 0)
        #expect(Strands.pinchWay(magnification: -1, separating: false) == 1)
    }

    @Test func aSlideStartsUnderThePointerElseTheSelectionElseTheMiddle() {
        #expect(Strands.origin(pointer: 7, selected: [3], visible: 0..<20) == 7)
        #expect(Strands.origin(pointer: nil, selected: [3], visible: 0..<20) == 3)
        #expect(Strands.origin(pointer: 30, selected: [40], visible: 0..<20) == 10)
        // The first selected row on screen, not the first selected.
        #expect(Strands.origin(pointer: nil, selected: [0, 100, 110], visible: 95..<125) == 100)
        #expect(Strands.origin(pointer: nil, selected: [0, 200], visible: 95..<125) == 110)
    }

    @Test func leftAndRightFindTheNearestInTimeInTheNextLaneThatHasOne() {
        // (lane, date) per rank.
        let rows: [(lane: Int, date: Int64)] = [(0, 200), (1, 150), (0, 100), (2, 98), (1, 95), (0, 90)]
        let lookup: (Int) -> (lane: Int, date: Int64)? = { rows.indices.contains($0) ? rows[$0] : nil }
        // From rank 2, the lane to the right has rank 1 just above and
        // rank 4 two below; rank 4 is nearer in time.
        #expect(Strands.neighbor(of: 2, step: 1, lanes: 3, loaded: [0..<rows.count], lookup: lookup) == 4)
        #expect(Strands.neighbor(of: 4, step: -1, lanes: 3, loaded: [0..<rows.count], lookup: lookup) == 5)
        #expect(Strands.neighbor(of: 0, step: -1, lanes: 3, loaded: [0..<rows.count], lookup: lookup) == nil)
        #expect(Strands.neighbor(of: 3, step: 1, lanes: 3, loaded: [0..<rows.count], lookup: lookup) == nil)
        // A lane with none is skipped.
        let gappy: [(lane: Int, date: Int64)] = [(0, 50), (2, 40)]
        #expect(Strands.neighbor(of: 0, step: 1, lanes: 3, loaded: [0..<2], lookup: { gappy.indices.contains($0) ? gappy[$0] : nil }) == 1)
    }

    /// Left and Right reach every row the list has loaded, however far:
    /// a lane can be sparse.
    @Test func leftAndRightReachEveryLoadedRow() {
        // Home's row 0 is loaded; rows 600 to 1,299 are Work's, newest
        // first; the rest of the 2,000 aren't loaded.
        let lookup: (Int) -> (lane: Int, date: Int64)? = { rank in
            if rank == 0 { return (1, 3_000) }
            return (600..<1_300).contains(rank) ? (0, Int64(3_000 - rank)) : nil
        }
        let loaded = [0..<200, 600..<1_400]
        #expect(Strands.neighbor(of: 650, step: 1, lanes: 2, loaded: loaded, lookup: lookup) == 0)
        #expect(Strands.neighbor(of: 0, step: -1, lanes: 2, loaded: loaded, lookup: lookup) == 600)
    }

    /// Left and Right walk only the loaded rows, however long the list:
    /// spec/08's 50 ms for selection feedback holds over 500k rows.
    @Test func leftAndRightWalkOnlyTheLoadedRows() {
        var looked = 0
        // Of a million rows two pages are loaded: Home's 0 to 199 and
        // Work's 600,000 to 600,199. Club's lane has none.
        let lookup: (Int) -> (lane: Int, date: Int64)? = { rank in
            looked += 1
            if rank < 200 { return (1, Int64(2_000_000 - rank)) }
            return (600_000..<600_200).contains(rank) ? (0, Int64(2_000_000 - rank)) : nil
        }
        let loaded = [0..<200, 600_000..<600_200]
        #expect(Strands.neighbor(of: 600_050, step: 1, lanes: 3, loaded: loaded, lookup: lookup) == 199)
        #expect(looked < 1_000)
    }

    @Test func voiceOverHearsTheLanesByName() {
        #expect(Strands.separated(["Work", "Personal", "Club"]) == "Separated into 3 lanes: Work, Personal and Club.")
        #expect(Strands.separated(["Work", "Personal"]) == "Separated into 2 lanes: Work and Personal.")
        #expect(Strands.joined == "Accounts joined in one list.")
    }
}

/// One pixel of `view` as drawn, in 0–255 sRGB.
@MainActor
private func pixel(of view: NSView, at point: NSPoint) throws -> [Int] {
    let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: rep)
    let scale = CGFloat(rep.pixelsWide) / view.bounds.width
    let y = view.isFlipped ? point.y : view.bounds.height - point.y
    let color = try #require(rep.colorAt(x: Int(point.x * scale), y: Int(y * scale))?.usingColorSpace(.sRGB))
    return [color.redComponent, color.greenComponent, color.blueComponent].map { Int(($0 * 255).rounded()) }
}

/// Twelve Unified Inbox rows across three accounts, newest first.
private actor MixedRowsSource: ListWindowSource, WindowEventSource {
    static let accounts = ["work", "home", "work", "club", "work", "home", "home", "work", "club", "work", "home", "work"]

    private func page() -> ListWindow {
        let rows = Self.accounts.enumerated().map { rank, account in
            ListRow(
                occurrenceId: Int64(100 + rank), messageId: Int64(100 + rank), accountId: account, mailboxId: 1,
                sortDate: 1_000_000 - Int64(rank) * 60_000, sender: "Sender \(rank)", subject: "Subject",
                snippet: "Snippet", unread: false, flagged: false, hasAttachments: false, tags: [])
        }
        return ListWindow(
            windowId: 1, generation: 1, rows: rows, before: nil, after: nil, hasMoreAfter: false,
            hasMoreBefore: false, total: .exact(n: UInt64(rows.count)), search: nil)
    }

    func openWindow(spec: WindowSpec, anchor: SweetbriarBridge.Anchor, limit: UInt32) async throws -> ListWindow {
        page()
    }

    func readWindow(
        id: UInt64, generation: UInt64, anchor: SweetbriarBridge.Anchor, limit: UInt32
    ) async throws -> ListWindow { page() }

    func windowIDs(id: UInt64) async throws -> WindowIDs {
        WindowIDs(generation: 1, ids: Self.accounts.indices.map { Int64(100 + $0) })
    }

    func closeWindow(id: UInt64) async {}

    func windowEvents(id: UInt64) async throws -> any WindowEventSource { self }

    func next() async throws -> WindowEvent {
        try await Task.sleep(for: .seconds(3600))
        throw CancellationError()
    }
}

private struct ImmediateClock: FrameClock {
    func nextFrame() async { try? await Task.sleep(for: .milliseconds(1)) }
}

/// The lanes' clock, moved by hand.
@MainActor
private final class HandClock {
    var time: CFTimeInterval = 100
}

@MainActor
private final class LanesRecorder: ListLanesDelegate {
    var room = true
    var roomAsked = 0
    var wanted: [Bool] = []
    var joined = 0
    var opened: [String] = []
    func lanesNeedRoom(_ lanes: ListLanes) -> Bool {
        roomAsked += 1
        return room
    }
    func lanes(_ lanes: ListLanes, wanted: Bool) { self.wanted.append(wanted) }
    func lanesDidJoin(_ lanes: ListLanes) { joined += 1 }
    func lanes(_ lanes: ListLanes, openInboxOf accountId: String) { opened.append(accountId) }
}

@MainActor
@Suite("Separate Accounts on a list", .serialized)
struct ListLanesTests {
    private let accounts = [
        Strands.Account(id: "work", name: "Work"), Strands.Account(id: "home", name: "Home"),
        Strands.Account(id: "club", name: "Club"),
    ]

    @Test func eachRowSitsInItsAccountsLaneUnderItsChip() async throws {
        try await withLanes { list, table, _, _ in
            let lanes = list.lanes
            #expect(lanes.isSeparated)
            let header = try #require(list.subviews.compactMap { $0 as? StrandsHeaderView }.first)
            #expect(!header.isHidden)
            #expect(header.frame.height == Strands.headerHeight)
            #expect(header.chipAccounts == ["work", "home", "club"])
            #expect(table.spines.count == 3)
            #expect(table.spineOpacity > 0)

            let base = table.baseFrameOfCell(row: 0)
            let spans = Strands.lanes(count: 3, across: Strands.Span(x: base.minX, width: base.width))
            for row in 0..<table.numberOfRows {
                let lane = try #require(accounts.firstIndex { $0.id == MixedRowsSource.accounts[row] })
                let frame = table.frameOfCell(atColumn: 0, row: row)
                #expect(frame.minX == spans[lane].x && frame.width == spans[lane].width, "row \(row)")
                guard let rowView = table.rowView(atRow: row, makeIfNecessary: false) as? HoverRowView else {
                    continue
                }
                #expect(rowView.lane?.width == spans[lane].width)
                let cell = try #require(rowView.view(atColumn: 0) as? MessageRowCellView)
                #expect(cell.laneProgress == 1)
                #expect(cell.frame.width == spans[lane].width)
            }
        }
    }

    /// A lane's spine runs on beside the other lanes' rows, so the lane
    /// reads as one strand.
    @Test func aLanesSpineRunsPastTheOtherLanesRows() async throws {
        try await withLanes { list, table, _, _ in
            list.appearance = NSAppearance(named: .aqua)
            let work = try #require(table.spines.first)
            // Row 1 is Home's: beside it, the Work lane holds only its spine.
            let y = table.rect(ofRow: 1).midY
            let spine = try pixel(
                of: list, at: table.convert(NSPoint(x: work.x + MessageRowMetrics.railWidth / 2, y: y), to: list))
            let paper = try pixel(of: list, at: table.convert(NSPoint(x: work.x + 60, y: y), to: list))
            #expect(zip(spine, paper).contains { abs($0 - $1) > 8 }, "\(spine) against \(paper)")
        }
    }

    /// Turning Increase Contrast on strengthens the spines at once.
    @Test func increaseContrastStrengthensTheSpinesAtOnce() async throws {
        try await withLanes { list, table, _, _ in
            list.lanes.increaseContrast = { false }
            list.lanes.place()
            #expect(table.spineOpacity == Strands.spineOpacity(increaseContrast: false))
            list.lanes.increaseContrast = { true }
            NSWorkspace.shared.notificationCenter.post(
                name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: NSWorkspace.shared)
            #expect(table.spineOpacity == Strands.spineOpacity(increaseContrast: true))
        }
    }

    @Test func joiningSlidesEveryRowBackAndSaysSo() async throws {
        try await withLanes { list, table, clock, recorder in
            let lanes = list.lanes
            #expect(lanes.request(separate: false))
            #expect(recorder.wanted == [false])
            #expect(lanes.lastAnnouncement == Strands.joined)
            clock.time += Strands.Timing.slide / 2
            lanes.step()
            #expect(lanes.motion.isMoving)
            // On its way: wider than its lane, narrower than the list.
            let whole = table.baseFrameOfCell(row: 3)
            let club = Strands.lanes(count: 3, across: Strands.Span(x: whole.minX, width: whole.width))[2]
            let moving = table.frameOfCell(atColumn: 0, row: 3)
            #expect(moving.width > club.width && moving.width < whole.width)

            clock.time += 1
            lanes.step()
            #expect(!lanes.isSeparated)
            #expect(!lanes.motion.isMoving)
            #expect(table.frameOfCell(atColumn: 0, row: 3) == table.baseFrameOfCell(row: 3))
            #expect(table.spineOpacity == 0)
            #expect(list.subviews.compactMap { $0 as? StrandsHeaderView }.first?.isHidden == true)
            #expect(recorder.joined == 1)
        }
    }

    @Test func aNarrowedListJoinsAndSeparatesAgainOnceWideEnough() async throws {
        try await withLanes { list, _, clock, _ in
            let window = try #require(list.window)
            window.setContentSize(NSSize(width: 600, height: 500))
            window.layoutIfNeeded()
            #expect(!list.lanes.isSeparated)
            #expect(list.lanes.wanted)
            clock.time += 1
            list.lanes.step()

            window.setContentSize(NSSize(width: 900, height: 500))
            window.layoutIfNeeded()
            #expect(list.lanes.isSeparated)
            #expect(list.lanes.lastAnnouncement == Strands.separated(["Work", "Home", "Club"]))
        }
    }

    @Test func reduceMotionArrivesAtOnce() async throws {
        try await withLanes { list, table, _, recorder in
            list.lanes.reduceMotion = { true }
            #expect(list.lanes.request(separate: false))
            #expect(list.lanes.motion == .still(0))
            #expect(table.frameOfCell(atColumn: 0, row: 1) == table.baseFrameOfCell(row: 1))
            #expect(recorder.joined == 1)
        }
    }

    @Test func leftAndRightChangeLanes() async throws {
        try await withLanes { list, table, _, _ in
            // Row 4 is Work's; Home's nearest rows are 1 and 5.
            table.selectRowIndexes([4], byExtendingSelection: false)
            table.keyDown(with: try arrow(kVK_RightArrow))
            #expect(table.selectedRowIndexes == [5])
            table.keyDown(with: try arrow(kVK_RightArrow))
            // Club's rows 3 and 8 are two and three rows off: 3 is nearer.
            #expect(table.selectedRowIndexes == [3])
            // Past the last lane there is nowhere to go: the row stays.
            let club = table.selectedRowIndexes
            table.keyDown(with: try arrow(kVK_RightArrow))
            #expect(table.selectedRowIndexes == club)
            table.keyDown(with: try arrow(kVK_LeftArrow))
            #expect(MixedRowsSource.accounts[try #require(table.selectedRowIndexes.first)] == "home")
            #expect(list.selectedIDs.count == 1)
        }
    }

    @Test func onlyARowsOwnLaneTakesItsClicks() async throws {
        try await withLanes { list, table, _, _ in
            table.selectRowIndexes([0], byExtendingSelection: false)
            list.contextActions = { _ in
                [MessageContextAction(title: "Archive", identifier: MainMenuBuilder.ItemID.archive, enabled: true) {}]
            }
            // Row 0 is Work's, in the first lane; the third lane is Club's.
            let row = table.rect(ofRow: 0)
            let beside = NSPoint(x: row.maxX - 20, y: row.midY)
            let inLane = NSPoint(x: table.frameOfCell(atColumn: 0, row: 0).midX, y: row.midY)
            #expect(table.menu(for: try click(.rightMouseDown, at: beside, in: table)) == nil)
            #expect(table.menu(for: try click(.rightMouseDown, at: inLane, in: table)) != nil)
            // No swipes in lanes.
            #expect(list.tableView(table, rowActionsForRow: 0, edge: .trailing).isEmpty)

            table.mouseDown(with: try click(.leftMouseDown, at: beside, in: table))
            #expect(table.selectedRowIndexes.isEmpty)
            #expect(list.selectedIDs.isEmpty)
        }
    }

    @Test func aPinchSeparatesPastAThirdOfTheWayAndSpringsBackShortOfIt() async throws {
        try await withLanes(wanted: false) { list, table, clock, recorder in
            let lanes = list.lanes
            #expect(!lanes.isSeparated)
            let point = NSPoint(x: 100, y: table.rect(ofRow: 2).midY)

            // Short of 35%: back to one list, nothing said.
            #expect(lanes.pinch(.began, magnification: 0, at: point))
            #expect(lanes.pinch(.changed, magnification: 0.1, at: point))
            #expect(lanes.motion == .pinch(way: 0.2, to: 1, origin: 2))
            #expect(table.frameOfCell(atColumn: 0, row: 2).width < table.baseFrameOfCell(row: 2).width)
            #expect(lanes.pinch(.ended, magnification: 0, at: point))
            clock.time += 1
            lanes.step()
            #expect(!lanes.isSeparated)
            #expect(lanes.lastAnnouncement == nil)
            #expect(recorder.wanted.isEmpty)
            #expect(recorder.joined == 1)

            // Past it: the lanes stay, and the choice is kept.
            #expect(lanes.pinch(.began, magnification: 0, at: point))
            #expect(lanes.pinch(.changed, magnification: 0.2, at: point))
            #expect(lanes.pinch(.ended, magnification: 0, at: point))
            clock.time += 1
            lanes.step()
            #expect(lanes.isSeparated)
            #expect(recorder.wanted == [true])
            #expect(lanes.lastAnnouncement == Strands.separated(["Work", "Home", "Club"]))
        }
    }

    /// Which way a pinch goes waits for the fingers: a pinch in over
    /// one list asks for no room and leaves everything where it is, with
    /// no slide back to where the rows already are.
    @Test func aPinchInOverOneListAsksForNothing() async throws {
        try await withLanes(wanted: false) { list, table, _, recorder in
            let point = NSPoint(x: 100, y: table.rect(ofRow: 2).midY)
            #expect(list.lanes.pinch(.began, magnification: 0, at: point))
            #expect(list.lanes.pinch(.changed, magnification: -0.2, at: point))
            #expect(list.lanes.pinch(.ended, magnification: 0, at: point))
            #expect(list.lanes.motion == .still(0))
            #expect(!list.lanes.isActive)
            #expect(recorder.roomAsked == 0)
            #expect(recorder.wanted.isEmpty)
        }
    }

    /// A pinch let go before the fingers moved settles at once.
    @Test func aPinchThatNeverMovedSettlesAtOnce() async throws {
        try await withLanes { list, _, _, recorder in
            #expect(list.lanes.pinch(.began, magnification: 0, at: .zero))
            #expect(list.lanes.pinch(.ended, magnification: 0, at: .zero))
            #expect(list.lanes.motion == .still(1))
            #expect(recorder.joined == 0)
        }
    }

    @Test func aPinchWithNoRoomBeeps() async throws {
        try await withLanes(wanted: false) { list, _, _, recorder in
            recorder.room = false
            #expect(list.lanes.pinch(.began, magnification: 0, at: .zero))
            // The first move toward lanes asks for room, and there is none.
            #expect(recorder.roomAsked == 0)
            #expect(list.lanes.pinch(.changed, magnification: 0.4, at: .zero))
            #expect(recorder.roomAsked == 1)
            #expect(!list.lanes.isActive)
            #expect(!list.lanes.pinch(.changed, magnification: 0.1, at: .zero))
            #expect(!list.lanes.request(separate: true))
        }
    }

    /// A pinch refused room after its fingers first went in leaves the
    /// list at rest, its swipes back on.
    @Test func aPinchRefusedAfterAnInwardStartLeavesTheListAtRest() async throws {
        try await withLanes(wanted: false) { list, _, _, recorder in
            recorder.room = false
            #expect(list.lanes.pinch(.began, magnification: 0, at: .zero))
            #expect(list.lanes.pinch(.changed, magnification: -0.05, at: .zero))
            #expect(list.lanes.pinch(.changed, magnification: 0.1, at: .zero))
            #expect(recorder.roomAsked == 1)
            #expect(list.lanes.motion == .still(0))
            #expect(!list.lanes.isActive)
        }
    }

    /// A pinch refused room mid-slide leaves the rows where the slide was
    /// taking them, not halfway.
    @Test func aPinchRefusedMidSlideSettlesTheRows() async throws {
        try await withLanes { list, table, clock, recorder in
            #expect(list.lanes.request(separate: false))
            clock.time += 0.1
            list.lanes.step()
            let rowView = try #require(table.rowView(atRow: 0, makeIfNecessary: false))
            let cell = try #require(rowView.view(atColumn: 0) as? MessageRowCellView)
            let whole = rowView.convert(table.baseFrameOfCell(row: 0), from: table)
            #expect(cell.frame != whole)
            recorder.room = false
            #expect(list.lanes.pinch(.began, magnification: 0, at: .zero))
            #expect(list.lanes.pinch(.changed, magnification: 0.1, at: .zero))
            #expect(recorder.roomAsked == 1)
            #expect(cell.frame == whole)
        }
    }

    /// A pinch refused room as the lanes join finishes the join: every
    /// row answers the pointer over the whole row again, and the window
    /// hears that the lanes joined.
    @Test func aPinchRefusedAsLanesJoinFinishesTheJoin() async throws {
        try await withLanes { list, table, clock, recorder in
            table.enumerateAvailableRowViews { rowView, _ in rowView.updateTrackingAreas() }
            #expect(list.lanes.request(separate: false))
            // The row the join began from has arrived; the others haven't.
            clock.time += Strands.Timing.slide + 0.005
            list.lanes.step()
            #expect(list.lanes.motion.isMoving)
            recorder.room = false
            #expect(list.lanes.pinch(.began, magnification: 0, at: .zero))
            #expect(list.lanes.pinch(.changed, magnification: 0.1, at: .zero))
            #expect(recorder.joined == 1)
            var lanesLeft: [Int] = []
            table.enumerateAvailableRowViews { rowView, row in
                if rowView.trackingAreas.filter({ $0.owner === rowView }).map(\.rect) != [rowView.bounds] {
                    lanesLeft.append(row)
                }
            }
            #expect(lanesLeft.isEmpty)
        }
    }

    /// A pinch that took every row the whole way lands at once, out and
    /// back in, and a join gives back the width at once.
    @Test func aPinchTheWholeWayLandsAtOnce() async throws {
        try await withLanes(wanted: false) { list, _, _, recorder in
            #expect(list.lanes.pinch(.began, magnification: 0, at: .zero))
            #expect(list.lanes.pinch(.changed, magnification: 0.6, at: .zero))
            #expect(list.lanes.pinch(.ended, magnification: 0, at: .zero))
            #expect(list.lanes.motion == .still(1))
            #expect(recorder.wanted == [true])

            #expect(list.lanes.pinch(.began, magnification: 0, at: .zero))
            #expect(list.lanes.pinch(.changed, magnification: -0.6, at: .zero))
            #expect(list.lanes.pinch(.ended, magnification: 0, at: .zero))
            #expect(list.lanes.motion == .still(0))
            #expect(recorder.joined == 1)
        }
    }

    /// A row that takes its lane at rest, as when its page lands,
    /// answers the pointer over that lane at once.
    @Test func aRowTakingItsLaneAtRestMovesItsHover() async throws {
        try await withLanes { list, table, _, _ in
            let rowView = try #require(table.rowView(atRow: 0, makeIfNecessary: false) as? HoverRowView)
            // As a placeholder it had no lane, so AppKit gave it the row.
            rowView.lane = nil
            rowView.updateTrackingAreas()
            list.lanes.place(rowView, row: 0)
            let lane = try #require(rowView.lane)
            let hover = rowView.trackingAreas.filter { $0.owner === rowView }.map(\.rect)
            #expect(hover == [NSRect(x: lane.x, y: 0, width: lane.width, height: rowView.bounds.height)])
        }
    }

    /// A list taken down mid-pinch springs back, and a pinch that made
    /// room gives it back.
    @Test func aListTakenDownMidPinchSpringsBack() async throws {
        try await withLanes(wanted: false) { list, table, _, recorder in
            let point = NSPoint(x: 100, y: table.rect(ofRow: 2).midY)
            #expect(list.lanes.pinch(.began, magnification: 0, at: point))
            #expect(list.lanes.pinch(.changed, magnification: 0.1, at: point))
            #expect(recorder.roomAsked == 1)
            list.window?.contentView = NSView()
            #expect(!list.lanes.isActive)
            #expect(recorder.joined == 1)
        }
    }

    @Test func aChipOpensItsAccountsInbox() async throws {
        try await withLanes { list, _, _, recorder in
            let header = try #require(list.subviews.compactMap { $0 as? StrandsHeaderView }.first)
            let chips = header.subviews.compactMap { $0 as? NSHostingView<LaneChip> }
            #expect(chips.map(\.rootView.account.id) == ["work", "home", "club"])
            // The chip over Home's lane, as its button would.
            let home = try #require(chips.first { $0.rootView.account.id == "home" })
            home.rootView.open()
            #expect(recorder.opened == ["home"])
        }
    }

    /// A list taken down while its rows slide back still joins: the
    /// reader gets back the width it lent.
    @Test func aListTakenDownMidJoinStillJoins() async throws {
        try await withLanes { list, _, _, recorder in
            #expect(list.lanes.request(separate: false))
            #expect(list.lanes.motion.isMoving)
            #expect(recorder.joined == 0)
            list.window?.contentView = NSView()
            #expect(!list.lanes.motion.isMoving)
            #expect(recorder.joined == 1)
        }
    }

    /// Lanes share the cells' width, not the list's: the cells' insets
    /// and a legacy scroller take the rest, and no lane is ever
    /// narrower than spec/08's 220 pt.
    @Test func noLaneIsNarrowerThanALanesWidth() async throws {
        try await withLanes { list, table, clock, _ in
            let window = try #require(list.window)
            let scrollView = try #require(table.enclosingScrollView)
            let least = 3 * Strands.laneWidth
            for style in [NSScroller.Style.overlay, .legacy] {
                list.lanes.scrollerStyle = { style }
                scrollView.scrollerStyle = style
                var separated = false
                for width in stride(from: least - 10, through: least + 50, by: 1) {
                    window.setContentSize(NSSize(width: width, height: 500))
                    window.layoutIfNeeded()
                    clock.time += 1
                    list.lanes.step()
                    guard list.lanes.isSeparated else { continue }
                    separated = true
                    let base = table.baseFrameOfCell(row: 0)
                    let lanes = Strands.lanes(count: 3, across: Strands.Span(x: base.minX, width: base.width))
                    #expect(lanes.allSatisfy { $0.width >= Strands.laneWidth }, "\(lanes) at \(width)")
                }
                #expect(separated)
            }
        }
    }

    /// Rows scrolled out while lanes show come back after a join over
    /// their whole width: the table makes each a fresh row view, so none
    /// still holds a lane.
    @Test func rowsScrolledBackAfterAJoinAnswerOverTheWholeRow() async throws {
        try await withLanes { list, table, clock, _ in
            let window = try #require(table.window)
            window.setContentSize(NSSize(width: 900, height: 170))
            window.layoutIfNeeded()
            table.layoutSubtreeIfNeeded()
            // Held, so no fresh row view can take one's place in memory.
            var inLanes: [NSTableRowView] = []
            table.enumerateAvailableRowViews { rowView, _ in
                if (rowView as? HoverRowView)?.lane != nil { inLanes.append(rowView) }
            }
            #expect(!inLanes.isEmpty)
            table.scrollRowToVisible(table.numberOfRows - 1)
            window.layoutIfNeeded()
            table.layoutSubtreeIfNeeded()
            #expect(table.rowView(atRow: 0, makeIfNecessary: false) == nil)

            #expect(list.lanes.request(separate: false))
            clock.time += 1
            list.lanes.step()
            table.scrollRowToVisible(0)
            window.layoutIfNeeded()
            table.layoutSubtreeIfNeeded()
            var back: [(view: NSTableRowView, lane: Strands.Span?)] = []
            table.enumerateAvailableRowViews { rowView, _ in
                back.append((rowView, (rowView as? HoverRowView)?.lane))
            }
            #expect(table.rowView(atRow: 0, makeIfNecessary: false) != nil)
            #expect(back.allSatisfy { row in !inLanes.contains { $0 === row.view } && row.lane == nil })
        }
    }

    /// The choice persists: lanes that join for want of accounts
    /// separate again once there are enough.
    @Test func lanesThatFitAgainSeparateAgain() async throws {
        try await withLanes { list, _, clock, _ in
            list.lanes.update(accounts: [accounts[0]])
            clock.time += 1
            list.lanes.step()
            #expect(!list.lanes.isSeparated)
            #expect(list.lanes.wanted)

            list.lanes.update(accounts: accounts)
            #expect(list.lanes.isSeparated)
            #expect(list.lanes.lastAnnouncement == Strands.separated(["Work", "Home", "Club"]))
        }
    }

    /// The header takes its height from the top of the rows' pane, and
    /// the first row stays in view.
    @Test func separatingKeepsTheFirstRowInView() async throws {
        try await withLanes(wanted: false) { list, table, clock, _ in
            #expect(table.visibleRect.minY == 0)
            #expect(list.lanes.request(separate: true))
            clock.time += 1
            list.lanes.step()
            #expect(list.lanes.isSeparated)
            #expect(table.visibleRect.contains(table.rect(ofRow: 0)))
        }
    }

    /// A change of scroller style before the list's first layout waits
    /// for it, so the list still opens without motion.
    @Test func aScrollerStyleChangeBeforeTheFirstLayoutWaitsForIt() {
        let model = ListWindowModel(source: MixedRowsSource(), spec: .unified(.inbox), clock: ImmediateClock())
        let list = AppKitPrototypeList(model: model, formatter: MessageRowFormatter())
        list.lanes.reduceMotion = { false }
        list.lanes.configure(accounts: accounts, wanted: true)
        NotificationCenter.default.post(name: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil)
        #expect(list.lanes.room == nil)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 500), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = list
        window.layoutIfNeeded()
        #expect(list.lanes.motion == .still(1))
        #expect(list.lanes.lastAnnouncement == nil)
    }

    /// Lanes that change in place take each row's hover with them.
    @Test func lanesChangedInPlaceMoveTheHover() async throws {
        try await withLanes { list, table, _, _ in
            // Row 0 is Work's. AppKit gave it its hover over the first of
            // three lanes.
            let rowView = try #require(table.rowView(atRow: 0, makeIfNecessary: false) as? HoverRowView)
            rowView.updateTrackingAreas()
            list.lanes.update(accounts: Array(accounts.prefix(2)))
            #expect(list.lanes.isSeparated)
            let lane = try #require(rowView.lane)
            let area = try #require(rowView.trackingAreas.first { $0.owner === rowView })
            #expect(area.rect == NSRect(x: lane.x, y: 0, width: lane.width, height: rowView.bounds.height))
        }
    }

    private func withLanes(
        wanted: Bool = true,
        _ body: @MainActor (AppKitPrototypeList, MessageTableView, HandClock, LanesRecorder) async throws -> Void
    ) async throws {
        let model = ListWindowModel(source: MixedRowsSource(), spec: .unified(.inbox), clock: ImmediateClock())
        let list = AppKitPrototypeList(model: model, formatter: MessageRowFormatter())
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 500), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let clock = HandClock()
        let recorder = LanesRecorder()
        list.lanes.now = { clock.time }
        list.lanes.reduceMotion = { false }
        list.lanes.delegate = recorder
        window.contentView = list
        try await model.open()
        let table = try #require((list.listView as? NSScrollView)?.documentView as? MessageTableView)
        table.reloadData()
        list.lanes.configure(accounts: accounts, wanted: wanted)
        window.layoutIfNeeded()
        window.makeFirstResponder(table)
        try await body(list, table, clock, recorder)
        await model.close()
    }

    private func arrow(_ key: Int) throws -> NSEvent {
        let function = key == kVK_RightArrow ? NSRightArrowFunctionKey : NSLeftArrowFunctionKey
        let text = String(UnicodeScalar(UInt16(function))!)
        return try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function], timestamp: 0,
                windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text,
                isARepeat: false, keyCode: UInt16(key)))
    }

    private func click(_ type: NSEvent.EventType, at point: NSPoint, in table: NSTableView) throws -> NSEvent {
        try #require(
            NSEvent.mouseEvent(
                with: type, location: table.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                windowNumber: table.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1,
                pressure: 1))
    }
}

/// Twenty-odd lines of sidebar: Work and Home have an Inbox, the local
/// archive doesn't.
private struct ThreeAccounts: SidebarSource {
    func accounts() async throws -> [Account] {
        [
            Account(accountId: "work", kind: .proton, displayName: "Work", state: .active, stateReason: nil, sortOrder: 0),
            Account(accountId: "home", kind: .imap, displayName: "Home", state: .active, stateReason: nil, sortOrder: 1),
            Account(accountId: "local", kind: .local, displayName: "On My Mac", state: .active, stateReason: nil, sortOrder: 2),
        ]
    }

    func mailboxes(accountId: String) async throws -> Mailboxes {
        let role: MailboxRole? = accountId == "local" ? nil : .inbox
        let id: Int64 = accountId == "work" ? 1 : accountId == "home" ? 2 : 3
        return Mailboxes(
            generation: 1,
            mailboxes: [
                Mailbox(
                    mailboxId: id, accountId: accountId, name: role == nil ? "Imported" : "Inbox", delimiter: nil,
                    role: role, kind: .folder, selectable: true, total: 1, unread: 0)
            ])
    }

    func savedViews() async throws -> [SavedView] { [] }

    func upsertSavedView(idempotencyKey: String, params: SavedViewParams) async throws -> Receipt {
        throw CoreFailure.unavailable(reason: "unused")
    }

    func deleteSavedView(idempotencyKey: String, viewId: String) async throws -> Receipt {
        throw CoreFailure.unavailable(reason: "unused")
    }
}

@MainActor
@Suite("Separate Accounts in the main window", .serialized)
struct StrandsCoordinatorTests {
    @Test func theUnifiedInboxsLanesAreItsAccountsInSidebarOrder() async throws {
        let sidebar = SidebarModel(source: ThreeAccounts())
        await sidebar.reload()
        var chosen: [String] = []
        let strands = StrandsCoordinator(defaults: try defaults(), sidebar: sidebar) { chosen.append($0) }
        #expect(strands.accounts(for: .unified(.inbox)) == [
            Strands.Account(id: "work", name: "Work"), Strands.Account(id: "home", name: "Home"),
        ])
        #expect(strands.accounts(for: .mailbox(1)).isEmpty)
        #expect(strands.accounts(for: .flagged).isEmpty)

        strands.lanes(try lanes(count: 2), openInboxOf: "home")
        #expect(chosen == [sidebar.inboxEntryID(accountId: "home")].compactMap { $0 })
    }

    @Test func separatingBorrowsTheReadersWidthAndJoiningGivesItBack() async throws {
        let (strands, split, window) = try makeWindow()
        defer { window.close() }
        let list = split.splitViewItems[1].viewController.view
        let before = list.frame.width
        let lanes = try lanes(count: 3)

        #expect(strands.lanesNeedRoom(lanes))
        // Room for the lanes and what of the list they don't get.
        #expect(lanes.chrome > 0)
        #expect(list.frame.width >= 3 * Strands.laneWidth + lanes.chrome)
        #expect(list.frame.width > before)
        strands.lanes(lanes, wanted: true)
        #expect(strands.wanted)

        strands.lanesDidJoin(lanes)
        #expect(abs(list.frame.width - before) < 1)
        // Given back once.
        strands.lanesDidJoin(lanes)
        #expect(abs(list.frame.width - before) < 1)
    }

    @Test func aDividerMovedInBetweenKeepsItsPlace() async throws {
        let (strands, split, window) = try makeWindow()
        defer { window.close() }
        let list = split.splitViewItems[1].viewController.view
        let lanes = try lanes(count: 3)
        #expect(strands.lanesNeedRoom(lanes))
        split.splitView.setPosition(list.convert(list.bounds, to: split.splitView).maxX + 20, ofDividerAt: 1)
        let moved = list.frame.width

        strands.lanesDidJoin(lanes)
        #expect(list.frame.width == moved)
    }

    @Test func theMenuSaysWhyItCantSeparate() async throws {
        let (strands, _, window) = try makeWindow()
        defer { window.close() }
        let three = try lanes(count: 3)
        #expect(strands.menuState(for: three, spec: .mailbox(1)) == (false, false, Strands.help(.otherList)))
        #expect(strands.menuState(for: three, spec: .unified(.inbox)) == (true, false, nil))
        let five = try lanes(count: 5)
        #expect(strands.menuState(for: five, spec: .unified(.inbox)) == (false, false, Strands.help(.tooManyAccounts(5))))
        let four = try lanes(count: 4)
        #expect(strands.menuState(for: four, spec: .unified(.inbox)) == (false, false, Strands.help(.tooNarrow(accounts: 4))))
    }

    @Test func theViewMenuOffersIt() throws {
        let builder = MainMenuBuilder(
            onFillSynthetic: {}, onShowPrototype: {}, onImplementationChanged: { _ in },
            onRunBenchmark: {}, onRunStoreBenchmark: {}, onRunSearchBenchmark: {},
            isBenchmarkEnabled: { false }, onShowComposerProbe: {}, onImport: {})
        let view = try #require(builder.makeMainMenu().items.first { $0.submenu?.title == "View" }?.submenu)
        let item = try #require(view.items.first { $0.title == "Separate Accounts" })
        #expect(item.identifier == MainMenuBuilder.ItemID.separateAccounts)
        #expect(item.action == #selector(ListLayoutCommands.toggleSeparateAccounts(_:)))
        #expect(item.keyEquivalent == "s")
        #expect(item.keyEquivalentModifierMask == [.option, .command])
        #expect(item.target == nil)
    }

    /// A window of sidebar 180, list 500 and reader 500, the reader
    /// giving at most 220 of them.
    private func makeWindow() throws -> (StrandsCoordinator, NSSplitViewController, NSWindow) {
        let split = NSSplitViewController()
        for minimum: CGFloat in [180, 320, 280] {
            let pane = NSViewController()
            pane.view = NSView()
            let item = NSSplitViewItem(viewController: pane)
            item.minimumThickness = minimum
            split.addSplitViewItem(item)
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1_182, height: 400), styleMask: [.titled, .resizable],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = split
        window.setContentSize(NSSize(width: 1_182, height: 400))
        split.splitView.setPosition(180, ofDividerAt: 0)
        split.splitView.setPosition(681, ofDividerAt: 1)
        window.layoutIfNeeded()
        let strands = StrandsCoordinator(
            defaults: try defaults(), sidebar: SidebarModel(source: ThreeAccounts())) { _ in }
        strands.split = split
        return (strands, split, window)
    }

    private func lanes(count: Int) throws -> ListLanes {
        let lanes = ListLanes(
            table: MessageTableView(), header: StrandsHeaderView(), rowAccount: { _ in nil }, relayout: {},
            slideOrigin: { 0 }, appearance: { nil })
        lanes.configure(
            accounts: (0..<count).map { Strands.Account(id: "account-\($0)", name: "Account \($0)") }, wanted: false)
        return lanes
    }

    /// One suite for the serialized tests, emptied before each use.
    private func defaults() throws -> UserDefaults {
        let name = "ch.lkmc.SweetbriarTests.Strands"
        let defaults = try #require(UserDefaults(suiteName: name))
        defaults.removePersistentDomain(forName: name)
        return defaults
    }
}
#endif
