// The envelope's face (docs/design/postmark.md): the sender's name and
// address where a return address goes, the recipients where the
// addressee goes, the subject along the bottom and the account's stamp.
// The postmark is struck on top of it later, and the stamp's monogram
// lies over the postmark.

import AppKit

@MainActor
enum EnvelopeArt {
    /// Where the envelope's parts sit, in points from its bottom-left
    /// corner.
    struct Geometry: Equatable {
        var size: CGSize
        var stamp: CGRect
        /// The postmark's die: its ring to the left of the stamp, its
        /// cancellation across the stamp.
        var die: CGRect
        var cornerRadius: CGFloat
        /// What the stamp, the postmark and the margins are sized by:
        /// the envelope's height, or the height of the widest shape
        /// when the envelope is taller than that. A taller envelope
        /// gains room, not a larger postmark that crowds the sender's
        /// address.
        var measure: CGFloat

        /// How wide an envelope is for its height: between a squarer
        /// envelope and a long one.
        static let aspects: ClosedRange<CGFloat> = 1.95...2.35

        init(size: CGSize) {
            self.size = size
            let measure = min(size.height, (size.width / Self.aspects.upperBound).rounded())
            self.measure = measure
            let stampSize = CGSize(width: measure * 0.29, height: measure * 0.36)
            stamp = CGRect(
                x: size.width - measure * 0.075 - stampSize.width,
                y: size.height - measure * 0.085 - stampSize.height,
                width: stampSize.width, height: stampSize.height)
            let diameter = measure * 0.44
            let dieWidth = diameter * PostmarkDie.aspect
            die = CGRect(
                x: stamp.maxX - measure * 0.035 - dieWidth, y: stamp.midY - diameter / 2,
                width: dieWidth, height: diameter)
            cornerRadius = max(2, measure * 0.014)
        }

        /// The ring's center, for the die's shadow.
        var ringCenter: CGPoint { CGPoint(x: die.minX + die.height / 2, y: die.midY) }
        /// What the lettering keeps clear of the envelope's edges.
        var margin: CGFloat { measure * 0.085 }
        /// The room the return address has: from the margin to short of
        /// the postmark.
        var returnAddressWidth: CGFloat { die.minX - margin - measure * 0.05 }
    }

    /// The envelope at `size` points and `scale` pixels a point.
    static func image(
        letter: SendOffLetter, palette: SendOffPalette, size: CGSize, scale: CGFloat, logo: NSImage?
    ) -> CGImage? {
        let pixelsWide = Int((size.width * scale).rounded())
        let pixelsHigh = Int((size.height * scale).rounded())
        guard pixelsWide > 0, pixelsHigh > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil, width: pixelsWide, height: pixelsHigh, bitsPerComponent: 8, bytesPerRow: 0,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.scaleBy(x: scale, y: scale)
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        draw(letter: letter, palette: palette, geometry: Geometry(size: size), logo: logo, in: context)
        NSGraphicsContext.current = previous
        return context.makeImage()
    }

