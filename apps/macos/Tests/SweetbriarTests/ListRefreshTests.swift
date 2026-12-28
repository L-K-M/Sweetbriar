// What a new index redraws (spec/08 "Message list"): rows that stay
// keep their cells, and the rows being read stay where they are.

#if canImport(Sweetbriar)
@testable import Sweetbriar
#endif
#if canImport(AppKit)
import AppKit
import SweetbriarBridge
import Testing

private actor MailRows: ListWindowSource, WindowEventSource {
    private var ids: [Int64]
    private var read: Set<Int64> = []
    private var generation: UInt64 = 1

    init(ids: [Int64]) { self.ids = ids }

    func arrive(_ id: Int64) {
        ids.insert(id, at: 0)
        generation += 1
    }

    func markRead(_ id: Int64) {
        read.insert(id)
        generation += 1
    }

    private func page() -> ListWindow {
        let rows = ids.map { id in
            ListRow(
                occurrenceId: id, messageId: id, accountId: "account-1", mailboxId: 1,
                sortDate: id, sender: "Sender", subject: "Subject \(id)", snippet: "Snippet",
                unread: !read.contains(id), flagged: false, hasAttachments: false, tags: [])
        }
        return ListWindow(
            windowId: 1, generation: generation, rows: rows, before: nil, after: nil,
            hasMoreAfter: false, hasMoreBefore: false, total: .exact(n: UInt64(ids.count)),
            search: nil)
    }

    func openWindow(
        spec: WindowSpec, anchor: SweetbriarBridge.Anchor, limit: UInt32
    ) async throws -> ListWindow { page() }

    func readWindow(
        id: UInt64, generation: UInt64, anchor: SweetbriarBridge.Anchor, limit: UInt32
    ) async throws -> ListWindow { page() }

    func windowIDs(id: UInt64) async throws -> WindowIDs {
        WindowIDs(generation: generation, ids: ids)
    }

    func closeWindow(id: UInt64) async {}

    func windowEvents(id: UInt64) async throws -> any WindowEventSource { self }

    func next() async throws -> WindowEvent {
        try await Task.sleep(for: .seconds(3600))
        throw CancellationError()
    }
}

private actor SearchRows: ListWindowSource, WindowEventSource {
    private var ids: [Int64]
    private var generation: UInt64 = 1

    init(ids: [Int64]) { self.ids = ids }

    func remove(_ id: Int64) {
        ids.removeAll { $0 == id }
        generation += 1
    }

    private func row(_ id: Int64) -> ListRow {
        ListRow(
            occurrenceId: id, messageId: id, accountId: "account-1", mailboxId: 1,
            sortDate: id, sender: "Sender", subject: "Subject \(id)", snippet: "Snippet",
            unread: false, flagged: false, hasAttachments: false, tags: [])
    }

    private func page(anchor: SweetbriarBridge.Anchor, limit: UInt32) -> ListWindow {
        let selected: [ListRow]
        switch anchor {
        case .top:
            selected = ids.prefix(Int(limit)).map(row)
        case .around(let id):
            selected = ids.contains(id) ? [row(id)] : []
        case .before, .after:
            selected = []
        }
        return ListWindow(
            windowId: 1, generation: generation, rows: selected, before: nil, after: nil,
            hasMoreAfter: false, hasMoreBefore: false, total: .exact(n: UInt64(ids.count)),
            search: nil)
    }

    func openWindow(
        spec: WindowSpec, anchor: SweetbriarBridge.Anchor, limit: UInt32
    ) async throws -> ListWindow { page(anchor: anchor, limit: limit) }

    func readWindow(
        id: UInt64, generation: UInt64, anchor: SweetbriarBridge.Anchor, limit: UInt32
    ) async throws -> ListWindow { page(anchor: anchor, limit: limit) }

    func windowIDs(id: UInt64) async throws -> WindowIDs {
        WindowIDs(generation: generation, ids: ids)
    }

    func closeWindow(id: UInt64) async {}

    func windowEvents(id: UInt64) async throws -> any WindowEventSource { self }

    func next() async throws -> WindowEvent {
        try await Task.sleep(for: .seconds(3600))
        throw CancellationError()
    }
}

private struct SoonFrames: FrameClock {
    func nextFrame() async { try? await Task.sleep(for: .milliseconds(1)) }
}

@MainActor
@Suite("list refresh", .serialized)
struct ListRefreshTests {
    private static let pitch = MessageRowMetrics.pitch

    @Test func newMailAboveTheViewportDoesntMoveIt() async throws {
        try await withList { source, model, list, table in
            let clip = try #require(table.enclosingScrollView).contentView
            clip.scroll(to: NSPoint(x: 0, y: 40 * Self.pitch + 13))
            let top = clip.bounds.minY
            #expect(model.ids[40] == 60)

            await source.arrive(101)
            try await model.rebuild()

            #expect(model.ids[41] == 60)
            #expect(clip.bounds.minY == top + Self.pitch)
            #expect(table.numberOfRows == 101)
        }
    }

