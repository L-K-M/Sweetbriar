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

    /// The envelope at `size` points and `scale` pixels a point, its
    /// lettering at `textScale` (see `lettering`).
    static func image(
        letter: SendOffLetter, palette: SendOffPalette, size: CGSize, scale: CGFloat, logo: NSImage?,
        textScale: CGFloat = 1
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
        draw(
            letter: letter, palette: palette, geometry: Geometry(size: size), logo: logo, textScale: textScale,
            in: context)
        NSGraphicsContext.current = previous
        return context.makeImage()
    }

    private static func draw(
        letter: SendOffLetter, palette: SendOffPalette, geometry: Geometry, logo: NSImage?,
        textScale: CGFloat, in context: CGContext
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

        for line in lettering(letter: letter, palette: palette, geometry: geometry, textScale: textScale) {
            draw(line)
        }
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

    /// One line of the envelope's lettering, placed: its line box in
    /// points from the envelope's bottom-left corner.
    struct Line: Equatable {
        /// What the line says, which also decides what gives way first
        /// when the lettering doesn't fit.
        enum Role: Equatable {
            case account, sender, senderAddress, lead, leadAddress, others, attachments, subject
        }

        var role: Role
        var text: String
        var font: NSFont
        var color: NSColor
        var frame: CGRect
        var truncation: NSLineBreakMode
    }

    /// The system text size over its default: 1 at the default, more
    /// for larger text, never less (spec/08 "Sending").
    static func textScale(bodyPointSize: CGFloat) -> CGFloat {
        min(1.5, max(1, bodyPointSize / 13))
    }

    /// The envelope's lettering: who it is from at the top left, who
    /// gets it in the lower middle, and the subject along the bottom.
    /// Type scales with the envelope, within what stays readable, and
    /// with `textScale`. Lines never overlap each other, the stamp or the
    /// postmark: when they would, the other recipients' line goes first,
    /// then the type steps back toward the default size, then the
    /// addressee's and the sender's addresses go.
    static func lettering(
        letter: SendOffLetter, palette: SendOffPalette, geometry: Geometry, textScale: CGFloat = 1
    ) -> [Line] {
        let scale = max(1, textScale)
        let usual = min(1.15, max(0.82, geometry.size.width / 520))
        let largest = min(1.15, max(0.82, geometry.size.width / (520 * scale))) * scale
        var units: [CGFloat] = []
        var unit = largest
        while unit > usual + 0.001 {
            units.append(unit)
            unit *= 0.95
        }
        units.append(usual)
        typealias Attempt = (unit: CGFloat, dropping: Set<Line.Role>)
        var tries: [Attempt] = []
        for unit in units {
            tries.append((unit, []))
            tries.append((unit, [.others]))
        }
        tries.append((usual, [.others, .leadAddress]))
        tries.append((usual, [.others, .leadAddress, .senderAddress]))
        var lines: [Line] = []
        for attempt in tries {
            lines = place(letter, palette: palette, geometry: geometry, unit: attempt.unit, dropping: attempt.dropping)
            if fits(lines, geometry: geometry) { return lines }
        }
        return lines
    }

    /// Whether every line lies on the envelope, clear of the stamp, the
    /// postmark and every other line.
    static func fits(_ lines: [Line], geometry: Geometry) -> Bool {
        let bounds = CGRect(origin: .zero, size: geometry.size)
        for (index, line) in lines.enumerated() {
            guard bounds.contains(line.frame), !line.frame.intersects(geometry.stamp),
                !line.frame.intersects(geometry.die)
            else { return false }
            for other in lines[(index + 1)...] where line.frame.intersects(other.frame) { return false }
        }
        return true
    }

    private static func place(
        _ letter: SendOffLetter, palette: SendOffPalette, geometry: Geometry, unit: CGFloat,
        dropping: Set<Line.Role>
    ) -> [Line] {
        let size = geometry.size
        let margin = geometry.margin
        let ink = palette.ink
        let soft = ink.withAlphaComponent(0.82)
        var lines: [Line] = []
        var top = size.height - margin
        func add(
            _ role: Line.Role, _ text: String, _ font: NSFont, _ color: NSColor, x: CGFloat, width: CGFloat,
            _ truncation: NSLineBreakMode
        ) {
            let height = lineHeight(font)
            defer { top -= height + 1 }
            guard !text.isEmpty, width > 8 else { return }
            lines.append(
                Line(
                    role: role, text: text, font: font, color: color,
                    frame: CGRect(x: x, y: top - height, width: width, height: height), truncation: truncation))
        }

        // Return address, top left: who this is from. The account is
        // named in plain type, as the identity strip names it: the
        // postmark's ring is too small to carry it alone.
        let returnWidth = geometry.returnAddressWidth
        let nameFont = lettering(12.5 * unit, .semibold)
        let account = BidiText.isolated(letter.accountName)
        let sender = BidiText.isolated(letter.sender.name)
        let heading = letter.sender.name.isEmpty ? account : "\(account) · \(sender)"
        if letter.sender.name.isEmpty || width(of: heading, in: nameFont) <= returnWidth {
            add(.account, heading, nameFont, ink, x: margin, width: returnWidth, .byTruncatingTail)
        } else {
            // Too long for one line: the account keeps the first to
            // itself, so its name is never the part cut short.
            add(.account, account, nameFont, ink, x: margin, width: returnWidth, .byTruncatingTail)
            add(.sender, sender, lettering(12.5 * unit, .regular), ink, x: margin, width: returnWidth, .byTruncatingTail)
        }
        if !dropping.contains(.senderAddress) {
            add(
                .senderAddress, letter.sender.address, .systemFont(ofSize: 12 * unit, weight: .regular), soft,
                x: margin, width: returnWidth, .byTruncatingMiddle)
        }

        // Addressee, lower middle: who gets it.
        let addresseeX = size.width * 0.30
        let addresseeWidth = size.width - addresseeX - margin
        top = size.height * 0.50
        if let lead = letter.recipients.first {
            // The first recipient in full, as an envelope is addressed.
            add(
                .lead, lead.printedLabel, lettering(18 * unit, .medium), ink, x: addresseeX, width: addresseeWidth,
                lead.name.isEmpty ? .byTruncatingMiddle : .byTruncatingTail)
            if !lead.name.isEmpty, !dropping.contains(.leadAddress) {
                add(
                    .leadAddress, lead.address, .systemFont(ofSize: 13 * unit, weight: .regular), soft,
                    x: addresseeX, width: addresseeWidth, .byTruncatingMiddle)
            }
            top -= 3 * unit
            // Everyone else shares one line: three lines are what fit
            // between the postmark and the subject at every size.
            let othersFont = NSFont.systemFont(ofSize: 12.5 * unit, weight: .regular)
            if !dropping.contains(.others),
                let others = letter.othersLine(fits: { width(of: $0, in: othersFont) <= addresseeWidth })
            {
                add(.others, others, othersFont, soft, x: addresseeX, width: addresseeWidth, .byTruncatingTail)
            }
        }

        // Subject, along the bottom: what it is about.
        let small = NSFont.systemFont(ofSize: 12 * unit, weight: .regular)
        let bottomRow = margin + lineHeight(small)
        var subjectWidth = size.width - margin * 2
        if let attachments = letter.attachmentLine {
            let wide = width(of: attachments, in: small)
            top = bottomRow
            add(.attachments, attachments, small, soft, x: size.width - margin - wide, width: wide, .byTruncatingTail)
            subjectWidth -= wide + 16 * unit
        }
        top = bottomRow
        add(
            .subject, letter.subjectLine, lettering(12.5 * unit, .medium), letter.subject.isEmpty ? soft : ink,
            x: margin, width: subjectWidth, .byTruncatingTail)
        return lines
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

    private static func lineHeight(_ font: NSFont) -> CGFloat {
        ceil(font.ascender - font.descender + font.leading)
    }

    /// Draw one placed line. Every line starts at its box's left edge,
    /// so the address block keeps one edge whatever script each line is
    /// in; a right-to-left line keeps its own direction within it, and
    /// is shortened at its own end.
    private static func draw(_ line: Line) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = line.truncation
        paragraph.alignment = .left
        paragraph.baseWritingDirection = .natural
        (line.text as NSString).draw(
            with: line.frame, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: [.font: line.font, .foregroundColor: line.color, .paragraphStyle: paragraph])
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