    private static func draw(
        letter: SendOffLetter, palette: SendOffPalette, geometry: Geometry, logo: NSImage?,
        in context: CGContext
    ) {
        let size = geometry.size
        let bounds = CGRect(origin: .zero, size: size)
        let outline = CGPath(
            roundedRect: bounds, cornerWidth: geometry.cornerRadius, cornerHeight: geometry.cornerRadius,
            transform: nil)
        context.saveGState()
        context.addPath(outline)
        context.clip()

        context.setFillColor(palette.paper.cgColor)
        context.fill(bounds)
        drawStamp(palette: palette, rect: geometry.stamp, in: context)
        drawPaperFinish(bounds: bounds, dark: palette.isDark, in: context)

        // Type scales with the envelope, within what stays readable.
        let unit = min(1.15, max(0.82, size.width / 520))
        let margin = geometry.margin
        let ink = palette.ink

        // Return address, top left: who this is from.
        // The account is named in plain type, as the identity strip
        // names it: the postmark's ring is too small to carry it alone.
        let returnWidth = geometry.returnAddressWidth
        var top = size.height - margin
        let nameFont = lettering(12.5 * unit, .semibold)
        let heading =
            letter.sender.name.isEmpty ? letter.accountName : "\(letter.accountName) · \(letter.sender.name)"
        if letter.sender.name.isEmpty || width(of: heading, in: nameFont) <= returnWidth {
            top = drawLine(
                heading, font: nameFont, color: ink, x: margin, top: top, width: returnWidth,
                truncation: .byTruncatingTail)
        } else {
            // Too long for one line: the account keeps the first to
            // itself, so its name is never the part cut short.
            top = drawLine(
                letter.accountName, font: nameFont, color: ink, x: margin, top: top, width: returnWidth,
                truncation: .byTruncatingTail)
            top = drawLine(
                letter.sender.name, font: lettering(12.5 * unit, .regular), color: ink, x: margin, top: top,
                width: returnWidth, truncation: .byTruncatingTail)
        }
        _ = drawLine(
            letter.sender.address, font: .systemFont(ofSize: 12 * unit, weight: .regular),
            color: ink.withAlphaComponent(0.82), x: margin, top: top, width: returnWidth,
            truncation: .byTruncatingMiddle)

        // Addressee, lower middle: who gets it.
        let addresseeX = size.width * 0.30
        let addresseeWidth = size.width - addresseeX - margin
        top = size.height * 0.50
        if let lead = letter.recipients.first {
            // The first recipient in full, as an envelope is addressed.
            top = drawLine(
                lead.label, font: lettering(18 * unit, .medium), color: ink, x: addresseeX, top: top,
                width: addresseeWidth, truncation: lead.name.isEmpty ? .byTruncatingMiddle : .byTruncatingTail)
            if !lead.name.isEmpty {
                top = drawLine(
                    lead.address, font: .systemFont(ofSize: 13 * unit, weight: .regular),
                    color: ink.withAlphaComponent(0.82), x: addresseeX, top: top, width: addresseeWidth,
                    truncation: .byTruncatingMiddle)
            }
            top -= 3 * unit
            // Everyone else shares one line: three lines are what fit
            // between the postmark and the subject at every size.
            let othersFont = NSFont.systemFont(ofSize: 12.5 * unit, weight: .regular)
            if let others = letter.othersLine(fits: { width(of: $0, in: othersFont) <= addresseeWidth }) {
                _ = drawLine(
                    others, font: othersFont, color: ink.withAlphaComponent(0.82), x: addresseeX, top: top,
                    width: addresseeWidth, truncation: .byTruncatingTail)
            }
        }

        // Subject, along the bottom: what it is about.
        let small = NSFont.systemFont(ofSize: 12 * unit, weight: .regular)
        let lineHeight = ceil(small.ascender - small.descender + small.leading)
        var subjectWidth = size.width - margin * 2
        if let attachments = letter.attachmentLine {
            let width = width(of: attachments, in: small)
            _ = drawLine(
                attachments, font: small, color: ink.withAlphaComponent(0.82),
                x: size.width - margin - width, top: margin + lineHeight, width: width,
                truncation: .byTruncatingTail)
            subjectWidth -= width + 16 * unit
        }
        _ = drawLine(
            letter.subjectLine, font: lettering(12.5 * unit, .medium),
            color: letter.subject.isEmpty ? ink.withAlphaComponent(0.82) : ink, x: margin,
            top: margin + lineHeight, width: subjectWidth, truncation: .byTruncatingTail)
        context.restoreGState()

        if let edge = palette.outline {
            context.addPath(
                CGPath(
                    roundedRect: bounds.insetBy(dx: 0.75, dy: 0.75), cornerWidth: geometry.cornerRadius,
                    cornerHeight: geometry.cornerRadius, transform: nil))
            context.setStrokeColor(edge.cgColor)
            context.setLineWidth(1.5)
            context.strokePath()
        }
    }

    /// Names and the subject are lettered in the system serif, as on a
    /// printed envelope; addresses stay in the interface's own face,
    /// where every character is told apart most easily.
    private static func lettering(_ size: CGFloat, _ weight: NSFont.Weight) -> NSFont {
        let plain = NSFont.systemFont(ofSize: size, weight: weight)
        guard let serif = plain.fontDescriptor.withDesign(.serif) else { return plain }
        return NSFont(descriptor: serif, size: size) ?? plain
    }

    private static func width(of string: String, in font: NSFont) -> CGFloat {
        ceil((string as NSString).size(withAttributes: [.font: font]).width)
    }

    /// Draw one line whose top edge is at `top`; answers the next line's
    /// top.
    private static func drawLine(
        _ string: String, font: NSFont, color: NSColor, x: CGFloat, top: CGFloat, width: CGFloat,
        truncation: NSLineBreakMode
    ) -> CGFloat {
        let height = ceil(font.ascender - font.descender + font.leading)
        guard !string.isEmpty, width > 8 else { return top - height }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = truncation
        (string as NSString).draw(
            with: CGRect(x: x, y: top - height, width: width, height: height),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: [.font: font, .foregroundColor: color, .paragraphStyle: paragraph])
        return top - height - 1
    }

