// Bundles (spec/08 "Keyboard filing", docs/design/postmark.md): where
// one filing command's messages go, drawn over the window as a bundle
// per account. This file holds the flight's geometry, timing and words;
// `FilingFlightView` animates them. Nothing here draws.
//
//   filed rows ──lift──► cards ──gather──► a bundle per account
//                                             │ the account's answer
//                            filed ◄──────────┴──────────► refused
//                              │ an arc into the sidebar     │ falls back,
//                              ▼                             ▼ fades
//                   lands, its row pulses once

import AppKit

enum FilingFlight {
    /// How long each part takes, in seconds.
    enum Timing {
        static let gather: CFTimeInterval = 0.12
        static let flight: CFTimeInterval = 0.22
        /// The least time between two bundles leaving.
        static let stagger: CFTimeInterval = 0.04
        static let pulse: CFTimeInterval = 0.18
        static let fall: CFTimeInterval = 0.22
        static let fade: CFTimeInterval = 0.15
        /// A bundle whose answer takes longer fades where it waits.
        static let answerWait: CFTimeInterval = 1
    }

    /// The most cards one bundle lifts, and the most bundles that fly.
    static let cardsPerBundle = 3
    static let bundleLimit = 4
    /// How far a card rises as it lifts out of its row.
    static let lift: CGFloat = 2
    /// A card in its bundle: never wider than this, and this tall.
    static let largestCardWidth: CGFloat = 240
    static let cardHeight: CGFloat = 44
    /// Between bundles, and between the outer ones and the list's edges.
    static let stackSpacing: CGFloat = 16
    /// How far a refused bundle falls as it fades.
    static let fallDistance: CGFloat = 28
    /// The smallest a bundle shrinks to as it lands.
    static let smallestLandingScale: CGFloat = 0.3
    /// The toast's stubs, at most.
    static let stubLimit = 4

    /// A filed row on screen as it lifts out of the list: where it is,
    /// in the overlay's top-down coordinates, and what it shows.
    struct Card: Equatable {
        var accountId: String
        var frame: CGRect
        var sender: String
        var subject: String
    }

    /// One account's cards, as they gather.
    struct Bundle: Equatable {
        var accountId: String
        var cards: [Card]
    }

    /// The bundles that fly: the cards grouped by account, the accounts
    /// in `order` (the selection's, offscreen rows included) and any it
    /// doesn't name after them as their cards come, the first
    /// `cardsPerBundle` cards of each, for at most `bundleLimit`
    /// accounts. The other cards come back in `left`: they fade where
    /// they lift.
    static func bundles(of cards: [Card], order: [String]) -> (flying: [Bundle], left: [Card]) {
        var grouped: [Bundle] = []
        for card in cards {
            if let index = grouped.firstIndex(where: { $0.accountId == card.accountId }) {
                grouped[index].cards.append(card)
            } else {
                grouped.append(Bundle(accountId: card.accountId, cards: [card]))
            }
        }
        let named = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        func place(_ index: Int) -> Int { named[grouped[index].accountId] ?? order.count + index }
        var flying: [Bundle] = []
        var left: [Card] = []
        for index in grouped.indices.sorted(by: { place($0) < place($1) }) {
            let bundle = grouped[index]
            guard flying.count < bundleLimit else {
                left += bundle.cards
                continue
            }
            flying.append(Bundle(accountId: bundle.accountId, cards: Array(bundle.cards.prefix(cardsPerBundle))))
            left += bundle.cards.dropFirst(cardsPerBundle)
        }
        return (flying, left)
    }

    /// A card's size in its bundle: as wide as `count` bundles side by
    /// side allow across `area`, at most `largestCardWidth`.
    static func cardSize(bundles count: Int, in area: CGRect) -> CGSize {
        guard count > 0 else { return .zero }
        let room = (area.width - stackSpacing * CGFloat(count + 1)) / CGFloat(count)
        return CGSize(width: max(1, min(largestCardWidth, room.rounded(.down))), height: cardHeight)
    }

