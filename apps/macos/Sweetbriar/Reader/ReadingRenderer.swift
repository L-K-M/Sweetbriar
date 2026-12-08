import AppKit
import SweetbriarBridge

enum ReadingRenderer {
    /// The document as attributed text at the reader's text size.
    /// `size` is the body size in points; the system's own size is the
    /// one the document's own sizes were chosen for.
    static func attributedString(
        for document: ReadingDocument, size: CGFloat = NSFont.systemFontSize
    ) -> NSAttributedString {
        let text = NSMutableAttributedString()
        for block in document.blocks { render(block, depth: 0, size: size, into: text) }
        return text
    }

    private static func render(
        _ block: ReadingBlock, depth: Int, size: CGFloat, into text: NSMutableAttributedString
    ) {
        switch block {
        case .paragraph(_, let inlines):
            render(inlines, size: size, into: text)
            text.append(NSAttributedString(string: "\n\n"))
        case .heading(_, let level, let inlines):
            let start = text.length
            render(inlines, size: size, into: text)
            text.addAttributes(
                headingAttributes(level: level, size: size),
                range: NSRange(location: start, length: text.length - start)
            )
            text.append(NSAttributedString(string: "\n\n"))
        case .quote(_, let blocks):
            // Each child is styled once, at its own depth: a nested quote
            // styles itself, so the outer quote skips it.
            for block in blocks {
                let start = text.length
                render(block, depth: depth + 1, size: size, into: text)
                if case .quote = block { continue }
                quote(NSRange(location: start, length: text.length - start), depth: depth + 1,
                      size: size, in: text)
            }
        case .list(_, let ordered, let start, let reversed, let items):
            render(items, ordered: ordered, start: start, reversed: reversed, size: size, into: text)
        case .preformatted(_, let preformatted):
            let start = text.length
            text.append(NSAttributedString(string: preformatted))
            text.addAttributes(
                [.font: NSFont.monospacedSystemFont(ofSize: size, weight: .regular)],
                range: NSRange(location: start, length: text.length - start)
            )
            text.append(NSAttributedString(string: "\n\n"))
        }
    }

    private static func render(
        _ inlines: [ReadingInline], size: CGFloat, into text: NSMutableAttributedString
    ) {
        for inline in inlines {
            switch inline {
            case .text(_, let value):
                text.append(NSAttributedString(
                    string: value, attributes: [.font: QuoteDepth.bodyFont(size: size)]))
            case .lineBreak:
                text.append(NSAttributedString(string: "\n"))
            case .emphasis(_, let strong, let inlines):
                let start = text.length
                render(inlines, size: size, into: text)
                add(
                    strong ? .boldFontMask : .italicFontMask,
                    to: NSRange(location: start, length: text.length - start), in: text)
            case .link(_, let destination, let inlines):
                let start = text.length
                render(inlines, size: size, into: text)
                var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: NSColor.linkColor]
                if let url = URL(string: destination) {
                    attributes[.link] = url
                    // The real destination on hover, whatever the text
                    // claims (spec/08 "Reader"); NSTextView shows it.
                    attributes[.toolTip] = url.absoluteString
                }
                text.addAttributes(attributes, range: NSRange(location: start, length: text.length - start))
            case .image(_, let alt, _):
                let value = alt.isEmpty ? "Image" : alt
                text.append(NSAttributedString(
                    string: value, attributes: [.font: QuoteDepth.bodyFont(size: size)]))
            }
        }
    }

    private static func render(
        _ items: [ReadingListItem], ordered: Bool, start: Int64, reversed: Bool,
        size: CGFloat, into text: NSMutableAttributedString
    ) {
        var nextNumber = start
        for item in items {
            let content = NSMutableAttributedString()
            for block in item.blocks { render(block, depth: 0, size: size, into: content) }
            while content.length > 0, content.string.hasSuffix("\n") {
                content.deleteCharacters(in: NSRange(location: content.length - 1, length: 1))
            }
            let itemStart = text.length
            let marker: String
            if ordered {
                let number = item.number ?? nextNumber
                marker = "\(number). "
                let (next, overflow) = number.addingReportingOverflow(reversed ? -1 : 1)
                // A wider value cannot be represented by the document model.
                nextNumber = overflow ? number : next
            } else {
                marker = "• "
            }
            text.append(NSAttributedString(string: marker))
            text.append(content)
            text.append(NSAttributedString(string: "\n"))
            indent(NSRange(location: itemStart, length: text.length - itemStart), by: 24, in: text)
        }
    }

    /// A quote's color and indent at `depth` (spec/08, shared with the
    /// plain-text view), with italics added to the fonts already there,
    /// so headings, emphasis and code inside it keep their own style and
    /// links keep the link color.
    private static func quote(
        _ range: NSRange, depth: Int, size: CGFloat, in text: NSMutableAttributedString
    ) {
        let attributes = QuoteDepth.attributes(forDepth: depth, size: size)
        let style = attributes[.paragraphStyle] as? NSParagraphStyle
        indent(range, by: style?.headIndent ?? 0, in: text)
        text.enumerateAttribute(.link, in: range) { link, subrange, _ in
            guard link == nil else { return }
            text.addAttribute(.foregroundColor, value: attributes[.foregroundColor] as Any, range: subrange)
        }
        add(.italicFontMask, to: range, in: text)
    }

    /// Adds `points` to the indent of every paragraph in `range`, on top
    /// of the indent its content already has (a list in a quote, a quote
    /// or nested list in a list item) rather than replacing it.
    private static func indent(_ range: NSRange, by points: CGFloat, in text: NSMutableAttributedString) {
        text.enumerateAttribute(.paragraphStyle, in: range) { style, subrange, _ in
            let paragraph = NSMutableParagraphStyle()
            if let style = style as? NSParagraphStyle { paragraph.setParagraphStyle(style) }
            paragraph.firstLineHeadIndent += points
            paragraph.headIndent += points
            text.addAttribute(.paragraphStyle, value: paragraph, range: subrange)
        }
    }

    /// Adds `trait` to every font in `range`, keeping the traits and
    /// sizes already set there.
    private static func add(_ trait: NSFontTraitMask, to range: NSRange, in text: NSMutableAttributedString) {
        text.enumerateAttribute(.font, in: range) { font, subrange, _ in
            let current = font as? NSFont ?? QuoteDepth.bodyFont
            text.addAttribute(
                .font, value: NSFontManager.shared.convert(current, toHaveTrait: trait), range: subrange)
        }
    }

    /// The heading sizes at the system's body size, scaled to `size` so
    /// a heading keeps its share of the body text.
    private static func headingAttributes(
        level: ReadingHeadingLevel, size: CGFloat = NSFont.systemFontSize
    ) -> [NSAttributedString.Key: Any] {
        let sizes: [ReadingHeadingLevel: CGFloat] = [.h1: 24, .h2: 20, .h3: 17, .h4: 15, .h5: 13, .h6: 12]
        let scale = NSFont.systemFontSize > 0 ? size / NSFont.systemFontSize : 1
        return [
            .font: NSFontManager.shared.convert(
                NSFont.systemFont(ofSize: (sizes[level] ?? NSFont.systemFontSize) * scale),
                toHaveTrait: .boldFontMask
            )
        ]
    }
}