    /// The stamp's perforation bite, and the frame its device sits in.
    private static func stampFrame(in rect: CGRect) -> (bite: CGFloat, frame: CGRect) {
        let bite = max(1.6, rect.width * 0.045)
        return (bite, rect.insetBy(dx: bite * 2.4, dy: bite * 2.4))
    }

    /// The postage stamp's paper: the account marker with perforated
    /// edges and a thin frame. What the frame holds is `stampDevice`.
    private static func drawStamp(palette: SendOffPalette, rect: CGRect, in context: CGContext) {
        context.saveGState()
        context.setFillColor(palette.stamp.cgColor)
        context.fill(rect)
        // Perforations: bites of paper along every edge.
        let (bite, frame) = stampFrame(in: rect)
        context.setFillColor(palette.paper.cgColor)
        func punch(along length: CGFloat, _ point: (CGFloat) -> CGPoint) {
            let count = max(3, Int((length / (bite * 2.9)).rounded()))
            for index in 0...count {
                let center = point(length * CGFloat(index) / CGFloat(count))
                context.fillEllipse(
                    in: CGRect(x: center.x - bite, y: center.y - bite, width: bite * 2, height: bite * 2))
            }
        }
        punch(along: rect.width) { CGPoint(x: rect.minX + $0, y: rect.minY) }
        punch(along: rect.width) { CGPoint(x: rect.minX + $0, y: rect.maxY) }
        punch(along: rect.height) { CGPoint(x: rect.minX, y: rect.minY + $0) }
        punch(along: rect.height) { CGPoint(x: rect.maxX, y: rect.minY + $0) }

        context.setStrokeColor(palette.stampInk.withAlphaComponent(0.55).cgColor)
        context.setLineWidth(0.75)
        context.stroke(frame)
        context.restoreGState()
    }

    /// The stamp's device, sized to `geometry.stamp`: the account's
    /// monogram, or its logo. It is a picture of its own because it lies
    /// above the postmark, with a clearance in the stamp's color around
    /// it. The cancellation crosses the stamp behind it, so the one
    /// character that names the account is never struck through, even
    /// where the mark is printed in the monogram's own ink.
    static func stampDevice(
        letter: SendOffLetter, palette: SendOffPalette, geometry: Geometry, scale: CGFloat, logo: NSImage?
    ) -> CGImage? {
        let size = geometry.stamp.size
        let pixelsWide = Int((size.width * scale).rounded())
        let pixelsHigh = Int((size.height * scale).rounded())
        guard pixelsWide > 0, pixelsHigh > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil, width: pixelsWide, height: pixelsHigh, bitsPerComponent: 8, bytesPerRow: 0,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.scaleBy(x: scale, y: scale)
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        defer { NSGraphicsContext.current = previous }

        let (bite, frame) = stampFrame(in: CGRect(origin: .zero, size: size))
        let clearance = max(1.5, size.width * 0.035)
        if let logo {
            let side = min(frame.width, frame.height) - bite * 2
            let place = CGRect(x: frame.midX - side / 2, y: frame.midY - side / 2, width: side, height: side)
            // A logo has no outline to follow: it gets a plate.
            context.setFillColor(palette.stamp.cgColor)
            context.fill(place.insetBy(dx: -clearance, dy: -clearance))
            logo.draw(in: place, from: .zero, operation: .sourceOver, fraction: 1)
        } else if !letter.monogram.isEmpty {
            drawMonogram(
                letter.monogram, palette: palette, frame: frame, widest: frame.width - bite * 2,
                clearance: clearance, in: context)
        }
        return context.makeImage()
    }

    private static func drawMonogram(
        _ monogram: String, palette: SendOffPalette, frame: CGRect, widest: CGFloat, clearance: CGFloat,
        in context: CGContext
    ) {
        var font = NSFont.systemFont(ofSize: frame.height * 0.46, weight: .heavy)
        let attributes: (NSFont) -> [NSAttributedString.Key: Any] = {
            [.font: $0, .foregroundColor: palette.stampInk]
        }
        var measured = (monogram as NSString).size(withAttributes: attributes(font))
        if measured.width > widest, measured.width > 0 {
            font = .systemFont(ofSize: font.pointSize * widest / measured.width, weight: .heavy)
            measured = (monogram as NSString).size(withAttributes: attributes(font))
        }
        // Capitals: center the cap height, not the line box.
        let start = CGPoint(x: frame.midX - measured.width / 2, y: frame.midY - font.capHeight / 2)
        let outline = glyphOutline(of: monogram, font: font, baselineStart: start)
        guard !outline.isEmpty else {
            // Nothing to trace (an emoji, say): set it as plain text.
            (monogram as NSString).draw(
                at: CGPoint(x: start.x, y: start.y + font.descender), withAttributes: attributes(font))
            return
        }
        context.saveGState()
        context.setLineJoin(.round)
        context.setLineWidth(clearance * 2)
        context.setStrokeColor(palette.stamp.cgColor)
        context.addPath(outline)
        context.strokePath()
        context.setFillColor(palette.stampInk.cgColor)
        context.addPath(outline)
        context.fillPath()
        context.restoreGState()
    }

