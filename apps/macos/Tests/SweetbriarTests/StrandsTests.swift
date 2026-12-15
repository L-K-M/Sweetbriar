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

    @Test func aSlideStartsUnderThePointerElseTheSelectionElseTheMiddle() {
        #expect(Strands.origin(pointer: 7, selected: [3], visible: 0..<20) == 7)
        #expect(Strands.origin(pointer: nil, selected: [3], visible: 0..<20) == 3)
        #expect(Strands.origin(pointer: 30, selected: [40], visible: 0..<20) == 10)
        // The first selected row on screen, not the first selected.
        #expect(Strands.origin(pointer: nil, selected: [0, 100, 110], visible: 95..<125) == 100)
        #expect(Strands.origin(pointer: nil, selected: [0, 200], visible: 95..<125) == 110)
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
    var wanted: [Bool] = []
    var joined = 0
    var opened: [String] = []
    func lanesNeedRoom(_ lanes: ListLanes) -> Bool { room }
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

    private func click(_ type: NSEvent.EventType, at point: NSPoint, in table: NSTableView) throws -> NSEvent {
        try #require(
            NSEvent.mouseEvent(
                with: type, location: table.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                windowNumber: table.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1,
                pressure: 1))
    }
}

#endif
