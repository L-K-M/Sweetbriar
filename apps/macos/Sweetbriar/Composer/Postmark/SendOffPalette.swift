// The send-off's colors (docs/design/postmark.md): the envelope is
// made of the sending account's own tokens. Nothing here draws.

import AppKit
import SweetbriarBridge

/// The envelope's colors. They are the sending identity's own tokens,
/// so paper, ink and stamp keep the contrast the core solved (spec/08
/// "Colors"): the foreground reaches 4.5:1 on the strip fill, and the
/// marker's ink 4.5:1 on the marker.
struct SendOffPalette: Equatable {
    /// The envelope's stock: the identity strip's fill.
    var paper: NSColor
    /// Addresses and the postmark.
    var ink: NSColor
    /// The postage stamp: the account marker, with its monogram's ink.
    var stamp: NSColor
    var stampInk: NSColor
    /// What the envelope lies on: Color Wash's stops, else the window's
    /// own background.
    var deskTop: NSColor
    var deskBottom: NSColor
    /// The envelope's edge under Increase Contrast and Differentiate
    /// Without Color.
    var outline: NSColor?
    var isDark: Bool

    /// The least contrast at which the postmark still shows on the
    /// stamp: WCAG's measure for a graphic.
    static let leastOverprintContrast: CGFloat = 3

    /// The postmark's ink where it crosses the stamp. White ink shows on
    /// a dark envelope but not on a bright stamp, so there the mark
    /// takes the stamp's own ink, which the core solved against the
    /// marker. The paper's ink is kept where it still stands out from
    /// the stamp once it has dried, which is thinner than it went on.
    var overprintInk: NSColor {
        Self.contrast(Self.dried(ink, over: stamp), stamp) >= Self.leastOverprintContrast ? ink : stampInk
    }

    /// The mark's ink on the paper once dry: it goes on darker than it
    /// stays.
    var driedInk: NSColor { ink.withAlphaComponent(isDark ? 0.94 : 0.84) }

    /// A dried stroke of `ink` as it looks on an opaque `surface`.
    static func dried(_ ink: NSColor, over surface: NSColor) -> NSColor {
        let alpha = ink.usingColorSpace(.sRGB)?.alphaComponent ?? 1
        return flattened(ink.withAlphaComponent(alpha * InkPlate.driedStrength), over: surface)
    }

    /// `top` as it looks over an opaque `bottom`: the system's label
    /// color is translucent.
    static func flattened(_ top: NSColor, over bottom: NSColor) -> NSColor {
        guard let a = top.usingColorSpace(.sRGB), let b = bottom.usingColorSpace(.sRGB) else { return top }
        let alpha = a.alphaComponent
        return NSColor(
            srgbRed: a.redComponent * alpha + b.redComponent * (1 - alpha),
            green: a.greenComponent * alpha + b.greenComponent * (1 - alpha),
            blue: a.blueComponent * alpha + b.blueComponent * (1 - alpha), alpha: 1)
    }

    /// The WCAG contrast ratio of two colors, taken as opaque sRGB.
    static func contrast(_ first: NSColor, _ second: NSColor) -> CGFloat {
        func luminance(_ color: NSColor) -> CGFloat {
            guard let srgb = color.usingColorSpace(.sRGB) else { return 0 }
            func linear(_ value: CGFloat) -> CGFloat {
                value <= 0.03928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(srgb.redComponent) + 0.7152 * linear(srgb.greenComponent)
                + 0.0722 * linear(srgb.blueComponent)
        }
        let lighter = max(luminance(first), luminance(second))
        let darker = min(luminance(first), luminance(second))
        return (lighter + 0.05) / (darker + 0.05)
    }

    @MainActor
    static func resolve(
        content: IdentityStripView.Content, mode: ComposeCueMode?, appearance: NSAppearance,
        increaseContrast: Bool, differentiate: Bool
    ) -> SendOffPalette {
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        var window = NSColor.white
        var page = NSColor.white
        var label = NSColor.black
        appearance.performAsCurrentDrawingAppearance {
            window = NSColor.windowBackgroundColor.usingColorSpace(.sRGB) ?? window
            page = NSColor.textBackgroundColor.usingColorSpace(.sRGB) ?? page
            label = NSColor.labelColor.usingColorSpace(.sRGB) ?? label
        }
        guard case .identity(_, _, let tokens) = content else {
            // No resolved identity sends nothing; this is a neutral
            // envelope for a preview without one.
            return SendOffPalette(
                paper: page, ink: label, stamp: label, stampInk: page, deskTop: window,
                deskBottom: window, outline: increaseContrast || differentiate ? label : nil, isDark: dark)
        }
        let variant = dark ? tokens.dark : tokens.light
        let edged = increaseContrast || differentiate
        if mode == .minimal {
            // Minimal reduces only the color: the stamp stays the one
            // colored part, as the strip's monogram does.
            return SendOffPalette(
                paper: page, ink: label, stamp: appearanceColor(variant.markerSrgb),
                stampInk: appearanceColor(variant.markerInkSrgb), deskTop: window, deskBottom: window,
                outline: edged ? label : nil, isDark: dark)
        }
        let washed = mode == .wash && !increaseContrast
        return SendOffPalette(
            paper: appearanceColor(variant.stripSrgb), ink: appearanceColor(variant.foregroundSrgb),
            stamp: appearanceColor(variant.markerSrgb), stampInk: appearanceColor(variant.markerInkSrgb),
            deskTop: washed ? appearanceColor(variant.washTopSrgb) : window,
            deskBottom: washed ? appearanceColor(variant.washBottomSrgb) : window,
            outline: edged ? appearanceColor(variant.outlineSrgb) : nil, isDark: dark)
    }
}
