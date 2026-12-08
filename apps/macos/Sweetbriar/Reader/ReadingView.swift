// The reader's Reading view (plan M6.3b3, spec/08 "Reader"): the core's
// semantic document rendered natively by `ReadingRenderer` — read-only,
// selectable, links carrying their real destinations as `.link` for
// AppKit's pointing hand and as a `.toolTip` AppKit shows on hover. A
// click is handed to the reader's shared
// link rule through `linkActivated` and handled here: returning true
// keeps AppKit from opening the URL itself. Nothing touches
// `layoutManager`, which would drop the view into TextKit 1 compatibility
// mode for good.

import AppKit
import SweetbriarBridge

/// The read-only text view behind the Reading view: the semantic document
/// as attributed text, never editable.
@MainActor
final class ReadingView: NSTextView {

    /// The TextKit 2 content storage backing the view.
    private let contentStorage = NSTextContentStorage()

    /// Called with a clicked link's destination; this view never opens it.
    var linkActivated: ((URL) -> Void)?

    init() {
        // Apple's manual TextKit 2 stack, as in PlainTextReaderView.
        let layoutManager = NSTextLayoutManager()
        let container = NSTextContainer(
            size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        )
        layoutManager.textContainer = container
        contentStorage.addTextLayoutManager(layoutManager)
        super.init(frame: .zero, textContainer: container)

        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]
        container.widthTracksTextView = true
        isEditable = false
        isSelectable = true
        isRichText = false
        // Edit → Find searches the shown body in the scroll view's find bar.
        usesFindBar = true
        isIncrementalSearchingEnabled = true
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        font = QuoteDepth.bodyFont
        delegate = self
        setAccessibilityLabel("Reading view")
    }

    required init?(coder: NSCoder) {
        fatalError("ReadingView is built in code")
    }

    /// The document the view shows, kept so a change of text size can
    /// render it again without fetching it.
    private var document: ReadingDocument?

    /// The body font size the reader shows now, in points.
    private var textSize: CGFloat = NSFont.systemFontSize

    /// Show the document's rendered text at the reader's text size.
    func show(_ document: ReadingDocument) {
        self.document = document
        textStorage?.setAttributedString(
            ReadingRenderer.attributedString(for: document, size: textSize))
    }

    /// Show the document again at `size`: the reader's text size, in
    /// points. The document is the one already shown.
    func applyTextSize(_ size: CGFloat) {
        guard size != textSize else { return }
        textSize = size
        font = QuoteDepth.bodyFont(size: size)
        guard let document else { return }
        textStorage?.setAttributedString(
            ReadingRenderer.attributedString(for: document, size: size))
    }

    /// The body font, and with it the measure: a wider font needs a
    /// wider column to keep the same number of characters per line.
    override var font: NSFont? {
        didSet { applyReaderMeasure() }
    }

    /// Keep the measure when the pane's width changes. The width comes
    /// from the frame, so the measure is set there and not in the
    /// layout pass: setting the inset during a layout would ask for
    /// another one.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        applyReaderMeasure()
    }

    /// Drop the shown document.
    func clear() {
        string = ""
    }
}

extension ReadingView: NSTextViewDelegate {
    /// Route every click through the reader's link rule and handle it here:
    /// returning true means AppKit never opens the URL itself.
    func textView(_ view: NSTextView, clickedOnLink link: Any, at index: Int) -> Bool {
        guard let url = link as? URL else { return true }
        linkActivated?(url)
        return true
    }
}
