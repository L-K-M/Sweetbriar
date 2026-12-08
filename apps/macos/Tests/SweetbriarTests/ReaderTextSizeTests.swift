// The reader's text size (spec/08 "Reader"): the ladder ⌘+ and ⌘- walk,
// the size the plain-text and Reading views take their font from, the
// zoom the HTML rendition takes, and the size that survives a relaunch.
// AppKit only: macOS CI runs it inside the app bundle.

#if canImport(Sweetbriar)
@testable import Sweetbriar
#endif
#if canImport(AppKit)
import AppKit
import SweetbriarBridge
import Synchronization
import Testing

@Suite("the reader's text size")
@MainActor
struct ReaderTextSizeTests {
    /// A defaults suite of its own, so a test's size never reaches the
    /// user's own reader.
    private func defaults() -> UserDefaults {
        let suite = "ch.lkmc.SweetbriarTests.ReaderTextSize"
        let store = UserDefaults(suiteName: suite)!
        store.removePersistentDomain(forName: suite)
        return store
    }

    @Test("a fresh reader shows the system's own size")
    func freshSize() {
        let size = ReaderTextSize(defaults: defaults())
        #expect(size.size == ReaderTextSize.defaultSize)
        #expect(size.size == NSFont.systemFontSize)
    }

    @Test("bigger and smaller walk the ladder")
    func stepping() {
        let store = defaults()
        let size = ReaderTextSize(defaults: store)
        let start = size.size
        let bigger = size.bigger()
        #expect(bigger > start)
        let smaller = size.smaller()
        #expect(smaller == start)
        // A step down from the system's own size is on the ladder too.
        #expect(ReaderTextSize.sizes.contains(smaller))
    }

    @Test("the ladder's ends hold")
    func endsHold() {
        let size = ReaderTextSize(defaults: defaults())
        // The smallest step, twice: the second step stays.
        for _ in 0 ..< 3 { size.smaller() }
        #expect(size.size == ReaderTextSize.sizes.first)
        for _ in 0 ..< 20 { size.bigger() }
        #expect(size.size == ReaderTextSize.sizes.last)
    }

    @Test("the size survives a relaunch")
    func persisted() {
        let store = defaults()
        let size = ReaderTextSize(defaults: store)
        let chosen = size.bigger()
        // Another instance over the same defaults: what a relaunch sees.
        let again = ReaderTextSize(defaults: store)
        #expect(again.size == chosen)
    }

    @Test("actual size returns to the system's own")
    func reset() {
        let size = ReaderTextSize(defaults: defaults())
        size.bigger()
        size.bigger()
        #expect(size.reset() == ReaderTextSize.defaultSize)
        #expect(size.size == ReaderTextSize.defaultSize)
    }

    @Test("a stored size off the ladder falls back to the nearest step")
    func offLadder() {
        let store = defaults()
        store.set(Double(13.4), forKey: ReaderTextSize.defaultsKey)
        let size = ReaderTextSize(defaults: store)
        #expect(size.size == 13)
        #expect(ReaderTextSize.nearest(to: 13.4) == 13)
        #expect(ReaderTextSize.nearest(to: 100) == ReaderTextSize.sizes.last)
    }

    @Test("the HTML rendition's zoom follows the size")
    func zoom() {
        #expect(ReaderTextSize.zoom(for: ReaderTextSize.defaultSize) == 1)
        let bigger = ReaderTextSize.zoom(for: ReaderTextSize.defaultSize * 2)
        #expect(bigger > 1)
        let smaller = ReaderTextSize.zoom(for: ReaderTextSize.defaultSize / 2)
        #expect(smaller < 1)
        // The zoom stays inside what WebKit takes.
        #expect(ReaderTextSize.zoom(for: 200) <= 2.5)
        #expect(ReaderTextSize.zoom(for: 1) >= 0.5)
    }

    @Test("a change is announced, so every reader takes it")
    func announced() {
        let size = ReaderTextSize(defaults: defaults())
        // The observer's closure runs on another thread, so the sizes
        // it hears are kept behind a lock.
        let heard = Mutex<[CGFloat]>([])
        let token = NotificationCenter.default.addObserver(
            forName: ReaderTextSize.didChange, object: nil, queue: .main
        ) { note in
            if let value = note.object as? CGFloat {
                heard.withLock { $0.append(value) }
            }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        let chosen = size.bigger()
        #expect(heard.withLock { $0 } == [chosen])
    }

    @Test("the plain-text view takes the size as its font")
    func plainTextFont() {
        let view = PlainTextReaderView()
        view.applyTextSize(20)
        view.text = "Hello"
        let font = view.textStorage?.attributes(
            at: 0, effectiveRange: nil)[.font] as? NSFont
        #expect(font?.pointSize == 20)
    }

    @Test("the Reading view renders again at the new size")
    func readingViewSize() throws {
        let view = ReadingView()
        let document = ReadingDocument(
            sourcePartID: "part", version: 1,
            blocks: [.paragraph(partID: "p", inlines: [.text(partID: "t", text: "Hello")])]
        )
        view.show(document)
        view.applyTextSize(18)
        let font = view.textStorage?.attributes(
            at: 0, effectiveRange: nil)[.font] as? NSFont
        #expect(font?.pointSize == 18)
    }
}
#endif
