// Message → Next Message and Previous Message (⌘↓ and ⌘↑): one row on
// from wherever the keyboard is, the reader included (spec/08 "Message
// list" Keyboard).

#if canImport(Sweetbriar)
@testable import Sweetbriar
#endif
#if canImport(AppKit)
import AppKit
import SweetbriarBridge
import Testing

private struct ImmediateClock: FrameClock {
    func nextFrame() async {}
}

/// A window of `count` messages, rank 0 first.
private actor RowsSource: ListWindowSource, WindowEventSource {
    private let count: Int

    init(count: Int) { self.count = count }

    private func row(_ rank: Int) -> ListRow {
        ListRow(
            occurrenceId: Int64(rank + 1), messageId: Int64(rank + 1), accountId: "account-1",
            mailboxId: 1, sortDate: Int64(count - rank), sender: "Sender \\(rank)",
            subject: "Subject \\(rank)", snippet: "", unread: false, flagged: false,
            hasAttachments: false, tags: [])
    }

    func openWindow(
        spec: WindowSpec, anchor: SweetbriarBridge.Anchor, limit: UInt32
    ) async throws -> ListWindow {
        ListWindow(
            windowId: 1, generation: 0, rows: (0..<count).map(row), before: nil, after: nil,
            hasMoreAfter: false, hasMoreBefore: false, total: .exact(n: UInt64(count)), search: nil)
    }

    func readWindow(
        id: UInt64, generation: UInt64, anchor: SweetbriarBridge.Anchor, limit: UInt32
    ) async throws -> ListWindow {
        try await openWindow(spec: .debugSynthetic, anchor: anchor, limit: limit)
    }

    func windowIDs(id: UInt64) async throws -> WindowIDs {
        WindowIDs(generation: 0, ids: (0..<count).map { Int64($0 + 1) })
    }

    func closeWindow(id: UInt64) async {}

    func windowEvents(id: UInt64) async throws -> any WindowEventSource { self }

    func next() async throws -> WindowEvent {
        try await Task.sleep(for: .seconds(3600))
        throw CancellationError()
    }
}

@Suite("Next Message and Previous Message")
@MainActor
struct MessageNavigationTests {
    /// A list of `count` rows in a window of its own, its index loaded.
    private func withList(
        count: Int = 5, _ body: @MainActor (AppKitPrototypeList, NSTableView) async throws -> Void
    ) async throws {
        let model = ListWindowModel(
            source: RowsSource(count: count), spec: .debugSynthetic, clock: ImmediateClock())
        let list = AppKitPrototypeList(model: model, formatter: MessageRowFormatter())
        try await model.open()
        for _ in 0..<200 where model.count != count || list.listView.subviews.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = list
        defer { window.close() }
        list.layoutSubtreeIfNeeded()
        let table = try #require((list.listView as? NSScrollView)?.documentView as? NSTableView)
        try await body(list, table)
    }

    @Test func withNothingSelectedTheyTakeTheRowAnArrowWould() async throws {
        try await withList { list, table in
            #expect(list.moveSelection(.next))
            #expect(table.selectedRow == 0)
            #expect(list.selectedIDs == [1])
        }
        try await withList { list, table in
            #expect(list.moveSelection(.previous))
            #expect(table.selectedRow == 4)
        }
    }

    @Test func oneRowOnFromTheFirstSelectedRowAndNoFurtherThanTheEnds() async throws {
        try await withList { list, table in
            #expect(list.moveSelection(.next))
            #expect(list.moveSelection(.next))
            #expect(table.selectedRow == 1)
            #expect(list.selectedIDs == [2])
            #expect(list.moveSelection(.previous))
            #expect(table.selectedRow == 0)
            #expect(list.moveSelection(.previous))
            #expect(table.selectedRow == 0)
            for _ in 0..<10 { #expect(list.moveSelection(.next)) }
            #expect(table.selectedRow == 4)
            #expect(list.selectedIDs == [5])
        }
    }

    @Test func anEmptyListMovesNothing() async throws {
        try await withList(count: 0) { list, table in
            #expect(!list.moveSelection(.next))
            #expect(!list.moveSelection(.previous))
            #expect(table.selectedRow == -1)
        }
    }
}
#endif