    /// The outlines of `string`'s glyphs, its baseline starting at
    /// `baselineStart`.
    private static func glyphOutline(of string: String, font: NSFont, baselineStart: CGPoint) -> CGPath {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [.font: font]))
        let outline = CGMutablePath()
        for run in (CTLineGetGlyphRuns(line) as? [CTRun]) ?? [] {
            // The run's own font: a character the system font lacks
            // comes from another.
            let runFont = (CTRunGetAttributes(run) as? [NSAttributedString.Key: Any])?[.font] as? NSFont ?? font
            let count = CTRunGetGlyphCount(run)
            var glyphs = [CGGlyph](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &glyphs)
            CTRunGetPositions(run, CFRange(location: 0, length: 0), &positions)
            for index in 0..<count {
                var place = CGAffineTransform(
                    translationX: baselineStart.x + positions[index].x, y: baselineStart.y + positions[index].y)
                if let glyph = CTFontCreatePathForGlyph(runFont as CTFont, glyphs[index], &place) {
                    outline.addPath(glyph)
                }
            }
        }
        return outline
    }

    /// Paper is never one flat color: a faint grain, light from the
    /// upper left, and an edge that catches it.
    private static func drawPaperFinish(bounds: CGRect, dark: Bool, in context: CGContext) {
        if let grain {
            context.saveGState()
            context.setAlpha(dark ? 0.05 : 0.035)
            context.setBlendMode(dark ? .screen : .multiply)
            context.draw(grain, in: CGRect(x: 0, y: 0, width: 96, height: 96), byTiling: true)
            context.restoreGState()
        }
        if let space = CGColorSpace(name: CGColorSpace.sRGB),
            let light = CGGradient(
                colorsSpace: space,
                colors: [
                    CGColor(srgbRed: 1, green: 1, blue: 1, alpha: dark ? 0.05 : 0.16),
                    CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0),
                    CGColor(srgbRed: 0, green: 0, blue: 0, alpha: dark ? 0.10 : 0.045),
                ] as CFArray, locations: [0, 0.5, 1])
        {
            context.drawLinearGradient(
                light, start: CGPoint(x: bounds.minX, y: bounds.maxY),
                end: CGPoint(x: bounds.maxX, y: bounds.minY), options: [])
        }
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: dark ? 0.10 : 0.45))
        context.fill(CGRect(x: bounds.minX, y: bounds.maxY - 0.75, width: bounds.width, height: 0.75))
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: dark ? 0.30 : 0.10))
        context.fill(CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: 0.75))
    }

    /// A tile of gray noise, made once.
    private static let grain: CGImage? = {
        let side = 192
        var random = SplitMix64(seed: 0x5eed_0f_9a9e2)
        var pixels = [UInt8](repeating: 0, count: side * side)
        for index in pixels.indices { pixels[index] = UInt8(truncatingIfNeeded: random.next() >> 56) }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(
            width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: side,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }()
}

/// The compose window's content as a picture, for the letter that
/// folds.
@MainActor
enum SendOffSnapshot {
    /// `rect` of `view`, on `background` where the view itself is clear
    /// (a tinted window's header rows sit on the window's own color).
    static func capture(_ view: NSView, rect: NSRect, background: NSColor) -> CGImage? {
        guard rect.width >= 1, rect.height >= 1,
            let bitmap = view.bitmapImageRepForCachingDisplay(in: rect)
        else { return nil }
        view.cacheDisplay(in: rect, to: bitmap)
        guard let cached = bitmap.cgImage, let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil, width: cached.width, height: cached.height, bitsPerComponent: 8, bytesPerRow: 0,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        let full = CGRect(x: 0, y: 0, width: cached.width, height: cached.height)
        var fill = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            fill = (background.usingColorSpace(.sRGB) ?? .white).cgColor
        }
        context.setFillColor(fill)
        context.fill(full)
        context.draw(cached, in: full)
        return context.makeImage()
    }
}
