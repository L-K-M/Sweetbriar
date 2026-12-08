// The reader's measure (spec/08 "Reader"): how wide the body text
// runs. A column of about 74 characters at the body size, centred in
// the pane, so the eye finds the start of the next line instead of
// losing it at the far edge of a wide window.
//
// The measure follows the view's own font, so it moves with the
// reader's text size where there is one.

import AppKit

extension NSTextView {
    /// The measure for a body size, in points: about 75 characters of
    /// the system font at that size (6.2 pt per character at 13 pt, so
    /// 36 pt of measure per point of body size).
    static func readerMeasure(for size: CGFloat) -> CGFloat {
        size * 36
    }

    /// Keep the text column at the measure, centred in the pane: a
    /// pane narrower than the measure keeps its own width.
    func applyReaderMeasure() {
        let width = bounds.width
        guard width > 0 else { return }
        let size = font?.pointSize ?? 0
        let body = size > 0 ? size : NSFont.systemFontSize
        let inset = max(0, (width - Self.readerMeasure(for: body)) / 2)
        let wanted = NSSize(width: inset, height: textContainerInset.height)
        guard textContainerInset != wanted else { return }
        textContainerInset = wanted
    }
}
