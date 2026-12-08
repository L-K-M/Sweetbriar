import AppKit
import SwiftUI
import SweetbriarBridge
import Testing

#if canImport(Sweetbriar)
@testable import Sweetbriar

/// The first-run welcome sits in the list pane, whose minimum is 320 pt
/// (`MainWindowController`), and pads itself by 32 pt a side. Side by
/// side its two large actions need more than the 256 pt left, which
/// truncated "Add Proton Account…" to "Add Proton Accou…". Too narrow a
/// space stacks them instead; a wide one keeps them side by side.
@Suite("Welcome empty state")
@MainActor
struct WelcomeEmptyStateTests {
    private static let insidePane: CGFloat = 320 - 2 * 32

    private func size(atWidth width: CGFloat) -> CGSize {
        NSHostingController(rootView: WelcomeActions(onAddAccount: {}, onImport: {}))
            .sizeThatFits(in: CGSize(width: width, height: CGFloat.greatestFiniteMagnitude))
    }

    /// The width a lone large button needs to draw `title` whole.
    private func idealWidth(_ title: String, prominent: Bool) -> CGFloat {
        let button = Button(title) {}.controlSize(.large)
        let view = prominent
            ? NSHostingView(rootView: AnyView(button.buttonStyle(.borderedProminent)))
            : NSHostingView(rootView: AnyView(button))
        return view.fittingSize.width
    }

    @Test func aNarrowPaneStacksTheActionsInsteadOfTruncatingThem() {
        let add = idealWidth("Add Proton Account…", prominent: true)
        let importing = idealWidth("Import Mail…", prominent: false)
        // The premise: at the pane's minimum, side by side can't fit.
        #expect(add + 12 + importing > Self.insidePane)

        let wide = size(atWidth: 1_000)
        let narrow = size(atWidth: Self.insidePane)
        // Wide: one row, as wide as both buttons whole.
        #expect(wide.width >= add + 12 + importing - 0.5, "wide \(wide)")
        // Narrow: inside the pane, as wide as the wider button whole, and
        // a row taller, since the buttons stack.
        #expect(narrow.width <= Self.insidePane + 0.5, "narrow \(narrow)")
        #expect(narrow.width >= max(add, importing) - 0.5, "narrow \(narrow)")
        #expect(narrow.height > wide.height + 10, "narrow \(narrow) wide \(wide)")
    }

    /// With its third action, an IMAP account (spec/08 "IMAP account
    /// setup"), the welcome is no wider than the narrowest list pane.
    /// The link wraps rather than widen it, so this guards the buttons'
    /// layout; the next test bounds the height the link adds.
    @Test func theWholeWelcomeFitsTheNarrowestPane() {
        let fitted = NSHostingController(rootView: WelcomeEmptyState(onAddAccount: {}, onImport: {}))
            .sizeThatFits(in: CGSize(width: 320, height: CGFloat.greatestFiniteMagnitude))
        #expect(fitted.width <= 320 + 0.5, "\(fitted)")
    }

    /// The height the other two tests leave open: at the main window's
    /// minimum size, over a fresh archive, the welcome with its third
    /// action still fits the list pane, so nothing is clipped.
    @Test func theWelcomeFitsTheListPaneAtTheMinimumWindowSize() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("sb-welcome-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let bridge = try await CoreBridge.open(
            config: CoreConfig(dataRoot: root.appendingPathComponent("data").path,
                               cacheRoot: root.appendingPathComponent("cache").path),
            snapshots: FrameBatcher<[Setting]>(clock: WelcomeFrames()) { _ in })
        let appearance = SharedAppearance()
        let controller = MainWindowController(
            session: CoreSession { bridge }, appearance: appearance,
            backups: SharedBackups(didRestore: {}, didClose: {}),
            readingViewMemory: SharedReadingViewMemory())
        controller.start()
        let window = controller.window
        window?.setContentSize(MainWindowController.minimumContentSize)
        let deadline = ContinuousClock.now + .seconds(10)
        while controller.messageList?.isShowingWelcome != true, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        window?.layoutIfNeeded()
        let host = window?.contentView.flatMap(welcomeHost(in:))
        let ideal = host.map { host in
            NSHostingController(rootView: WelcomeEmptyState(onAddAccount: {}, onImport: {})
                .fixedSize(horizontal: false, vertical: true))
                .sizeThatFits(in: CGSize(width: host.frame.width, height: .greatestFiniteMagnitude))
        }
        await controller.retireContent()
        await appearance.reset()
        window?.close()
        await bridge.shutdown()

        let pane = try #require(host?.frame.size, "the welcome never showed")
        let needed = try #require(ideal)
        #expect(needed.height <= pane.height + 0.5, "welcome \(needed) in pane \(pane)")
    }
}

private struct WelcomeFrames: FrameClock {
    func nextFrame() async { await Task.yield() }
}

/// The hosting view that shows the welcome, under `view`.
@MainActor
private func welcomeHost(in view: NSView) -> NSView? {
    if String(describing: type(of: view)).contains("WelcomeEmptyState") { return view }
    for subview in view.subviews {
        if let found = welcomeHost(in: subview) { return found }
    }
    return nil
}
#endif
