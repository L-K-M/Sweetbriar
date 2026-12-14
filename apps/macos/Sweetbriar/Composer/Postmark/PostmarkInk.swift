// The postmark (docs/design/postmark.md): the die that names the
// sending account, and how its ink dries over the undo window. The die
// is drawn once per send into a coverage bitmap; everything after that
// is arithmetic on bytes, so it can be tested without a window.

import AppKit

/// The words on the die.
struct PostmarkText: Equatable {
    /// The account's name, on the upper arc.
    var top: String
    /// The sending address's domain, on the lower arc; may be empty.
    var bottom: String
    /// "22:24", above the date.
    var time: String
    /// "13 DEC", across the middle.
    var day: String
    /// "2026", below the date.
    var year: String

    init(top: String, bottom: String, time: String, day: String, year: String) {
        self.top = top
        self.bottom = bottom
        self.time = time
        self.day = day
        self.year = year
    }

    init(letter: SendOffLetter, locale: Locale = .current, timeZone: TimeZone = .current) {
        func format(_ template: String) -> String {
            let formatter = DateFormatter()
            formatter.locale = locale
            formatter.timeZone = timeZone
            formatter.setLocalizedDateFormatFromTemplate(template)
            return formatter.string(from: letter.struckAt)
        }
        self.init(
            top: letter.accountName.uppercased(with: locale),
            bottom: letter.senderDomain.uppercased(with: locale),
            time: format("jm"), day: format("dMMM").uppercased(with: locale), year: format("y"))
    }
}

/// One byte of ink per pixel, rows from the top: 255 where the die
/// printed.
struct InkCoverage: Equatable {
    var width: Int
    var height: Int
    var bytes: [UInt8]
}

/// Draws the die: a ring with the account's name around it, the date in
/// its middle, and the cancellation running off to the right across the
/// stamp.
@MainActor
enum PostmarkDie {
    /// What cancels the stamp. Two accounts whose colors look alike to
    /// someone still differ in the shape of their mark.
    enum Cancellation: Equatable { case waves, bars }

    /// The die's width over its height. The ring's diameter is the
    /// height.
    nonisolated static let aspect: CGFloat = 2.3

    /// Stable for one account name.
    static func cancellation(for accountName: String) -> Cancellation {
        SendOffLetter.seed(for: accountName) % 2 == 0 ? .waves : .bars
    }

    /// The die's ink at `height` points tall and `scale` pixels a point.
    static func coverage(
        text: PostmarkText, cancellation: Cancellation, height: CGFloat, scale: CGFloat
    ) -> InkCoverage? {
        let pixelsHigh = Int((height * scale).rounded())
        let pixelsWide = Int((height * aspect * scale).rounded())
        guard pixelsHigh > 0, pixelsWide > 0,
            let context = CGContext(
                data: nil, width: pixelsWide, height: pixelsHigh, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: pixelsWide, height: pixelsHigh))
        context.scaleBy(x: scale, y: scale)
        context.setFillColor(gray: 1, alpha: 1)
        context.setStrokeColor(gray: 1, alpha: 1)
        context.setLineCap(.round)

        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        draw(text: text, cancellation: cancellation, diameter: height, in: context)
        NSGraphicsContext.current = previous

