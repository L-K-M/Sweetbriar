import AppKit
import SweetbriarBridge
import Testing

#if canImport(Sweetbriar)
@testable import Sweetbriar
#endif

@Suite("Search coverage layout")
@MainActor
struct SearchCoverageViewTests {
    private func note(indexState: SearchIndexState, indexed: UInt64 = 1_234) -> SearchCoverageNote {
        SearchCoverageNote(
            status: SearchStatus(
                coverage: SearchCoverage(
                    generation: 7, extractorVersion: 1, totalMessages: 1_546,
                    headersSynced: 1_546, bodiesAcquired: 1_500, indexed: indexed,
                    partial: 1, failed: 2, pending: 309, queueLength: 309,
                    indexState: indexState, rebuild: nil,
                    limitations: [.cjkUnsegmented, .attachmentTextUnavailable]
                ),
                excludedUnknown: 0
            ),
            locale: Locale(identifier: "en_US"),
            timeZone: TimeZone(identifier: "UTC")!
        )
    }

    private func summaryField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField,
           field.accessibilityIdentifier() == "search.coverage.summary" {
            return field
        }
        for child in view.subviews {
            if let found = summaryField(in: child) { return found }
        }
        return nil
    }

    @Test func aLongSummaryWrapsAndKeepsItsFullTextAvailable() throws {
        let long = note(indexState: .pausedIo(
            code: .otherIo,
            message: "The disk containing the archive cache became unavailable while Sweetbriar checked message bodies",
            retryAt: 0
        ))
        let short = note(indexState: .ready, indexed: 1_546)
        let longView = SearchCoverageView(frame: NSRect(x: 0, y: 0, width: 220, height: 120))
        let shortView = SearchCoverageView(frame: NSRect(x: 0, y: 0, width: 220, height: 120))
        for view in [longView, shortView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.widthAnchor.constraint(equalToConstant: 220).isActive = true
        }
        longView.show(long, offered: [], busy: false, failure: nil)
        shortView.show(short, offered: [], busy: false, failure: nil)
        longView.layoutSubtreeIfNeeded()
        shortView.layoutSubtreeIfNeeded()

        let field = try #require(summaryField(in: longView))
        #expect(field.maximumNumberOfLines == 2)
        #expect(field.lineBreakMode == .byWordWrapping)
        #expect(field.toolTip == long.summary)
        #expect(field.stringValue == long.summary)
        #expect(longView.fittingSize.height > shortView.fittingSize.height)
    }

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
