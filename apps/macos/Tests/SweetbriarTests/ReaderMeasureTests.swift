// The reader's measure (spec/08 "Reader"): the body text runs in a
// column of about 74 characters, centred in the pane, and a pane
// narrower than that keeps its own width.
//
// AppKit only: macOS CI runs it inside the app bundle.

#if canImport(Sweetbriar)
@testable import Sweetbriar
#endif
#if canImport(AppKit)
import AppKit
import Testing

@Suite("the reader's measure")
@MainActor
struct ReaderMeasureTests {
    /// The measure at a body size, in points.
    @Test("the measure follows the body size")
    func measure() {
        #expect(NSTextView.readerMeasure(for: 13) == 429)
        #expect(NSTextView.readerMeasure(for: 20) > NSTextView.readerMeasure(for: 13))
    }

    /// The text column a pane of `width` leaves for the body.
    private func column(in view: NSTextView, width: CGFloat) -> CGFloat {
        view.frame = NSRect(x: 0, y: 0, width: width, height: 400)
        view.layoutSubtreeIfNeeded()
        view.applyReaderMeasure()
        view.layoutSubtreeIfNeeded()
        let container = view.textContainer
        return container?.size.width ?? 0
    }

    @Test("a wide pane centres the measure")
    func widePane() {
        let view = PlainTextReaderView()
        let column = self.column(in: view, width: 900)
        // The column is the measure; the container's own padding sits
        // inside it.
        #expect(abs(column - NSTextView.readerMeasure(for: 13)) < 1)
    }

    @Test("a narrow pane keeps its own width")
    func narrowPane() {
        let view = PlainTextReaderView()
        let column = self.column(in: view, width: 300)
        #expect(abs(column - 300) < 1)
    }

    @Test("the Reading view takes the measure too")
    func readingView() {
        let view = ReadingView()
        let column = self.column(in: view, width: 900)
        #expect(abs(column - NSTextView.readerMeasure(for: 13)) < 1)
    }
}
#endif