        guard let data = context.data else { return nil }
        let rowBytes = context.bytesPerRow
        let source = data.bindMemory(to: UInt8.self, capacity: rowBytes * pixelsHigh)
        var bytes = [UInt8](repeating: 0, count: pixelsWide * pixelsHigh)
        for row in 0..<pixelsHigh {
            for column in 0..<pixelsWide {
                bytes[row * pixelsWide + column] = source[row * rowBytes + column]
            }
        }
        return InkCoverage(width: pixelsWide, height: pixelsHigh, bytes: bytes)
    }

    private static func draw(
        text: PostmarkText, cancellation: Cancellation, diameter: CGFloat, in context: CGContext
    ) {
        let center = CGPoint(x: diameter / 2, y: diameter / 2)
        // A heavy outer ring and a fine inner one: the heavy ring holds
        // the most ink and is the last of the mark to dry.
        let outerWidth = max(1.8, diameter * 0.040)
        let innerWidth = max(1, diameter * 0.016)
        let outer = diameter / 2 - outerWidth / 2 - 0.5
        let inner = outer * 0.60

        context.setLineWidth(outerWidth)
        context.strokeEllipse(in: CGRect(x: center.x - outer, y: center.y - outer, width: outer * 2, height: outer * 2))
        context.setLineWidth(innerWidth)
        context.strokeEllipse(in: CGRect(x: center.x - inner, y: center.y - inner, width: inner * 2, height: inner * 2))

        // The words sit in the band between the two rings.
        let band = outer - inner - outerWidth / 2 - innerWidth / 2
        let bandStart = inner + innerWidth / 2
        let nameSpan = drawRingText(
            text.top, size: diameter * 0.105, weight: .bold, center: center, bandStart: bandStart, band: band,
            upper: true, widest: .pi * 0.86, in: context)
        if !text.bottom.isEmpty {
            // The domain takes the arc the name leaves, short of
            // touching it: a short name gives a long domain its room.
            let room = 2 * CGFloat.pi - nameSpan - Self.ringGap * 2
            drawRingText(
                text.bottom, size: diameter * 0.082, weight: .semibold, center: center, bandStart: bandStart,
                band: band, upper: false, widest: min(.pi * 1.4, max(.pi * 0.8, room)), in: context)
        }

        // Time, date and year, stacked in the middle.
        let dayFont = dieFont(diameter * 0.150, .heavy)
        let smallFont = dieFont(diameter * 0.092, .semibold)
        let widest = inner * 2 - innerWidth - diameter * 0.06
        drawCentered(text.day, font: dayFont, at: CGPoint(x: center.x, y: center.y), widest: widest)
        drawCentered(
            text.time, font: smallFont, at: CGPoint(x: center.x, y: center.y + diameter * 0.135), widest: widest * 0.8)
        drawCentered(
            text.year, font: smallFont, at: CGPoint(x: center.x, y: center.y - diameter * 0.135), widest: widest * 0.8)

        // The cancellation: five waves, or six bars, off to the right.
        let start = diameter + diameter * 0.07
        let end = diameter * aspect - outerWidth
        let spread = diameter * 0.56
        context.setLineWidth(max(1.4, diameter * 0.028))
        switch cancellation {
        case .waves:
            let lines = 5
            let amplitude = diameter * 0.030
            let wavelength = diameter * 0.26
            for line in 0..<lines {
                let y = center.y - spread / 2 + spread * CGFloat(line) / CGFloat(lines - 1)
                context.beginPath()
                var x = start
                context.move(to: CGPoint(x: x, y: y))
                while x < end {
                    x = min(end, x + 1)
                    let phase = (x - start) / wavelength * 2 * .pi
                    context.addLine(to: CGPoint(x: x, y: y + sin(phase) * amplitude))
                }
                context.strokePath()
            }
        case .bars:
            let lines = 6
            for line in 0..<lines {
                let y = center.y - spread / 2 + spread * CGFloat(line) / CGFloat(lines - 1)
                context.beginPath()
                context.move(to: CGPoint(x: start, y: y))
                context.addLine(to: CGPoint(x: end, y: y))
                context.strokePath()
            }
        }
    }

    /// The least arc, in radians, between the name and the domain at
    /// each side of the ring.
    private static let ringGap: CGFloat = 0.42

    /// Condensed capitals, as a die is cut.
    private static func dieFont(_ size: CGFloat, _ weight: NSFont.Weight) -> NSFont {
        NSFont.systemFont(ofSize: size, weight: weight, width: .condensed)
    }

    private static func attributes(_ font: NSFont) -> [NSAttributedString.Key: Any] {
        [.font: font, .foregroundColor: NSColor.white]
    }

    /// One line centered on `point`, shrunk to fit `widest`.
    private static func drawCentered(_ string: String, font: NSFont, at point: CGPoint, widest: CGFloat) {
        guard !string.isEmpty else { return }
        var font = font
        var size = (string as NSString).size(withAttributes: attributes(font))
        if size.width > widest, size.width > 0 {
            font = dieFont(font.pointSize * widest / size.width, .semibold)
            size = (string as NSString).size(withAttributes: attributes(font))
        }
        // Capitals and digits: center the cap height, not the line box.
        let baseline = point.y - font.capHeight / 2
        (string as NSString).draw(
            at: CGPoint(x: point.x - size.width / 2, y: baseline + font.descender),
            withAttributes: attributes(font))
    }

    /// Text along the ring. The upper arc reads clockwise with its feet
    /// toward the center; the lower arc reads left to right with its
    /// head toward the center. A text too long for `widest` radians is
    /// set smaller, down to 60%, and then cut with an ellipsis. Answers
    /// the arc the text took, in radians.
    @discardableResult
    private static func drawRingText(
        _ string: String, size: CGFloat, weight: NSFont.Weight, center: CGPoint, bandStart: CGFloat,
        band: CGFloat, upper: Bool, widest: CGFloat, in context: CGContext
    ) -> CGFloat {
        guard !string.isEmpty else { return 0 }
        var font = dieFont(size, weight)
        func ring(_ font: NSFont) -> (radius: CGFloat, measured: CGFloat) {
            let inset = (band - font.capHeight) / 2
            let radius = upper ? bandStart + inset : bandStart + band - inset
            // Measure the span where the glyphs are narrowest packed: at
            // their inner edge.
            return (radius, upper ? radius : radius - font.capHeight)
        }
        var placed = ring(font)
        var line = ringLine(string, font: font)
        var span = line.width / max(1, placed.measured)
        if span > widest {
            font = dieFont(max(size * 0.6, size * widest / span), weight)
            placed = ring(font)
            line = ringLine(string, font: font)
            span = line.width / max(1, placed.measured)
        }
        if span > widest {
            line = line.truncated(to: widest * placed.measured, font: font)
            span = line.width / max(1, placed.measured)
        }

        // Glyphs are drawn straight into the die's context, in its one
        // ink, with no text matrix left over from the date's drawing.
        context.setFillColor(gray: 1, alpha: 1)
        context.textMatrix = .identity
        for glyph in line.glyphs {
            // The glyph's middle, in radians from the top (or bottom) of
            // the ring.
            let angle = (glyph.x + glyph.advance / 2 - line.width / 2) / max(1, placed.measured)
            context.saveGState()
            if upper {
                context.translateBy(
                    x: center.x + placed.radius * sin(angle), y: center.y + placed.radius * cos(angle))
                context.rotate(by: -angle)
            } else {
                context.translateBy(
                    x: center.x + placed.radius * sin(angle), y: center.y - placed.radius * cos(angle))
                context.rotate(by: angle)
            }
            var id = glyph.id
            var origin = CGPoint(x: -glyph.advance / 2, y: 0)
            CTFontDrawGlyphs(glyph.font, &id, &origin, 1, context)
            context.restoreGState()
        }
        return span
    }

    /// A ring's text, shaped and ordered as one line: each glyph with
    /// its left edge along the line, in the order it is seen. A name in
    /// a right-to-left script reads in its own direction, and letters
    /// that join stay joined, as they would not if each character were
    /// set alone.
    struct RingLine {
        struct Glyph {
            var id: CGGlyph
            var font: CTFont
            var x: CGFloat
            var advance: CGFloat
            /// Where in the string the glyph came from, in UTF-16 units.
            var stringIndex: Int
        }

        var line: CTLine
        var glyphs: [Glyph]
        var width: CGFloat

        init(_ line: CTLine, font: NSFont) {
            self.line = line
            width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            var glyphs: [Glyph] = []
            for run in (CTLineGetGlyphRuns(line) as? [CTRun]) ?? [] {
                // The run's own font: a character the die's face lacks
                // comes from another.
                let runFont = (CTRunGetAttributes(run) as? [NSAttributedString.Key: Any])?[.font] as? NSFont ?? font
                let count = CTRunGetGlyphCount(run)
                var ids = [CGGlyph](repeating: 0, count: count)
                var positions = [CGPoint](repeating: .zero, count: count)
                var advances = [CGSize](repeating: .zero, count: count)
                var indices = [CFIndex](repeating: 0, count: count)
                CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &ids)
                CTRunGetPositions(run, CFRange(location: 0, length: 0), &positions)
                CTRunGetAdvances(run, CFRange(location: 0, length: 0), &advances)
                CTRunGetStringIndices(run, CFRange(location: 0, length: 0), &indices)
                for index in 0..<count {
                    glyphs.append(
                        Glyph(
                            id: ids[index], font: runFont as CTFont, x: positions[index].x,
                            advance: advances[index].width,
                            stringIndex: indices[index]))
                }
            }
            // Runs come in visual order already; within one, glyphs keep
            // their positions, which is the order they are seen in.
            self.glyphs = glyphs.sorted { $0.x < $1.x }
        }

        /// The line cut with an ellipsis at its end to fit `width` points.
        func truncated(to width: CGFloat, font: NSFont) -> RingLine {
            let token = CTLineCreateWithAttributedString(
                NSAttributedString(string: "…", attributes: [.font: font]))
            guard let cut = CTLineCreateTruncatedLine(line, Double(width), .end, token) else { return self }
            return RingLine(cut, font: font)
        }
    }

    /// `string` set for the ring in `font`. Latin capitals are tracked
    /// out as a die is cut; a right-to-left script is set as it is
    /// written, since spacing would pull joined letters apart.
    static func ringLine(_ string: String, font: NSFont) -> RingLine {
        let text = NSMutableAttributedString(string: string, attributes: [.font: font])
        let length = (string as NSString).length
        if !BidiText.containsRightToLeft(string), length > 0 {
            // Between letters only: none after the last.
            let last = (string as NSString).rangeOfComposedCharacterSequence(at: length - 1).location
            text.addAttribute(.kern, value: font.pointSize * 0.09, range: NSRange(location: 0, length: last))
        }
        return RingLine(CTLineCreateWithAttributedString(text), font: font)
    }
}

