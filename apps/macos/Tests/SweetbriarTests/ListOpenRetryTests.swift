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

    /// Showing another list, or the same one again, says so while the
    /// old rows are still there, so the main window can end the filing
    /// flight over them (spec/08).
    @Test func anotherListSaysSoBeforeItOpens() async throws {
        let source = FlakyRows(failures: 1)
        try await withListController(source: source) { controller in
            let shown = Shown()
            controller.onShowList = { [weak controller] in shown.installed.append(controller?.model) }
            controller.show(.mailbox(1))
            #expect(shown.installed.count == 1)
            let retry = try #require(retryButton(in: controller.view))
            try #require(await eventually { !retry.isHidden })

            retry.performClick(nil)
            #expect(shown.installed.count == 2)
            try #require(await eventually { controller.model?.hasExactIndex == true })
            let old = try #require(controller.model)
            controller.show(.mailbox(2))
            #expect(shown.installed.count == 3)
            // Told while the old list was still installed.
            #expect(shown.installed.last.flatMap { $0 } === old)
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
            // `shownSpec` names the search while the mailbox still
            // answers as `model`; the opened stamp clears with the choice.
            try #require(await eventually {
                isSearch(controller.shownSpec) && controller.openedAtForBenchmark != nil
                    && controller.model?.hasExactIndex == true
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

    /// Try Again leaves the keyboard where it was: when the failed list
    /// held it, as Escape from Search leaves it, the reopened one does.
    @Test func tryAgainKeepsTheKeyboardInTheList() async throws {
        let source = FlakyRows(failures: 1)
        try await withListController(source: source) { controller in
            controller.show(.mailbox(1))
            let retry = try #require(retryButton(in: controller.view))
            try #require(await eventually { !retry.isHidden })
            let failed = try #require(controller.list)
            failed.focus()
            try #require(holdsKeyboard(failed, in: controller))

            retry.performClick(nil)

            try #require(await eventually { controller.model?.hasExactIndex == true })
            let reopened = try #require(controller.list)
            #expect(reopened !== failed)
            #expect(holdsKeyboard(reopened, in: controller))
        }
    }

    /// Try Again pressed from the keyboard (Full Keyboard Access tabs to
    /// it) hides as the list reopens, so the keyboard goes to the
    /// reopened list rather than staying on a hidden button.
    @Test func tryAgainFromTheKeyboardGivesItToTheReopenedList() async throws {
        let source = FlakyRows(failures: 1)
        try await withListController(source: source) { controller in
            controller.show(.mailbox(1))
            let retry = try #require(retryButton(in: controller.view))
            try #require(await eventually { !retry.isHidden })
            try #require(controller.view.window?.makeFirstResponder(retry) == true)

            retry.performClick(nil)

            try #require(await eventually { controller.model?.hasExactIndex == true })
            let reopened = try #require(controller.list)
            #expect(retry.isHidden)
            #expect(holdsKeyboard(reopened, in: controller))
        }
    }

    /// The same when Try Again asks for pages that failed to read: the
    /// button hides at once, and the keyboard goes to the list.
    @Test func tryAgainOnFailedPagesFromTheKeyboardGivesItToTheList() async throws {
        let source = FlakyRows(failures: 0, rows: 40, firstPage: 3)
        try await withListController(source: source) { controller in
            await source.failReads()
            controller.show(.mailbox(1))
            let retry = try #require(retryButton(in: controller.view))
            try #require(await eventually { controller.model?.lastError != nil && !retry.isHidden })
            try #require(controller.view.window?.makeFirstResponder(retry) == true)

            retry.performClick(nil)

            #expect(retry.isHidden)
            let list = try #require(controller.list)
            #expect(holdsKeyboard(list, in: controller))
        }
    }

    /// Another choice after a page read failed says the new list is
    /// opening: the old failure and its Try Again go at once.
    @Test func anotherChoiceDropsTheLastListsReadFailure() async throws {
        let source = FlakyRows(failures: 0, rows: 40, firstPage: 3)
        try await withListController(source: source) { controller in
            await source.failReads()
            controller.show(.mailbox(1))
            let retry = try #require(retryButton(in: controller.view))
            try #require(await eventually { controller.model?.lastError != nil && !retry.isHidden })
            #expect(shownTexts(in: controller.view).contains { $0.hasPrefix("Couldn't read") })
            await source.holdOpens()

            controller.show(.mailbox(2))

            #expect(retry.isHidden)
            #expect(!shownTexts(in: controller.view).contains { $0.hasPrefix("Couldn't read") })
            await source.releaseOpens()
            try #require(await eventually { controller.model?.hasExactIndex == true })
        }
    }
}

/// The list installed each time another was about to show.
@MainActor
private final class Shown {
    var installed: [ListWindowModel?] = []
}

@MainActor
private func holdsKeyboard(_ list: NSView, in controller: MessageListViewController) -> Bool {
    guard let responder = controller.view.window?.firstResponder as? NSView else { return false }
    return responder.isDescendant(of: list)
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

private struct ReadRefused: LocalizedError {
    var errorDescription: String? { "The page could not be read." }
}

/// `rows` rows (three by default) for any spec, after its first
/// `failures` opens fail; an open answers the first `firstPage` of them.
/// A test can make later opens fail, hold them until it releases them,
/// or make page reads fail.
private actor FlakyRows: ListWindowSource, WindowEventSource {
    private var failures: Int
    private(set) var opens = 0
    private let ids: [Int64]
    private let firstPage: Int
    private var failsReads = false
    private var held: [CheckedContinuation<Void, Never>]?

    init(failures: Int, rows: Int = 3, firstPage: Int? = nil) {
        self.failures = failures
        ids = (1...Int64(rows)).reversed()
        self.firstPage = firstPage ?? rows
    }

    func failReads() { failsReads = true }

    func failNextOpens(_ count: Int) { failures = count }

    func holdOpens() { held = held ?? [] }

    func releaseOpens() {
        let waiting = held ?? []
        held = nil
        for waiter in waiting { waiter.resume() }
    }

    private func page(window: UInt64, from start: Int, count: Int) -> ListWindow {
        let lower = min(max(start, 0), ids.count)
        let upper = min(lower + count, ids.count)
        let rows = ids[lower..<upper].map { id in
            ListRow(occurrenceId: id, messageId: id, accountId: "account-1", mailboxId: 1,
                    sortDate: id, sender: "Sender \(id)", subject: "Subject \(id)", snippet: "",
                    unread: false, flagged: false, hasAttachments: false, tags: [])
        }
        return ListWindow(
            windowId: window, generation: 0, rows: rows,
            before: lower > 0 ? "\(lower)" : nil, after: upper > lower ? "\(upper - 1)" : nil,
            hasMoreAfter: upper < ids.count, hasMoreBefore: lower > 0,
            total: .exact(n: UInt64(ids.count)), search: nil)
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
        return page(window: UInt64(opens), from: 0, count: firstPage)
    }

    func readWindow(id: UInt64, generation: UInt64, anchor: Anchor, limit: UInt32) async throws -> ListWindow {
        if failsReads { throw ReadRefused() }
        let start: Int
        switch anchor {
        case .after(let cursor): start = (Int(cursor) ?? -1) + 1
        case .before(let cursor): start = (Int(cursor) ?? 0) - Int(limit)
        case .around(let id): start = (ids.firstIndex(of: id) ?? 0) - Int(limit) / 2
        case .top: start = 0
        }
        return page(window: id, from: start, count: Int(limit))
    }

    func windowIDs(id: UInt64) async throws -> WindowIDs { WindowIDs(generation: 0, ids: ids) }
    func closeWindow(id: UInt64) async {}
    func windowEvents(id: UInt64) async throws -> any WindowEventSource { self }
    func next() async throws -> WindowEvent {
        try await Task.sleep(for: .seconds(3600))
        throw CancellationError()
    }
}
