#if canImport(Sweetbriar)
@testable import Sweetbriar
#endif
import AppKit
import SweetbriarBridge
import Testing

/// Clearing Search restores the preceding list selection (spec/08
/// Search), wherever in the list it was; a choice made meanwhile, or a
/// message that left, gives nothing back.
@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor
struct SearchSelectionRestoreTests {
    /// Rank 250 of 300 dense, descending ids: well past the first page.
    private static let deepID: Int64 = 50
    private static let deepRank = 250

    @Test func clearingSearchReselectsADeepRowAndShowsIt() async throws {
        try await withListController(source: DenseRows(count: 300)) { controller, reported in
            try await openMailbox(controller)
            controller.model?.select([Self.deepID])
            try await search(controller)
            controller.searchModelForBenchmark.updateText("")
            try await opened(controller) { $0 == .mailbox(1) }
            #expect(controller.model?.selection == [Self.deepID])
            #expect(reported.last == [Self.deepID])
            let list = try #require(controller.list)
            #expect(list.visibleRanks.contains(Self.deepRank), "\(list.visibleRanks)")
        }
    }

    @Test func aMessageThatLeftDuringSearchIsNotReselected() async throws {
        let source = DenseRows(count: 300)
        try await withListController(source: source) { controller, _ in
            try await openMailbox(controller)
            controller.model?.select([Self.deepID])
            try await search(controller)
            await source.drop(Self.deepID)
            controller.searchModelForBenchmark.updateText("")
            try await opened(controller) { $0 == .mailbox(1) }
            #expect(controller.model?.selection.isEmpty == true)
        }
    }

    @Test func choosingAnotherListDuringSearchForgetsTheSelection() async throws {
        try await withListController(source: DenseRows(count: 300)) { controller, _ in
            try await openMailbox(controller)
            controller.model?.select([Self.deepID])
            try await search(controller)
            controller.show(.mailbox(2))
            try await opened(controller) { $0 == .mailbox(2) }
            controller.show(.mailbox(1))
            try await opened(controller) { $0 == .mailbox(1) }
            #expect(controller.model?.selection.isEmpty == true)
        }
    }

    private func openMailbox(_ controller: MessageListViewController) async throws {
        controller.show(.mailbox(1))
        try await opened(controller) { $0 == .mailbox(1) }
    }

    private func search(_ controller: MessageListViewController) async throws {
        controller.searchModelForBenchmark.updateText("subject:hello")
        try await opened(controller, isSearch)
    }

    /// Wait until the chosen list is open. `shownSpec` names a choice
    /// at once, while the list it replaces still answers as `model`;
    /// the opened stamp clears with the choice and is set again after
    /// the new list had its chance to restore the selection.
    private func opened(
        _ controller: MessageListViewController, _ isChosen: (WindowSpec?) -> Bool
    ) async throws {
        try #require(await restoreEventually {
            isChosen(controller.shownSpec) && controller.openedAtForBenchmark != nil
                && controller.model?.hasExactIndex == true
        })
    }
}

private func isSearch(_ spec: WindowSpec?) -> Bool {
    if case .search? = spec { return true }
    return false
}

@MainActor
private func restoreEventually(_ predicate: @MainActor () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(10)
    while !predicate() {
        if ContinuousClock.now >= deadline || Task.isCancelled { return false }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return true
}

/// A list controller over `source` in a window, with a real core for the
/// search field's parser; `reported` collects the selections it reports.
@MainActor
private func withListController(
    source: DenseRows,
    test: @MainActor (MessageListViewController, ReportedSelections) async throws -> Void
) async throws {
    let suite = "sb-search-restore-\(UUID().uuidString)"
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }
    let bridge = try await CoreBridge.open(
        config: CoreConfig(dataRoot: root.appendingPathComponent("data").path,
                           cacheRoot: root.appendingPathComponent("cache").path),
        snapshots: FrameBatcher<[Setting]>(clock: RestoreFrames()) { _ in })
    let appearance = SharedAppearance()
    let controller = MessageListViewController(
        bridge: bridge, sidebar: SidebarModel(source: bridge),
        appearance: appearance.model(source: bridge), listSource: source,
        clock: RestoreFrames(), latency: LatencyRecorder(defaults: defaults))
    let reported = ReportedSelections()
    controller.onSelectionChange = { reported.values.append($0) }
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300),
                          styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentViewController = controller
    let result: Result<Void, any Error>
    do {
        try await test(controller, reported)
        result = .success(())
    } catch { result = .failure(error) }
    await controller.close()
    window.close()
    await appearance.reset()
    try result.get()
}