/// What one strike left on the paper: the ink while wet, the ink once
/// dry, and the order in which it dries. Thin strokes hold little ink
/// and dry first; the heavy ring dries last.
struct InkPlate: Equatable {
    /// How many steps the drying takes. Each band fades on its own, so
    /// more bands make a smoother front.
    static let bandCount = 14
    /// Ink below this is antialiasing fringe, not a stroke.
    private static let inked: UInt8 = 24
    /// How much of a stroke's ink is left once it has dried, on
    /// average: the plate thins it, unevenly (measured on the
    /// cancellation's lines, which are what crosses the stamp). Dry is
    /// how the mark ends up, so its contrast is judged at this strength.
    static let driedStrength: CGFloat = 0.68

    let width: Int
    let height: Int
    /// Wet ink: everything the die printed, solid.
    let wet: [UInt8]
    /// Dry ink: thinner, uneven where the die pressed lightly, with
    /// specks of paper showing through.
    let dry: [UInt8]
    /// The band each pixel dries in, 0 first.
    let band: [UInt8]

    init(coverage: InkCoverage, ringDiameter: Int, seed: UInt64) {
        width = coverage.width
        height = coverage.height
        wet = coverage.bytes
        let count = width * height
        guard count > 0, coverage.bytes.count == count else {
            dry = coverage.bytes
            band = [UInt8](repeating: 0, count: coverage.bytes.count)
            return
        }

        // How much ink lies around each pixel: the die's coverage,
        // blurred over about the width of its heaviest stroke. A fine
        // stroke fills little of that and dries early; so do the edges
        // of a heavy one, which thins as it dries.
        let radius = max(1, ringDiameter / 36)
        let mass = Self.boxBlur(coverage.bytes, width: width, height: height, radius: radius)
        let heaviest = max(1, mass.max() ?? 1)
        let cell = max(4, ringDiameter / 9)

        var order = [Float](repeating: 0, count: count)
        var dried = [UInt8](repeating: 0, count: count)
        for y in 0..<height {
            for x in 0..<width {
                let index = y * width + x
                let ink = coverage.bytes[index]
                guard ink > 0 else { continue }
                let weight = Float(mass[index]) / Float(heaviest)
                let drift = Self.smoothNoise(x, y, cell: cell, seed: seed)
                let grain = Self.noise(x, y, seed: seed ^ 0x5bd1_e995)
                order[index] = 0.80 * weight + 0.14 * drift + 0.06 * grain

                // Dry ink keeps most of its strength, less where the die
                // pressed lightly, and loses a speck here and there.
                let pressure = 0.80 + 0.20 * Self.smoothNoise(x, y, cell: cell * 2, seed: seed ^ 0xa24b_aed4)
                let speck: Float = Self.noise(x, y, seed: seed ^ 0x9fb2_1c65) < 0.055 ? 0.3 : 1
                let kept = Float(ink) * 0.86 * pressure * speck * (0.86 + 0.14 * weight)
                dried[index] = UInt8(max(0, min(255, kept.rounded())))
            }
        }
        dry = dried
        band = Self.bands(order: order, ink: coverage.bytes)
    }

