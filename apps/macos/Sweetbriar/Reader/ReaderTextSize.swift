// The reader's body size (spec/08 "Reader"): the ladder ⌘+ and ⌘- walk,
// the size the plain-text and Reading views take their font from and the
// zoom the HTML rendition takes for it.
//
// The size is a local preference, not a store setting: it says how big
// this person's reading text is, and it travels with the app, not with
// the archive. It is kept beside the sidebar's collapsed-sections key
// in the same defaults.

import AppKit

/// The reader's text size: a small ladder of body sizes, the one the
/// reader shows now, and the zoom the HTML rendition takes for it.
///
/// The model is a class so a test can hand it its own defaults; the
/// app shares one instance.
@MainActor
final class ReaderTextSize {
    /// The app's one size.
    static let shared = ReaderTextSize()

    /// The ladder, smallest first. The system size sits on it, so a
    /// fresh install starts where the system's own text already is.
    static let sizes: [CGFloat] = [11, 12, 13, 14, 15, 16, 18, 20, 22, 24]

    /// The size a fresh install shows: the system's own.
    static let defaultSize: CGFloat = NSFont.systemFontSize

    /// Where the size is kept between launches.
    static let defaultsKey = "ReaderTextSize"

    /// The defaults the size is kept in.
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// The size the reader shows now, in points. A stored value that
    /// is no longer on the ladder falls back to the default.
    var size: CGFloat {
        guard let stored = defaults.object(forKey: Self.defaultsKey) as? NSNumber else {
            return Self.defaultSize
        }
        return Self.nearest(to: stored.doubleValue)
    }

    /// One step bigger, at the top of the ladder if it is already
    /// there. The new size.
    @discardableResult
    func bigger() -> CGFloat {
        step(1)
    }

    /// One step smaller, at the bottom of the ladder if it is already
    /// there. The new size.
    @discardableResult
    func smaller() -> CGFloat {
        step(-1)
    }

    /// The system's own size again.
    @discardableResult
    func reset() -> CGFloat {
        store(Self.defaultSize)
        return Self.defaultSize
    }

    /// The size one step from `size` in `direction`, kept on the
    /// ladder, and kept.
    private func step(_ direction: Int) -> CGFloat {
        let current = size
        let index = Self.sizes.firstIndex(of: current) ?? Self.sizes.count / 2
        let wanted = min(max(index + direction, 0), Self.sizes.count - 1)
        let next = Self.sizes[wanted]
        store(next)
        return next
    }

    /// Keep a size on the ladder: the one stored, or the nearest one.
    static func nearest(to value: CGFloat) -> CGFloat {
        guard let first = sizes.min(by: { abs($0 - value) < abs($1 - value) }) else {
            return defaultSize
        }
        return first
    }

    /// The zoom the HTML rendition takes for `size`, so a message laid
    /// out by its own CSS grows with the reader's text. The system's own
    /// size is the reference, so the default shows the message as sent.
    static func zoom(for size: CGFloat) -> CGFloat {
        guard defaultSize > 0 else { return 1 }
        return min(max(size / defaultSize, 0.5), 2.5)
    }

    /// Keep a size between launches.
    private func store(_ size: CGFloat) {
        defaults.set(Double(size), forKey: Self.defaultsKey)
    }
}