    /// Where each bundle gathers: side by side, centered across `area`,
    /// level with the middle of the cards that lifted, and kept inside
    /// `area`.
    static func stacks(count: Int, cardSize: CGSize, around cards: [CGRect], in area: CGRect) -> [CGRect] {
        guard count > 0, let first = cards.first else { return [] }
        let span = cards.dropFirst().reduce(first) { $0.union($1) }
        let width = CGFloat(count) * cardSize.width + CGFloat(count - 1) * stackSpacing
        let left = area.midX - width / 2
        let top = min(max(span.midY - cardSize.height / 2, area.minY), area.maxY - cardSize.height)
        return (0..<count).map { index in
            CGRect(
                x: left + CGFloat(index) * (cardSize.width + stackSpacing), y: top,
                width: cardSize.width, height: cardSize.height)
        }
    }

    /// Card `index` of a bundle, 0 on top: each lower card a little
    /// further down and right, and turned a little.
    static func fan(_ index: Int) -> (offset: CGSize, angle: CGFloat) {
        let angles: [CGFloat] = [0, -0.035, 0.03]
        let step = CGFloat(index)
        return (CGSize(width: 3 * step, height: 3 * step), angles[index % angles.count])
    }

    /// The arc's control point, in top-down coordinates: above the
    /// chord's middle by a third of its length and above both ends, so
    /// a bundle rises before it comes down; never above `bounds`.
    static func control(from start: CGPoint, to end: CGPoint, in bounds: CGRect) -> CGPoint {
        let length = hypot(end.x - start.x, end.y - start.y)
        let y = max(bounds.minY, min(start.y, end.y) - length / 3)
        return CGPoint(x: (start.x + end.x) / 2, y: y)
    }

    /// Where a bundle comes down.
    enum Landing: Equatable {
        /// The destination's row, or its account's heading: the bundle
        /// lands on it and it pulses.
        case row(CGRect)
        /// Neither is on screen: the bundle fades here.
        case edge(CGPoint)
    }

    /// The landing for a destination, best first (spec/08): its row,
    /// its account's heading, the sidebar's edge toward the row, or with
    /// the sidebar hidden the list's leading edge. `row` and `heading`
    /// are where they lie whether shown or not, nil when there is none;
    /// `sidebar` is the sidebar's visible part, nil while it is hidden.
    static func landing(
        row: CGRect?, heading: CGRect?, sidebar: CGRect?, listEdge: CGPoint
    ) -> Landing {
        guard let sidebar, sidebar.width >= 1, sidebar.height >= 1 else { return .edge(listEdge) }
        for target in [row, heading].compactMap({ $0 })
        where sidebar.contains(CGPoint(x: target.midX, y: target.midY)) {
            return .row(target.intersection(sidebar))
        }
        let toward = (row ?? heading).map { min(max($0.midY, sidebar.minY), sidebar.maxY) } ?? sidebar.midY
        return .edge(CGPoint(x: sidebar.midX, y: toward))
    }

    /// How small a bundle of `size` lands in a row of `height`.
    static func landingScale(of size: CGSize, onto height: CGFloat) -> CGFloat {
        guard size.height > 0 else { return 1 }
        return min(1, max(smallestLandingScale, height / size.height))
    }

    /// The band's words: the account's monogram and its share.
    static func band(monogram: String, count: Int) -> String {
        "\(monogram) \(count.formatted(.number))"
    }

    /// The toast's stubs: one per account up to `stubLimit`; past that
    /// the first three and how many more.
    static func stubs<Part>(_ parts: [Part]) -> (shown: [Part], more: Int) {
        guard parts.count > stubLimit else { return (parts, 0) }
        let shown = stubLimit - 1
        return (Array(parts.prefix(shown)), parts.count - shown)
    }

    /// What a toast announces: its message and, when several accounts
    /// were filed, each one's share. Joined in English, as every other
    /// word of the app is.
    static func announcement(_ message: String, shares: [(name: String, count: Int)]) -> String {
        guard shares.count > 1 else { return message }
        let parts = shares.map { "\($0.count.formatted(.number)) from \($0.name)" }
        let joined = parts.dropLast().joined(separator: ", ") + " and " + parts[parts.count - 1]
        return "\(message): \(joined)."
    }
}
