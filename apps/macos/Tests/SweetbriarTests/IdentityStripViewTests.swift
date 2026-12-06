import AppKit
import SweetbriarBridge
import Testing

#if canImport(Sweetbriar)
    @testable import Sweetbriar
#endif

@Suite("Identity strip primitive") @MainActor
struct IdentityStripViewTests {
    private let label = "Work · Alex Example <alex@company.example>"

    private func makeView(width: CGFloat = 600) -> IdentityStripView {
        let view = IdentityStripView(frame: NSRect(x: 0, y: 0, width: width, height: 32))
        view.contrastOptions = { (false, false) }
        view.content = .identity(label: label, monogram: "W", tokens: sampleAccount.tokens)
        view.setFrameSize(NSSize(width: width, height: view.intrinsicContentSize.height))
        return view
    }

    @Test func oneAccessibleElementContainsTheFullIdentity() {
        let view = makeView()
        #expect(view.isAccessibilityElement())
        #expect(view.accessibilityRole() == .staticText)
        #expect(view.accessibilityLabel() == "W · \(label)")
        #expect(view.accessibilityChildren()?.isEmpty != false)
        view.content = .unavailable(label: "Sending identity unavailable")
        #expect(view.accessibilityLabel() == "Sending identity unavailable")
    }

    @Test func canonicallyEquivalentChangesKeepExactAccessibilityBytes() {
        let composed = "é"
        let decomposed = "e\u{301}"
        #expect(composed == decomposed)
        let view = makeView()
        let pairs: [(IdentityStripView.Content, IdentityStripView.Content, String)] = [
            (
                .identity(label: composed, monogram: "W", tokens: sampleAccount.tokens),
                .identity(label: decomposed, monogram: "W", tokens: sampleAccount.tokens), "W · \(decomposed)"
            ),
            (
                .identity(label: "Work", monogram: composed, tokens: sampleAccount.tokens),
                .identity(label: "Work", monogram: decomposed, tokens: sampleAccount.tokens),
                "\(decomposed) · Work"
            ),
            (.unavailable(label: composed), .unavailable(label: decomposed), decomposed),
        ]
        for (old, new, expected) in pairs {
            view.content = old
            view.content = new
            #expect(Array((view.accessibilityLabel() ?? "").utf8) == Array(expected.utf8))
        }
    }