    /// Split the inked pixels into bands of equal area by drying order,
    /// so the ink dries at an even pace through the whole hold.
    private static func bands(order: [Float], ink: [UInt8]) -> [UInt8] {
        let bins = 1024
        var histogram = [Int](repeating: 0, count: bins)
        var total = 0
        for index in order.indices where ink[index] > inked {
            histogram[min(bins - 1, Int(order[index] * Float(bins)))] += 1
            total += 1
        }
        var bandOfBin = [UInt8](repeating: 0, count: bins)
        var seen = 0
        for bin in 0..<bins {
            let share = total > 0 ? Float(seen) / Float(total) : 0
            bandOfBin[bin] = UInt8(min(bandCount - 1, Int(share * Float(bandCount))))
            seen += histogram[bin]
        }
        var result = [UInt8](repeating: 0, count: order.count)
        for index in order.indices where ink[index] > 0 {
            result[index] = bandOfBin[min(bins - 1, Int(order[index] * Float(bins)))]
        }
        return result
    }

    /// A box blur in two passes of running sums.
    private static func boxBlur(_ bytes: [UInt8], width: Int, height: Int, radius: Int) -> [Int32] {
        var horizontal = [Int32](repeating: 0, count: bytes.count)
        for y in 0..<height {
            var sum: Int32 = 0
            let row = y * width
            for x in -radius..<width {
                let entering = x + radius
                if entering < width { sum += Int32(bytes[row + entering]) }
                let leaving = x - radius - 1
                if leaving >= 0 { sum -= Int32(bytes[row + leaving]) }
                if x >= 0 { horizontal[row + x] = sum }
            }
        }
        var result = [Int32](repeating: 0, count: bytes.count)
        for x in 0..<width {
            var sum: Int32 = 0
            for y in -radius..<height {
                let entering = y + radius
                if entering < height { sum += horizontal[entering * width + x] }
                let leaving = y - radius - 1
                if leaving >= 0 { sum -= horizontal[leaving * width + x] }
                if y >= 0 { result[y * width + x] = sum }
            }
        }
        return result
    }