    @Test func newMailShowsAtTheTopOfAListLeftThere() async throws {
        try await withList { source, model, list, table in
            let clip = try #require(table.enclosingScrollView).contentView
            #expect(clip.bounds.minY == 0)

            await source.arrive(101)
            try await model.rebuild()

            #expect(clip.bounds.minY == 0)
            try await expectSubject("Subject 101", table, row: 0)
        }
    }

    @Test func rowsThatStayKeepTheirCells() async throws {
        try await withList { source, model, list, table in
            try await expectSubject("Subject 97", table, row: 3)
            let before = try #require(cell(table, 3))

            await source.arrive(101)
            try await model.rebuild()

            try await expectSubject("Subject 97", table, row: 4)
            #expect(cell(table, 4) === before)
        }
    }

    @Test func aChangedRowIsRedrawn() async throws {
        try await withList { source, model, list, table in
            try await expectSubject("Subject 98", table, row: 2)
            #expect(cell(table, 2)?.shownRow?.unread == true)

            await source.markRead(98)
            try await model.rebuild()

            let redrawn = await eventually { cell(table, 2)?.shownRow?.unread == false }
            #expect(redrawn)
            #expect(cell(table, 1)?.shownRow?.unread == true)
        }
    }

    @Test func aHiddenRowLeavesTheTableAndComesBack() async throws {
        try await withList { source, model, list, table in
            try await expectSubject("Subject 99", table, row: 1)
            table.selectRowIndexes([1], byExtendingSelection: false)

            let hidden = model.hide([99])
            #expect(table.numberOfRows == 99)
            #expect(list.selectedIDs.isEmpty)
            try await expectSubject("Subject 98", table, row: 1)

            model.restore(hidden)
            #expect(table.numberOfRows == 100)
            #expect(list.selectedIDs == [99])
            #expect(table.selectedRowIndexes == [1])
            try await expectSubject("Subject 99", table, row: 1)
        }
    }

    @Test func losingTheSelectedSearchHitReturnsToTheTop() async throws {
        let source = SearchRows(ids: (1 ... 100).reversed().map { Int64($0) })
        let spec = WindowSpec.search(
            SearchSpec(
                queryJSON: #"{"v":1,"q":{"and":[]}}"#, scope: .all, sort: .date))
        let model = ListWindowModel(source: source, spec: spec, clock: SoonFrames())
        let list = AppKitPrototypeList(
            model: model, formatter: MessageRowFormatter(), selectionLoss: .reopenAtTop)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 400),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = list
        window.layoutIfNeeded()
        try await model.open()
        let table = try #require((list.listView as? NSScrollView)?.documentView as? NSTableView)
        let clip = try #require(table.enclosingScrollView).contentView
        list.scrollToRank(80)
        try #require(await eventually { clip.bounds.minY > 0 })
        table.selectRowIndexes([80], byExtendingSelection: false)
        let selected = try #require(list.selectedIDs.first)

        await source.remove(selected)
        try await model.rebuild()

        #expect(await eventually { model.selection.isEmpty && list.selectedIDs.isEmpty })
        #expect(clip.bounds.minY == 0)
        await model.close()
    }

    private func cell(_ table: NSTableView, _ row: Int) -> MessageRowCellView? {
        table.view(atColumn: 0, row: row, makeIfNecessary: true) as? MessageRowCellView
    }

    /// Once its page has landed, the row's cell shows `subject`.
    private func expectSubject(
        _ subject: String, _ table: NSTableView, row: Int,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let landed = await eventually { cell(table, row)?.shownRow != nil }
        #expect(landed, sourceLocation: sourceLocation)
        #expect(cell(table, row)?.shownRow?.subject == subject, sourceLocation: sourceLocation)
    }

    private func eventually(_ predicate: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while !predicate() {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return true
    }

    /// A list of the messages 100 down to 1, tall enough for about seven.
    private func withList(
        _ body: @MainActor (
            MailRows, ListWindowModel, AppKitPrototypeList, NSTableView
        ) async throws -> Void
    ) async throws {
        let source = MailRows(ids: (1 ... 100).reversed().map { Int64($0) })
        let model = ListWindowModel(source: source, spec: .mailbox(1), clock: SoonFrames())
        let list = AppKitPrototypeList(model: model, formatter: MessageRowFormatter())
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 400),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = list
        window.layoutIfNeeded()
        try await model.open()
        let table = try #require((list.listView as? NSScrollView)?.documentView as? NSTableView)
        try await body(source, model, list, table)
        await model.close()
    }
}
#endif
