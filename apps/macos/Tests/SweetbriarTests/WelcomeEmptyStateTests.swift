import AppKit
import SwiftUI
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
    /// setup"), the whole welcome still fits the narrowest list pane.
    @Test func theWholeWelcomeFitsTheNarrowestPane() {
        let fitted = NSHostingController(rootView: WelcomeEmptyState(onAddAccount: {}, onImport: {}))
            .sizeThatFits(in: CGSize(width: 320, height: CGFloat.greatestFiniteMagnitude))
        #expect(fitted.width <= 320 + 0.5, "\(fitted)")
    }
}
#endif
