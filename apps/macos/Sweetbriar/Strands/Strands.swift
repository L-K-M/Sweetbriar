// Strands (spec/08 "Message list": Separate Accounts, and
// docs/design/postmark.md): the Unified Inbox's accounts side by side,
// one lane each, every row at its own height. This file holds the
// lanes' room and geometry, the rows' motion, the pinch, Left and Right,
// and the words; `ListLanes` applies them to a list. Nothing here draws.
//
//   one list ──⌥⌘S, or a pinch out──► each row slides into its lane,
//      ▲                               12 ms after its neighbor, outward
//      └──────⌥⌘S, or a pinch in─────── lanes: spines and header chips

import AppKit

enum Strands {
    /// The least width a lane takes.
    static let laneWidth: CGFloat = 220
    /// How many accounts lanes are for.
    static let accountRange = 2...4
    /// The header above the lanes, at its full height.
    static let headerHeight: CGFloat = 30

    enum Timing {
        /// One row's slide.
        static let slide: CFTimeInterval = 0.24
        /// How much later each row further out begins.
        static let stagger: CFTimeInterval = 0.012
        /// Reduce Motion's dissolve, out and back in.
        static let dissolve: CFTimeInterval = 0.15
    }

    /// Rows further out than this begin with the row this far out, so
    /// rows scrolled in later don't wait.
    static let staggerReach = 24
    /// A pinch let go before this share of the way springs back.
    static let springBack: CGFloat = 0.35
    /// The magnification a pinch takes for the whole way.
    static let pinchSpan: CGFloat = 0.5
    /// During a pinch the rows `pinchReach` or more from the fingers
    /// trail the nearest by this share of the way.
    static let pinchLag: CGFloat = 0.5
    static let pinchReach = 12

    /// One lane's account, named as the sidebar names it.
    struct Account: Equatable {
        var id: String
        var name: String
    }

    /// Where something lies across the list: its leading edge and width.
    struct Span: Equatable {
        var x: CGFloat
        var width: CGFloat

        /// `progress` of the way from here to `other`.
        func toward(_ other: Span, _ progress: CGFloat) -> Span {
            Span(x: x + (other.x - x) * progress, width: width + (other.width - width) * progress)
        }
    }

    /// Why the list can't separate.
    enum Unavailable: Equatable {
        /// Lanes are for the Unified Inbox only.
        case otherList
        case tooFewAccounts
        case tooManyAccounts(Int)
        case tooNarrow(accounts: Int)
    }

    /// What separating `accounts` takes from a list `listWidth` wide
    /// beside a reader that can give `readerSpare`.
    enum Room: Equatable {
        case fits
        /// The list widens into the reader by this much first.
        case borrow(CGFloat)
        case unavailable(Unavailable)
    }

    static func room(accounts count: Int, listWidth: CGFloat, readerSpare: CGFloat) -> Room {
        guard count >= accountRange.lowerBound else { return .unavailable(.tooFewAccounts) }
        guard count <= accountRange.upperBound else { return .unavailable(.tooManyAccounts(count)) }
        let needed = CGFloat(count) * laneWidth
        guard listWidth < needed else { return .fits }
        let missing = (needed - listWidth).rounded(.up)
        return missing <= readerSpare ? .borrow(missing) : .unavailable(.tooNarrow(accounts: count))
    }

    /// Whether `count` accounts' lanes fit `width`.
    static func fits(accounts count: Int, width: CGFloat) -> Bool {
        accountRange.contains(count) && width >= CGFloat(count) * laneWidth
    }

    /// Separate Accounts' help tag while it is disabled.
    static func help(_ reason: Unavailable) -> String {
        switch reason {
        case .otherList:
            "Separate Accounts lays out the Unified Inbox."
        case .tooFewAccounts:
            "Separate Accounts needs two accounts in the Unified Inbox."
        case .tooManyAccounts(let count):
            "Separate Accounts shows up to four accounts; the Unified Inbox has \(count)."
        case .tooNarrow(let count):
            "Make the window wider to separate \(count) accounts."
        }
    }

    /// The lanes across `span`, in lane order: equal shares in whole
    /// points, the last taking what rounding leaves.
    static func lanes(count: Int, across span: Span) -> [Span] {
        guard count > 0 else { return [] }
        let share = (span.width / CGFloat(count)).rounded(.down)
        return (0..<count).map { index in
            let x = span.x + CGFloat(index) * share
            return Span(x: x, width: index == count - 1 ? span.x + span.width - x : share)
        }
    }

    /// Where a lane's spine runs, inside the lane: under its rows' rail
    /// marker.
    static func spineX(lane: Span) -> CGFloat {
        lane.x + (MessageRowMetrics.railSurfaceWidth - MessageRowMetrics.railWidth) / 2
    }

    /// The spines' strength: under the rows' own rails, and stronger
    /// once Increase Contrast asks for it.
    static func spineOpacity(increaseContrast: Bool) -> CGFloat {
        increaseContrast ? 0.7 : 0.35
    }

