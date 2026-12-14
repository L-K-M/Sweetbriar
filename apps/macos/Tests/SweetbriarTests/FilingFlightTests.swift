// Bundles (spec/08 "Keyboard filing"): where the cards gather, how a
// bundle comes down, the toast's stubs and its announcement, and the
// overlay that flies them without taking a click.

#if canImport(Sweetbriar)
@testable import Sweetbriar
#endif
#if canImport(AppKit)
import AppKit
import SweetbriarBridge
import Testing

private func card(_ account: String, row: Int, width: CGFloat = 400) -> FilingFlight.Card {
    FilingFlight.Card(
        accountId: account, frame: CGRect(x: 200, y: 100 + CGFloat(row) * 56, width: width, height: 54),
        sender: "Sender \(row)", subject: "Subject \(row)")
}

@Suite struct FilingFlightTests {
    @Test func bundlesKeepTheListsOrderAndTheirLimits() {
        let cards = [
            card("work", row: 0), card("club", row: 1), card("work", row: 2), card("work", row: 3),
            card("work", row: 4), card("home", row: 5), card("shop", row: 6), card("news", row: 7),
        ]
        let (flying, left) = FilingFlight.bundles(of: cards)
        #expect(flying.map(\.accountId) == ["work", "club", "home", "shop"])
        #expect(flying[0].cards.map(\.sender) == ["Sender 0", "Sender 2", "Sender 3"])
        // The fourth Work card and a fifth account's card don't fly.
        #expect(left.map(\.sender) == ["Sender 4", "Sender 7"])
    }

    /// From the narrowest list pane to a wide one, every bundle count
    /// fits side by side inside the list without touching.
    @Test func bundlesFitSideBySideInTheNarrowestList() {
        for width in [320, 480, 900, 1400] as [CGFloat] {
            let area = CGRect(x: 180, y: 52, width: width, height: 500)
            for count in 1...FilingFlight.bundleLimit {
                let size = FilingFlight.cardSize(bundles: count, in: area)
                #expect(size.width <= FilingFlight.largestCardWidth)
                #expect(size.height == FilingFlight.cardHeight)
                let stacks = FilingFlight.stacks(
                    count: count, cardSize: size, around: [card("a", row: 2).frame], in: area)
                #expect(stacks.count == count)
                for (index, stack) in stacks.enumerated() {
                    #expect(area.contains(stack), "\(count) bundles in \(width) pt")
                    if index > 0 { #expect(stack.minX >= stacks[index - 1].maxX + FilingFlight.stackSpacing - 0.5) }
                }
            }
        }
    }

    /// Bundles gather level with the rows that lifted, but never outside
    /// the list.
    @Test func bundlesGatherLevelWithTheirRowsInsideTheList() {
        let area = CGRect(x: 0, y: 50, width: 600, height: 400)
        let size = FilingFlight.cardSize(bundles: 1, in: area)
        let rows = [CGRect(x: 0, y: 200, width: 600, height: 54), CGRect(x: 0, y: 312, width: 600, height: 54)]
        let middle = FilingFlight.stacks(count: 1, cardSize: size, around: rows, in: area).first
        #expect(abs((middle?.midY ?? 0) - rows[0].union(rows[1]).midY) < 0.5)
        let top = FilingFlight.stacks(
            count: 1, cardSize: size, around: [CGRect(x: 0, y: 30, width: 600, height: 20)], in: area)
        #expect(top.first?.minY == area.minY)
        let bottom = FilingFlight.stacks(
            count: 1, cardSize: size, around: [CGRect(x: 0, y: 460, width: 600, height: 20)], in: area)
        #expect(bottom.first?.maxY == area.maxY)
    }

    @Test func aBundleRisesBeforeItComesDown() {
        let bounds = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let start = CGPoint(x: 600, y: 500)
        let end = CGPoint(x: 90, y: 300)
        let control = FilingFlight.control(from: start, to: end, in: bounds)
        #expect(control.x == 345)
        #expect(control.y < end.y)
        // Never above the window.
        let high = FilingFlight.control(from: CGPoint(x: 900, y: 60), to: CGPoint(x: 40, y: 40), in: bounds)
        #expect(high.y == bounds.minY)
    }

    @Test func landingFallsBackInTheSpecsOrder() {
        let sidebar = CGRect(x: 0, y: 52, width: 200, height: 600)
        let row = CGRect(x: 0, y: 300, width: 200, height: 24)
        let heading = CGRect(x: 0, y: 200, width: 200, height: 28)
        let edge = CGPoint(x: 210, y: 400)
        #expect(FilingFlight.landing(row: row, heading: heading, sidebar: sidebar, listEdge: edge) == .row(row))
        // Its section collapsed: the account's heading.
        #expect(FilingFlight.landing(row: nil, heading: heading, sidebar: sidebar, listEdge: edge) == .row(heading))
        // Scrolled away below: the sidebar's edge toward it.
        let below = CGRect(x: 0, y: 900, width: 200, height: 24)
        let farHeading = CGRect(x: 0, y: 870, width: 200, height: 28)
        #expect(
            FilingFlight.landing(row: below, heading: farHeading, sidebar: sidebar, listEdge: edge)
                == .edge(CGPoint(x: 100, y: sidebar.maxY)))
        // The sidebar hidden: the list's leading edge.
        #expect(FilingFlight.landing(row: row, heading: heading, sidebar: nil, listEdge: edge) == .edge(edge))
        #expect(
            FilingFlight.landing(row: row, heading: heading, sidebar: .zero, listEdge: edge) == .edge(edge))
    }

    @Test func aBundleShrinksIntoItsRowButNotToNothing() {
        let size = CGSize(width: 240, height: 44)
        #expect(FilingFlight.landingScale(of: size, onto: 22) == 0.5)
        #expect(FilingFlight.landingScale(of: size, onto: 2) == FilingFlight.smallestLandingScale)
        #expect(FilingFlight.landingScale(of: size, onto: 80) == 1)
    }

    @Test func theBandAndTheStubsNameTheAccount() {
        #expect(FilingFlight.band(monogram: "W", count: 3) == "W 3")
        let four = FilingFlight.stubs([1, 2, 3, 4])
        #expect(four.shown == [1, 2, 3, 4] && four.more == 0)
        let six = FilingFlight.stubs([1, 2, 3, 4, 5, 6])
        #expect(six.shown == [1, 2, 3] && six.more == 3)
    }

    @Test func theAnnouncementNamesEachAccountsShare() {
        #expect(FilingFlight.announcement("Archived 3 messages", shares: [("Work", 3)]) == "Archived 3 messages")
        #expect(
            FilingFlight.announcement("Archived 5 messages", shares: [("Work", 3), ("Personal", 2)])
                == "Archived 5 messages: 3 from Work and 2 from Personal.")
        #expect(
            FilingFlight.announcement("Moved 6 messages to Trash", shares: [("Work", 3), ("Personal", 2), ("Club", 1)])
                == "Moved 6 messages to Trash: 3 from Work, 2 from Personal and 1 from Club.")
    }
}