    /// A value in 0..<1 for one pixel.
    private static func noise(_ x: Int, _ y: Int, seed: UInt64) -> Float {
        var hash = UInt64(truncatingIfNeeded: x) &* 0x9e37_79b9_7f4a_7c15
        hash ^= UInt64(truncatingIfNeeded: y) &* 0xc2b2_ae3d_27d4_eb4f
        hash ^= seed
        hash ^= hash >> 29
        hash = hash &* 0xbf58_476d_1ce4_e5b9
        hash ^= hash >> 32
        return Float(hash >> 40) / Float(1 << 24)
    }

    /// Noise that changes over `cell` pixels, blended between corners.
    private static func smoothNoise(_ x: Int, _ y: Int, cell: Int, seed: UInt64) -> Float {
        let column = x / cell
        let row = y / cell
        let fx = Float(x % cell) / Float(cell)
        let fy = Float(y % cell) / Float(cell)
        let sx = fx * fx * (3 - 2 * fx)
        let sy = fy * fy * (3 - 2 * fy)
        let top = noise(column, row, seed: seed) * (1 - sx) + noise(column + 1, row, seed: seed) * sx
        let bottom = noise(column, row + 1, seed: seed) * (1 - sx) + noise(column + 1, row + 1, seed: seed) * sx
        return top * (1 - sy) + bottom * sy
    }

