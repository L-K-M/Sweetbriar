import AppKit
import Testing

#if canImport(Sweetbriar)
@testable import Sweetbriar
#endif

@Suite("Search coverage layout")
@MainActor
struct SearchCoverageViewTests {
    @Test func aCollapsedStripClipsContentAndLetsItsBottomPinYield() {
        let view = SearchCoverageView(frame: NSRect(x: 0, y: 0, width: 320, height: 0))
        view.layoutSubtreeIfNeeded()

        #expect(view.clipsToBounds)
        let bottom = view.constraints.first {
            $0.firstAttribute == .bottom && $0.secondAttribute == .bottom
        }
        #expect(bottom?.priority == .defaultHigh)
        #expect((view.subviews.first?.frame.height ?? 0) > 0)
    }

    @Test func anExpandedStripStillPinsItsContentInsideTheView() throws {
        let view = SearchCoverageView(frame: NSRect(x: 0, y: 0, width: 320, height: 80))
        view.layoutSubtreeIfNeeded()

        let stack = try #require(view.subviews.first)
        #expect(stack.frame.minY >= -0.5)
        #expect(stack.frame.maxY <= 80.5)
        #expect(!view.hasAmbiguousLayout)
    }
}