    @Test func displayOptionNotificationsInvalidateExistingViews() async throws {
        let view = makeView()
        let window = NSWindow(
            contentRect: view.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(view)
        defer { window.close() }
        view.needsDisplay = true
        #expect(view.needsDisplay, "the fixture must support invalidation")
        view.needsDisplay = false
        NSWorkspace.shared.notificationCenter.post(
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        for _ in 0..<100 where !view.needsDisplay {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(view.needsDisplay)
    }

    @Test func narrowAndLargeTextGrowWithoutLosingTheAddress() {
        let view = makeView(width: 600)
        let wide = view.intrinsicContentSize.height
        #expect(wide >= 32)
        view.setFrameSize(NSSize(width: 120, height: wide))
        let narrow = view.intrinsicContentSize.height
        #expect(narrow > wide)
        #expect(view.accessibilityLabel()?.contains("alex@company.example") == true)
        view.textFont = .systemFont(ofSize: 26)
        let large = view.intrinsicContentSize.height
        #expect(large > narrow)
        view.setFrameSize(NSSize(width: 600, height: large))
        #expect(view.intrinsicContentSize.height < large)
    }

    @Test func longAddressDrawsAcrossMultipleLinesAtNarrowWidth() throws {
        let view = makeView(width: 120)
        view.appearance = NSAppearance(named: .aqua)
        let bitmap = try render(view)
        var rows: [Int] = []
        for y in 0..<bitmap.pixelsHigh {
            var ink = false
            for x in 48..<bitmap.pixelsWide {
                if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                    color.redComponent < 0.2 && color.greenComponent < 0.2 && color.blueComponent < 0.2
                {
                    ink = true
                    break
                }
            }
            if ink { rows.append(y) }
        }
        let first = try #require(rows.first)
        let last = try #require(rows.last)
        #expect(last - first > Int(view.textFont.pointSize * 2))
    }

    @Test func anEmptyMonogramDoesNotReserveOrOutlineAnEmptyMark() throws {
        let view = makeView(width: 120)
        view.content = .identity(label: label, monogram: "", tokens: sampleAccount.tokens)
        let identityHeight = view.intrinsicContentSize.height
        #expect(view.accessibilityLabel() == label)
        view.content = .unavailable(label: label)
        #expect(view.intrinsicContentSize.height == identityHeight)
        var tokens = sampleAccount.tokens
        tokens.light.outlineSrgb = "#ff0000"
        view.content = .identity(label: label, monogram: "", tokens: tokens)
        view.setFrameSize(NSSize(width: 120, height: view.intrinsicContentSize.height))
        view.appearance = NSAppearance(named: .aqua)
        view.contrastOptions = { (false, true) }
        let bitmap = try render(view)
        var redInside = 0
        for x in 5..<40 {
            for y in 3..<(bitmap.pixelsHigh - 3) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if color.redComponent > 0.8 && color.greenComponent < 0.2 && color.blueComponent < 0.2 {
                    redInside += 1
                }
            }
        }
        #expect(redInside == 0)
    }

    @Test func aLongStoredSymbolWrapsInsteadOfBeingClipped() throws {
        let view = makeView(width: 150)
        let initialHeight = view.intrinsicContentSize.height
        let symbol = String(repeating: "M", count: 30)
        view.content = .identity(label: label, monogram: symbol, tokens: sampleAccount.tokens)
        let height = view.intrinsicContentSize.height
        #expect(height > initialHeight)
        #expect(view.accessibilityLabel()?.contains(symbol) == true)
        view.setFrameSize(NSSize(width: 150, height: height))
        view.appearance = NSAppearance(named: .aqua)
        let bitmap = try render(view)
        var rows: [Int] = []
        for y in 0..<bitmap.pixelsHigh {
            for x in 8..<48 {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if color.blueComponent > color.redComponent + 0.1 {
                    rows.append(y)
                    break
                }
            }
        }
        let first = try #require(rows.first)
        let last = try #require(rows.last)
        #expect(last - first > Int(view.textFont.pointSize * 2))
    }

    @Test(arguments: [
        NSAppearance.Name.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua,
    ])
    func actualStripFillUsesTheResolvedLightOrDarkToken(_ name: NSAppearance.Name) throws {
        let view = makeView()
        view.appearance = NSAppearance(named: name)
        let bitmap = try render(view)
        let pixel = try #require(
            bitmap.colorAt(x: bitmap.pixelsWide - 8, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        let dark = name == .darkAqua || name == .accessibilityHighContrastDarkAqua
        #expect(dark ? pixel.redComponent < 0.02 : pixel.redComponent > 0.98)
        #expect(pixel.alphaComponent > 0.99)
    }

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func unavailableLabelHasContrastOnItsActualNeutralSurface(_ name: NSAppearance.Name) throws {
        let view = makeView()
        view.content = .unavailable(label: "Sending identity unavailable")
        view.appearance = NSAppearance(named: name)
        let bitmap = try render(view)
        let background = try #require(
            bitmap.colorAt(x: bitmap.pixelsWide - 8, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        #expect(background.alphaComponent > 0.99)
        let surface = luminance(background)
        var best = 0.0
        for x in 8..<min(300, bitmap.pixelsWide) {
            for y in 0..<bitmap.pixelsHigh {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let ink = luminance(color)
                best = max(best, (max(surface, ink) + 0.05) / (min(surface, ink) + 0.05))
            }
        }
        #expect(best >= 4.5)
    }

    @Test func highContrastAndDifferentiateDrawTheCoreOutline() throws {
        for (name, increase, differentiate) in [
            (NSAppearance.Name.aqua, false, false),
            (.aqua, true, false),
            (.aqua, false, true),
            (.darkAqua, true, false),
            (.darkAqua, false, true),
            (.accessibilityHighContrastAqua, false, false),
            (.accessibilityHighContrastDarkAqua, false, false),
        ] {
            let view = makeView()
            var tokens = sampleAccount.tokens
            tokens.light.outlineSrgb = "#ff0000"
            tokens.dark.outlineSrgb = "#ff0000"
            view.content = .identity(label: label, monogram: "W", tokens: tokens)
            view.appearance = NSAppearance(named: name)
            view.contrastOptions = { (increase, differentiate) }
            let bitmap = try render(view)
            let red = countPixels(bitmap) {
                $0.redComponent > 0.8 && $0.greenComponent < 0.2 && $0.blueComponent < 0.2
            }
            // AppKit may resolve a requested high-contrast name to Aqua when
            // the system setting is off. The injected options exercise its
            // drawing path; an actual system-setting check remains separate.
            let resolved = view.appearance?.name
            let highContrast =
                resolved == .accessibilityHighContrastAqua
                || resolved == .accessibilityHighContrastDarkAqua
            #expect((red > 0) == (increase || differentiate || highContrast))
        }
    }

    @Test func differentiateWithoutColorStrengthensTheMonogram() throws {
        let view = makeView()
        view.appearance = NSAppearance(named: .aqua)
        let normal = try render(view)
        view.contrastOptions = { (false, true) }
        view.needsDisplay = true
        let differentiated = try render(view)
        func markerPixels(_ bitmap: NSBitmapImageRep) -> [Bool] {
            (8..<32).flatMap { x in
                (0..<bitmap.pixelsHigh).map { y in
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                    return color.blueComponent > color.redComponent + 0.1
                }
            }
        }
        let normalMarker = markerPixels(normal)
        let strongMarker = markerPixels(differentiated)
        #expect(normalMarker != strongMarker)
        #expect(strongMarker.filter { $0 }.count > normalMarker.filter { $0 }.count)
    }

    @Test func differentiateAddsAShapeAroundAColorSymbol() throws {
        let view = makeView()
        var tokens = sampleAccount.tokens
        tokens.light.outlineSrgb = "#ff0000"
        view.content = .identity(label: label, monogram: "❤️", tokens: tokens)
        view.appearance = NSAppearance(named: .aqua)
        view.contrastOptions = { (false, true) }
        let bitmap = try render(view)
        var redInsideMark = 0
        for x in 5..<40 {
            for y in 3..<(bitmap.pixelsHigh - 3) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if color.redComponent > 0.8 && color.greenComponent < 0.2 && color.blueComponent < 0.2 {
                    redInsideMark += 1
                }
            }
        }
        #expect(redInsideMark > 0)
    }

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func theActualLabelSurfaceUsesTheCoreForeground(_ name: NSAppearance.Name) throws {
        let view = makeView()
        view.appearance = NSAppearance(named: name)
        let bitmap = try render(view)
        var textPixels = 0
        for x in 50..<bitmap.pixelsWide {
            for y in 0..<bitmap.pixelsHigh {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if name == .aqua ? color.redComponent < 0.1 : color.redComponent > 0.9 {
                    textPixels += 1
                }
            }
        }
        #expect(textPixels > 0)
    }

    @Test(arguments: ["W", "❤️"])
    func monogramIsCompositedUsingTheCoreMarkerEvenForColorGlyphs(_ mark: String) throws {
        let view = makeView()
        view.content = .identity(label: label, monogram: mark, tokens: sampleAccount.tokens)
        view.appearance = NSAppearance(named: .aqua)
        let bitmap = try render(view)
        var ink = 0
        var nonMarker = 0
        for x in 8..<32 {
            for y in 0..<bitmap.pixelsHigh {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if color.redComponent < 0.95 || color.greenComponent < 0.95 || color.blueComponent < 0.95 {
                    ink += 1
                    if color.redComponent > color.greenComponent + 0.03
                        || color.greenComponent > color.blueComponent + 0.03
                    {
                        nonMarker += 1
                    }
                }
            }
        }
        #expect(ink > 0)
        #expect(nonMarker == 0)
    }

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func minimalColorsOnlyTheMonogram(_ name: NSAppearance.Name) throws {
        let view = makeView()
        var tokens = sampleAccount.tokens
        tokens.light.stripSrgb = "#00ff00"
        tokens.dark.stripSrgb = "#00ff00"
        tokens.light.foregroundSrgb = "#00ff00"
        tokens.dark.foregroundSrgb = "#00ff00"
        tokens.light.markerSrgb = "#0000a0"
        tokens.dark.markerSrgb = "#8080ff"
        view.content = .identity(label: label, monogram: "W", tokens: tokens)
        view.appearance = NSAppearance(named: name)
        let height = view.intrinsicContentSize.height
        let spoken = view.accessibilityLabel()

        view.cueMode = .minimal
        let bitmap = try render(view)
        let green = countPixels(bitmap) {
            $0.greenComponent > $0.redComponent + 0.1 && $0.greenComponent > $0.blueComponent + 0.1
        }
        let blue = countPixels(bitmap) { $0.blueComponent > $0.redComponent + 0.1 }
        #expect(green == 0)
        #expect(blue > 0)
        #expect(view.intrinsicContentSize.height == height)
        #expect(view.accessibilityLabel() == spoken)

        let background = try #require(
            bitmap.colorAt(x: bitmap.pixelsWide - 8, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        #expect(background.alphaComponent > 0.99)
        let surface = luminance(background)
        var best = 0.0
        for x in 50..<min(300, bitmap.pixelsWide) {
            for y in 0..<bitmap.pixelsHigh {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let ink = luminance(color)
                best = max(best, (max(surface, ink) + 0.05) / (min(surface, ink) + 0.05))
            }
        }
        #expect(best >= 4.5)
    }

    /// A faint monogram gets an outline in the label color, which holds
    /// 3:1 on the neutral surface; the account's outline token is solved
    /// against its strip and never drawn there. A clear one gets none.
    @Test(arguments: [
        (NSAppearance.Name.aqua, "#eeeeee", true), (.aqua, "#0000a0", false),
        (.darkAqua, "#222222", true), (.darkAqua, "#b0b0ff", false),
    ])
    func minimalOutlinesOnlyAFaintMonogram(
        _ name: NSAppearance.Name, _ marker: String, _ outlined: Bool
    ) throws {
        let view = makeView()
        var tokens = sampleAccount.tokens
        tokens.light.markerSrgb = marker
        tokens.dark.markerSrgb = marker
        tokens.light.outlineSrgb = "#ff0000"
        tokens.dark.outlineSrgb = "#ff0000"
        view.content = .identity(label: label, monogram: "W", tokens: tokens)
        view.appearance = NSAppearance(named: name)
        view.cueMode = .minimal
        let bitmap = try render(view)
        let red = countPixels(bitmap) {
            $0.redComponent > 0.8 && $0.greenComponent < 0.2 && $0.blueComponent < 0.2
        }
        let resolved = view.appearance?.name
        #expect(resolved == name, "the fixture's appearance decides the surface")
        #expect(red == 0, "the strip's outline token isn't drawn on the neutral surface")

        // The outline's left side runs 4.25-5.75 pt in, left of the
        // monogram (8 pt) and of the label.
        let background = try #require(
            bitmap.colorAt(x: bitmap.pixelsWide - 8, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        let surface = luminance(background)
        let scale = CGFloat(bitmap.pixelsWide) / view.bounds.width
        var best = 1.0
        for x in Int(4 * scale)..<Int(6 * scale) {
            for y in bitmap.pixelsHigh / 4..<bitmap.pixelsHigh * 3 / 4 {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let ink = luminance(color)
                best = max(best, (max(surface, ink) + 0.05) / (min(surface, ink) + 0.05))
            }
        }
        #expect((best >= 3) == outlined, "the outline's contrast is \(best)")
    }

    @Test func minimalKeepsTheHighContrastEdgeNeutral() throws {
        let view = makeView()
        var tokens = sampleAccount.tokens
        tokens.light.outlineSrgb = "#ff0000"
        tokens.light.markerSrgb = "#0000a0"
        view.content = .identity(label: label, monogram: "W", tokens: tokens)
        view.appearance = NSAppearance(named: .aqua)
        view.contrastOptions = { (true, false) }
        view.cueMode = .minimal
        let bitmap = try render(view)
        let red = countPixels(bitmap) {
            $0.redComponent > 0.8 && $0.greenComponent < 0.2 && $0.blueComponent < 0.2
        }
        let edge = try #require(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: 1)?.usingColorSpace(.sRGB))
        #expect(red == 0)
        #expect(luminance(edge) < 0.5)
    }

    @Test func minimalLeavesAnUnavailableRouteAsStandardDrawsIt() throws {
        let view = makeView()
        view.content = .unavailable(label: "Sending identity unavailable")
        view.appearance = NSAppearance(named: .aqua)
        view.cueMode = .standard
        let standard = try render(view).tiffRepresentation
        view.cueMode = .minimal
        #expect(try render(view).tiffRepresentation == standard)
    }

    @Test func aReleasedStripAndAccessoryIgnoreDisplayOptionsChanges() {
        // The notification center does not retain its observers; if
        // either object were still registered after release, posting
        // would message a deallocated object.
        var strip: IdentityStripView? = makeView()
        #expect(strip != nil)
        strip = nil
        var accessory: IdentityStripAccessory? = IdentityStripAccessory()
        #expect(accessory != nil)
        accessory = nil
        NSWorkspace.shared.notificationCenter.post(
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
    }

    private func render(_ view: NSView) throws -> NSBitmapImageRep {
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap
    }

    private func luminance(_ color: NSColor) -> Double {
        func linear(_ value: CGFloat) -> Double {
            let value = Double(value)
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent)
            + 0.0722 * linear(color.blueComponent)
    }

    private func countPixels(_ bitmap: NSBitmapImageRep, matching: (NSColor) -> Bool) -> Int {
        var count = 0
        for x in 0..<bitmap.pixelsWide {
            for y in 0..<bitmap.pixelsHigh {
                if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), matching(color) {
                    count += 1
                }
            }
        }
        return count
    }
}
