#if canImport(Sweetbriar)
@testable import Sweetbriar
#endif
import AppKit
import SweetbriarBridge
import Testing

/// A list that couldn't open offers Try Again, and it reopens the list
/// (spec/08: a failure is a state, not a dead end).
@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor
struct ListOpenRetryTests {
    @Test func tryAgainReopensAListThatFailedToOpen() async throws {
        let source = FlakyRows(failures: 1)
        try await withListController(source: source) { controller in
            controller.show(.mailbox(1))
            let retry = try #require(retryButton(in: controller.view))
            try #require(await eventually { !retry.isHidden })

            retry.performClick(nil)

            try #require(await eventually { controller.model?.hasExactIndex == true })
            #expect(controller.model?.count == 3)
            #expect(retry.isHidden)
            #expect(await source.opens == 2)
        }
    }

    /// Try Again shows the list opening at once: the old failure and
    /// the button go while the reopen is under way.
    @Test func tryAgainShowsTheListOpeningUntilTheReopenAnswers() async throws {
        let source = FlakyRows(failures: 1)
        try await withListController(source: source) { controller in
            controller.show(.mailbox(1))
            let retry = try #require(retryButton(in: controller.view))
            try #require(await eventually { !retry.isHidden })
            #expect(shownTexts(in: controller.view).contains { $0.hasPrefix("Couldn't open") })
            await source.holdOpens()

            retry.performClick(nil)

            #expect(retry.isHidden)
            #expect(shownTexts(in: controller.view).contains("Opening…"))
            try await Task.sleep(for: .milliseconds(100))
            #expect(retry.isHidden)
            #expect(!shownTexts(in: controller.view).contains { $0.hasPrefix("Couldn't open") })
            await source.releaseOpens()
            try #require(await eventually { controller.model?.hasExactIndex == true })
            #expect(controller.model?.count == 3)
        }
    }

    /// Try Again after the return from Search failed to open still
    /// gives back the selection Search set aside (spec/08 Search).
    @Test func tryAgainAfterAFailedReturnFromSearchRestoresTheSelection() async throws {
        let source = FlakyRows(failures: 0)
        try await withListController(source: source) { controller in
            controller.show(.mailbox(1))
            try #require(await eventually { controller.model?.hasExactIndex == true })
            controller.model?.select([2])
            controller.searchModelForBenchmark.updateText("subject:hello")
            try #require(await eventually {
                isSearch(controller.shownSpec) && controller.model?.hasExactIndex == true
            })
            await source.failNextOpens(1)
            controller.searchModelForBenchmark.updateText("")
            let retry = try #require(retryButton(in: controller.view))
            try #require(await eventually { controller.shownSpec == .mailbox(1) && !retry.isHidden })

            retry.performClick(nil)

            try #require(await eventually { controller.model?.selection == [2] })
            #expect(controller.shownSpec == .mailbox(1))
        }
    }
}

private func isSearch(_ spec: WindowSpec?) -> Bool {
    if case .search? = spec { return true }
    return false
}

/// The text of every label shown under `view`.
@MainActor
private func shownTexts(in view: NSView) -> [String] {
    var texts: [String] = []
    if let field = view as? NSTextField, !field.isHiddenOrHasHiddenAncestor, !field.stringValue.isEmpty {
        texts.append(field.stringValue)
    }
    for subview in view.subviews { texts += shownTexts(in: subview) }
    return texts
}

@MainActor
private func retryButton(in view: NSView) -> NSButton? {
    if let button = view as? NSButton, button.accessibilityIdentifier() == "listRetry" {
        return button
    }
    for subview in view.subviews {
        if let found = retryButton(in: subview) { return found }
    }
    return nil
}

@MainActor
private func eventually(_ predicate: @MainActor () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(10)
    while !predicate() {
        if ContinuousClock.now >= deadline || Task.isCancelled { return false }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return true
}

/// A list controller over `source` in a window, with a real core for the
/// search field's parser.
@MainActor
private func withListController(
    source: FlakyRows,
    test: @MainActor (MessageListViewController) async throws -> Void
) async throws {
    let suite = "sb-list-retry-\(UUID().uuidString)"
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }
    let bridge = try await CoreBridge.open(
        config: CoreConfig(dataRoot: root.appendingPathComponent("data").path,
                           cacheRoot: root.appendingPathComponent("cache").path),
        snapshots: FrameBatcher<[Setting]>(clock: RetryFrames()) { _ in })
    let appearance = SharedAppearance()
    let controller = MessageListViewController(
        bridge: bridge, sidebar: SidebarModel(source: bridge),
        appearance: appearance.model(source: bridge), listSource: source,
        clock: RetryFrames(), latency: LatencyRecorder(defaults: defaults))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300),
                          styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentViewController = controller
    let result: Result<Void, any Error>
    do {
        try await test(controller)
        result = .success(())
    } catch { result = .failure(error) }
    await controller.close()
    window.close()
    await appearance.reset()
    try result.get()
}

private struct RetryFrames: FrameClock {
    func nextFrame() async { try? await Task.sleep(for: .milliseconds(1)) }
}

private struct OpenRefused: LocalizedError {
    var errorDescription: String? { "The archive is busy." }
}

/// Three rows for any spec, after its first `failures` opens fail. A
/// test can make later opens fail, or hold them until it releases them.
private actor FlakyRows: ListWindowSource, WindowEventSource {
    private var failures: Int
    private(set) var opens = 0
    private let ids: [Int64] = [3, 2, 1]
    private var held: [CheckedContinuation<Void, Never>]?

    init(failures: Int) { self.failures = failures }

    func failNextOpens(_ count: Int) { failures = count }

    func holdOpens() { held = held ?? [] }

    func releaseOpens() {
        let waiting = held ?? []
        held = nil
        for waiter in waiting { waiter.resume() }
    }

    private func page(window: UInt64) -> ListWindow {
        let rows = ids.map { id in
            ListRow(occurrenceId: id, messageId: id, accountId: "account-1", mailboxId: 1,
                    sortDate: id, sender: "Sender \(id)", subject: "Subject \(id)", snippet: "",
                    unread: false, flagged: false, hasAttachments: false, tags: [])
        }
        return ListWindow(
            windowId: window, generation: 0, rows: rows, before: nil, after: "\(ids.count - 1)",
            hasMoreAfter: false, hasMoreBefore: false, total: .exact(n: UInt64(ids.count)),
            search: nil)
    }

    func openWindow(spec: WindowSpec, anchor: Anchor, limit: UInt32) async throws -> ListWindow {
        opens += 1
        if held != nil {
            await withCheckedContinuation { held?.append($0) }
        }
        if failures > 0 {
            failures -= 1
            throw OpenRefused()
        }
        return page(window: UInt64(opens))
    }

    func readWindow(id: UInt64, generation: UInt64, anchor: Anchor, limit: UInt32) async throws -> ListWindow {
        page(window: id)
    }

    func windowIDs(id: UInt64) async throws -> WindowIDs { WindowIDs(generation: 0, ids: ids) }
    func closeWindow(id: UInt64) async {}
    func windowEvents(id: UInt64) async throws -> any WindowEventSource { self }
    func next() async throws -> WindowEvent {
        try await Task.sleep(for: .seconds(3600))
        throw CancellationError()
    }
}