    /// The part of the mark that takes another ink: the pixels that
    /// land on the stamp, when the paper's ink would not show there.
    struct Overprint {
        /// One flag per pixel, in the plate's order.
        var mask: [Bool]
        var color: NSColor
    }

    /// Which pixels land on `stamp` when the die, `dieSize` points in
    /// size, comes down centered on `center` and turned by `angle`
    /// radians counter-clockwise. `stamp` and `center` are in the
    /// envelope's coordinates, which run upward; the plate's rows run
    /// from the top.
    func mask(over stamp: CGRect, dieSize: CGSize, center: CGPoint, angle: CGFloat) -> [Bool] {
        var result = [Bool](repeating: false, count: width * height)
        guard width > 0, height > 0 else { return result }
        let cosine = cos(angle)
        let sine = sin(angle)
        for row in 0..<height {
            let v = dieSize.height / 2 - (CGFloat(row) + 0.5) / CGFloat(height) * dieSize.height
            for column in 0..<width {
                let u = (CGFloat(column) + 0.5) / CGFloat(width) * dieSize.width - dieSize.width / 2
                let point = CGPoint(x: center.x + u * cosine - v * sine, y: center.y + u * sine + v * cosine)
                result[row * width + column] = stamp.contains(point)
            }
        }
        return result
    }

    /// The ink of one drying band while it is still wet, in `color`.
    func wetImage(band wanted: Int, color: NSColor, overprint: Overprint? = nil) -> CGImage? {
        var alpha = [UInt8](repeating: 0, count: wet.count)
        for index in wet.indices where band[index] == UInt8(wanted) { alpha[index] = wet[index] }
        return Self.image(alpha: alpha, width: width, height: height, color: color, overprint: overprint)
    }

    /// All the ink once dry, in `color`.
    func dryImage(color: NSColor, overprint: Overprint? = nil) -> CGImage? {
        Self.image(alpha: dry, width: width, height: height, color: color, overprint: overprint)
    }

    /// A premultiplied sRGB image of `color` through `alpha`, and of
    /// the overprint's color where its mask is set.
    static func image(
        alpha: [UInt8], width: Int, height: Int, color: NSColor, overprint: Overprint? = nil
    ) -> CGImage? {
        guard width > 0, height > 0, alpha.count == width * height,
            let srgb = color.usingColorSpace(.sRGB),
            let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }
        func parts(_ color: NSColor) -> (red: Float, green: Float, blue: Float, opacity: Float) {
            (
                Float(color.redComponent), Float(color.greenComponent), Float(color.blueComponent),
                Float(color.alphaComponent)
            )
        }
        let plain = parts(srgb)
        var over = plain
        var mask: [Bool]?
        if let overprint, overprint.mask.count == alpha.count,
            let second = overprint.color.usingColorSpace(.sRGB)
        {
            over = parts(second)
            mask = overprint.mask
        }
        // A color a hair outside sRGB must not overflow a byte.
        func byte(_ value: Float) -> UInt8 { UInt8(max(0, min(255, value.rounded()))) }
        var pixels = [UInt8](repeating: 0, count: alpha.count * 4)
        for index in alpha.indices where alpha[index] > 0 {
            let ink = mask?[index] == true ? over : plain
            let a = Float(alpha[index]) * ink.opacity
            pixels[index * 4] = byte(ink.red * a)
            pixels[index * 4 + 1] = byte(ink.green * a)
            pixels[index * 4 + 2] = byte(ink.blue * a)
            pixels[index * 4 + 3] = byte(a)
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
