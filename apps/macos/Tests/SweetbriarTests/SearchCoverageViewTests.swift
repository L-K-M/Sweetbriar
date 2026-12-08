import AppKit
import Testing

#if canImport(Sweetbriar)
@testable import Sweetbriar
#endif

@Suite("Search coverage layout")
@MainActor
struct SearchCoverageViewTests {
    @Test func aCollapsedStripClipsContentAndLetsItsBottomPinYield() throws {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 400))
        let view = SearchCoverageView(frame: .zero)
        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            view.heightAnchor.constraint(equalToConstant: 0),
        ])
        container.layoutSubtreeIfNeeded()

        #expect(view.clipsToBounds)
        let bottom = view.constraints.first {
            $0.firstAttribute == .bottom && $0.secondAttribute == .bottom
        }
        #expect(bottom?.priority == .defaultHigh)
        let stack = try #require(view.subviews.first)
        #expect(stack.frame.minY < 0)
        #expect(stack.frame.height > 0)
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