    /// Where each row is between one list (0) and its lane (1).
    indirect enum Motion: Equatable {
        /// Every row at rest.
        case still(CGFloat)
        /// Rows sliding to `to` from where `from` had them at `start`,
        /// row `origin` first.
        case slide(from: Motion, to: CGFloat, start: CFTimeInterval, origin: Int)
        /// Rows following fingers `way` of the way toward `to`, row
        /// `origin`, under them, leading.
        case pinch(way: CGFloat, to: CGFloat, origin: Int)

        func progress(ofRow row: Int, at time: CFTimeInterval) -> CGFloat {
            switch self {
            case .still(let value):
                return value
            case .pinch(let way, let to, let origin):
                let distance = min(CGFloat(abs(row - origin)) / CGFloat(pinchReach), 1)
                return (1 - to) + (2 * to - 1) * clamp(way * (1 + pinchLag) - pinchLag * distance)
            case .slide(let from, let to, let start, let origin):
                let begin = from.progress(ofRow: row, at: start)
                let delay = Timing.stagger * Double(min(abs(row - origin), staggerReach))
                return begin + (to - begin) * ease(clamp(CGFloat((time - start - delay) / Timing.slide)))
            }
        }

        /// How far the header and the spines are along: as far as the
        /// first row.
        func overall(at time: CFTimeInterval) -> CGFloat {
            switch self {
            case .still(let value):
                return value
            case .pinch(let way, let to, _):
                return (1 - to) + (2 * to - 1) * clamp(way)
            case .slide(let from, let to, let start, _):
                let begin = from.overall(at: start)
                return begin + (to - begin) * ease(clamp(CGFloat((time - start) / Timing.slide)))
            }
        }

        /// Where the rows come to rest; for a pinch, where it began
        /// until it is let go.
        var resting: CGFloat {
            switch self {
            case .still(let value): value
            case .slide(_, let to, _, _): to
            case .pinch(_, let to, _): 1 - to
            }
        }

        /// The motion from `time` on: at rest once every row arrived.
        func settled(at time: CFTimeInterval) -> Motion {
            guard case .slide(_, let to, let start, _) = self else { return self }
            let end = start + Timing.slide + Timing.stagger * Double(staggerReach)
            return time >= end ? .still(to) : self
        }

        var isMoving: Bool {
            if case .still = self { return false }
            return true
        }

        /// Whether every row is at `value` and stays there: at rest, or
        /// under fingers that moved none of them, or all the whole way.
        func rests(at value: CGFloat) -> Bool {
            switch self {
            case .still(let still): still == value
            case .pinch(let way, let to, _): (way == 0 && 1 - to == value) || (way == 1 && to == value)
            case .slide: false
            }
        }
    }

    /// The row a slide starts from: the one under the pointer, else
    /// the first selected row on screen, else the middle one.
    static func origin(pointer: Int?, selected: IndexSet, visible: Range<Int>) -> Int {
        if let pointer, visible.contains(pointer) { return pointer }
        if let selected = selected.integerGreaterThanOrEqualTo(visible.lowerBound), visible.contains(selected) {
            return selected
        }
        return visible.isEmpty ? 0 : visible.lowerBound + visible.count / 2
    }

    /// A pinch's way toward its end from its total magnification: out
    /// toward the lanes, in toward one list.
    static func pinchWay(magnification: CGFloat, separating: Bool) -> CGFloat {
        clamp((separating ? magnification : -magnification) / pinchSpan)
    }

    /// Left and Right: in the next lane `step` over that has one, the
    /// row nearest in time to `row` among the rows the list has loaded,
    /// `loaded` (ranges in rank order) whose lane and date `lookup`
    /// knows. Nil when no lane has one.
    static func neighbor(
        of row: Int, step: Int, lanes: Int, loaded: [Range<Int>],
        lookup: (Int) -> (lane: Int, date: Int64)?
    ) -> Int? {
        guard let here = lookup(row) else { return nil }
        // Each other lane's first loaded row above and below: one walk
        // each way, ending once every other lane has turned up.
        func firsts(along ranks: some Sequence<Int>) -> [Int: Int] {
            var found: [Int: Int] = [:]
            for rank in ranks {
                guard let lane = lookup(rank)?.lane, lane != here.lane, found[lane] == nil else { continue }
                found[lane] = rank
                if found.count == lanes - 1 { break }
            }
            return found
        }
        let above = firsts(along: loaded.reversed().lazy.flatMap { $0.clamped(to: 0..<max(0, row)).reversed() })
        let below = firsts(along: loaded.lazy.flatMap { $0.clamped(to: (row + 1)..<Int.max) })
        // Nearest in time, then nearest down the list, then above.
        func distance(_ rank: Int) -> (Int64, Int, Int) {
            (abs((lookup(rank)?.date ?? here.date) - here.date), abs(rank - row), rank)
        }
        var lane = here.lane + step
        while (0..<lanes).contains(lane) {
            if let nearest = [above[lane], below[lane]].compactMap({ $0 }).min(by: { distance($0) < distance($1) }) {
                return nearest
            }
            lane += step
        }
        return nil
    }

    /// What VoiceOver hears as the lanes separate.
    static func separated(_ names: [String]) -> String {
        "Separated into \(names.count) lanes: \(englishList(names))."
    }

    /// What VoiceOver hears as they join.
    static let joined = "Accounts joined in one list."

    /// "A", "A and B", "A, B and C", in English as every other word of
    /// the app is.
    static func englishList(_ names: [String]) -> String {
        guard let last = names.last else { return "" }
        guard names.count > 1 else { return last }
        return names.dropLast().joined(separator: ", ") + " and " + last
    }

    /// Slow off the mark, slow into place.
    static func ease(_ x: CGFloat) -> CGFloat {
        x < 0.5 ? 4 * x * x * x : 1 - pow(-2 * x + 2, 3) / 2
    }

    static func clamp(_ x: CGFloat) -> CGFloat {
        min(max(x, 0), 1)
    }
}