@MainActor
private func waitUntil(seconds: Double = 3, _ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while !condition() {
        if ContinuousClock.now >= deadline { return false }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return true
}

@Suite(.timeLimit(.minutes(1))) @MainActor
struct FilingFlightViewTests {
    private let area = CGRect(x: 200, y: 52, width: 600, height: 600)
    private let looks = [
        "work": FilingFlightView.Look(
            monogram: "W", band: .systemBlue, marker: .systemBlue, markerInk: .white, outline: nil),
        "club": FilingFlightView.Look(
            monogram: "C", band: .systemGreen, marker: .systemGreen, markerInk: .black, outline: .black),
    ]

    private func overlay() -> FilingFlightView {
        let view = FilingFlightView(frame: CGRect(x: 0, y: 0, width: 1000, height: 700))
        return view
    }

    @Test func theOverlayTakesNoClickAndIsNoAccessibilityElement() {
        let view = overlay()
        #expect(view.hitTest(NSPoint(x: 300, y: 200)) == nil)
        #expect(!view.isAccessibilityElement())
    }

    @Test func eachAccountGathersIntoABundleThatLandsOrFalls() async throws {
        let view = overlay()
        let flight = try #require(
            view.begin(
                cards: [card("work", row: 0), card("club", row: 1), card("work", row: 2)], looks: looks,
                counts: nil, area: area))
        #expect(view.bundleAccounts == ["work", "club"])
        #expect(view.waitingAccounts == ["work", "club"])
        view.count(["work": 12, "club": 1], flight: flight)
        #expect(view.bandWords == ["work": "W 12", "club": "C 1"])

        view.land("work", at: .row(CGRect(x: 0, y: 120, width: 200, height: 24)), flight: flight)
        view.fall("club", flight: flight)
        #expect(view.waitingAccounts.isEmpty)
        #expect(await waitUntil { !view.isFlying })
    }

    @Test func aBundleWithoutAnAnswerFadesWhereItWaits() async throws {
        let view = overlay()
        _ = try #require(view.begin(cards: [card("work", row: 0)], looks: looks, counts: ["work": 1], area: area))
        // Gather, then the 1 s wait, then the fade.
        #expect(await waitUntil { !view.isFlying })
    }

    @Test func aRefusalBeforeAnyCallDropsEveryBundle() async throws {
        let view = overlay()
        let flight = try #require(
            view.begin(cards: [card("work", row: 0), card("club", row: 1)], looks: looks, counts: nil, area: area))
        view.dropAll(flight: flight)
        #expect(view.waitingAccounts.isEmpty)
        #expect(await waitUntil(seconds: 1) { !view.isFlying })
    }

    @Test func aNewCommandEndsTheFlightBeforeIt() throws {
        let view = overlay()
        let first = try #require(view.begin(cards: [card("work", row: 0)], looks: looks, counts: nil, area: area))
        let second = try #require(view.begin(cards: [card("club", row: 1)], looks: looks, counts: nil, area: area))
        #expect(first != second)
        // The first command's late answers touch nothing.
        view.land("work", at: .edge(.zero), flight: first)
        view.count(["club": 9], flight: first)
        #expect(view.bundleAccounts == ["club"])
        #expect(view.waitingAccounts == ["club"])
        #expect(view.bandWords.isEmpty)
    }

    @Test func resizingTheWindowEndsTheFlightAtOnce() throws {
        let view = overlay()
        _ = try #require(view.begin(cards: [card("work", row: 0)], looks: looks, counts: nil, area: area))
        view.setFrameSize(NSSize(width: 900, height: 700))
        #expect(!view.isFlying)
        #expect(view.layer?.sublayers?.isEmpty ?? true)
    }

    @Test func nothingOnScreenFliesNothing() {
        let view = overlay()
        #expect(view.begin(cards: [], looks: looks, counts: nil, area: area) == nil)
        #expect(!view.isFlying)
    }
}