@MainActor
private final class ReportedSelections {
    var values: [Set<Int64>] = []
    var last: Set<Int64>? { values.last }
}

private struct RestoreFrames: FrameClock {
    func nextFrame() async { try? await Task.sleep(for: .milliseconds(1)) }
}

/// `count` rows with dense ids, newest (highest) first, for any spec;
/// a search lists the first ten. A cursor is the row's rank.
private actor DenseRows: ListWindowSource, WindowEventSource {
    private var ids: [Int64]
    private var nextWindow: UInt64 = 1
    private var specs: [UInt64: WindowSpec] = [:]

    init(count: Int) { ids = (1...Int64(count)).reversed() }

    func drop(_ id: Int64) { ids.removeAll { $0 == id } }

    private func listed(_ spec: WindowSpec?) -> [Int64] {
        isSearch(spec) ? Array(ids.prefix(10)) : ids
    }

    private func page(_ listed: [Int64], from start: Int, limit: UInt32, window: UInt64) -> ListWindow {
        let lower = min(max(start, 0), listed.count)
        let upper = min(lower + Int(limit), listed.count)
        let rows = listed[lower..<upper].map { id in
            ListRow(occurrenceId: id, messageId: id, accountId: "account-1", mailboxId: 1,
                    sortDate: id, sender: "Sender \(id)", subject: "Subject \(id)", snippet: "",
                    unread: false, flagged: false, hasAttachments: false, tags: [])
        }
        return ListWindow(
            windowId: window, generation: 0, rows: rows,
            before: lower > 0 ? "\(lower)" : nil, after: upper > lower ? "\(upper - 1)" : nil,
            hasMoreAfter: upper < listed.count, hasMoreBefore: lower > 0,
            total: .exact(n: UInt64(listed.count)), search: nil)
    }

    private func start(of anchor: Anchor, in listed: [Int64], limit: UInt32) -> Int {
        switch anchor {
        case .top: return 0
        case .after(let cursor): return (Int(cursor) ?? -1) + 1
        case .before(let cursor): return (Int(cursor) ?? 0) - Int(limit)
        case .around(let id): return (listed.firstIndex(of: id) ?? 0) - Int(limit) / 2
        }
    }

    func openWindow(spec: WindowSpec, anchor: Anchor, limit: UInt32) async throws -> ListWindow {
        let window = nextWindow
        nextWindow += 1
        specs[window] = spec
        let listed = listed(spec)
        return page(listed, from: start(of: anchor, in: listed, limit: limit), limit: limit, window: window)
    }

    func readWindow(id: UInt64, generation: UInt64, anchor: Anchor, limit: UInt32) async throws -> ListWindow {
        let listed = listed(specs[id])
        return page(listed, from: start(of: anchor, in: listed, limit: limit), limit: limit, window: id)
    }

    func windowIDs(id: UInt64) async throws -> WindowIDs {
        WindowIDs(generation: 0, ids: listed(specs[id]))
    }

    func closeWindow(id: UInt64) async { specs[id] = nil }
    func windowEvents(id: UInt64) async throws -> any WindowEventSource { self }
    func next() async throws -> WindowEvent {
        try await Task.sleep(for: .seconds(3600))
        throw CancellationError()
    }
}