/// A core that files everything, for a real toast.
private actor FilesEverything: FilingSource {
    func moveMessages(
        idempotencyKey: String, selection: MessageSelection, toMailboxId: Int64
    ) async throws -> String? { "move" }
    func deleteToTrash(idempotencyKey: String, selection: MessageSelection) async throws -> String? { "trash" }
    func addLabel(idempotencyKey: String, selection: MessageSelection, labelMailboxId: Int64) async throws {}
    func removeLabel(idempotencyKey: String, selection: MessageSelection, labelMailboxId: Int64) async throws {}
    func undo(idempotencyKey: String, undoToken: String) async throws {}
    func settings() async throws -> [Setting] { [] }
    func setSetting(key: String, value: String) async throws -> Receipt {
        Receipt(command: "set_setting", resultJson: "{}", createdAtMs: 0)
    }
}

@Suite @MainActor struct FilingToastStubTests {
    private func toast(accounts: Int) async throws -> FilingToast {
        let model = FilingModel(source: FilesEverything(), sleep: { _ in try await Task.sleep(for: .seconds(60)) })
        let parts = (0..<accounts).map {
            FilingPart(accountId: "account-\($0)", selection: .occurrenceIds([Int64($0)]), count: $0 + 1)
        }
        _ = await model.perform(.trash, on: FilingSelection(parts: parts), mailboxes: [:])
        return try #require(model.toast)
    }

    private func stub(_ words: String) -> FilingToastView.Stub {
        FilingToastView.Stub(words: words, spoken: words, fill: .systemBlue, ink: .white, outline: nil)
    }

    @Test func severalAccountsLeadTheToastWithTheirStubs() async throws {
        let view = FilingToastView()
        let shown = try await toast(accounts: 2)
        #expect(shown.parts.map(\.count) == [1, 2])
        view.show(shown, stubs: [stub("W 1"), stub("P 2")])
        #expect(view.stubWords == ["W 1", "P 2"])
        #expect(!view.isHidden)
    }

    @Test func pastFourAccountsTheToastShowsThreeAndHowManyMore() async throws {
        let view = FilingToastView()
        view.show(try await toast(accounts: 5), stubs: ["A 1", "B 2", "C 3", "D 4", "E 5"].map(stub))
        #expect(view.stubWords == ["A 1", "B 2", "C 3", "+2"])
    }

    @Test func noStubsAndNoToastShowNone() async throws {
        let view = FilingToastView()
        view.show(try await toast(accounts: 1))
        #expect(view.stubWords.isEmpty)
        view.show(nil, stubs: [stub("W 1")])
        #expect(view.stubWords.isEmpty)
        #expect(view.isHidden)
    }
}
#endif
