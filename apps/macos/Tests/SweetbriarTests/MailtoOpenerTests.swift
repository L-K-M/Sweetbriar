import Foundation
import Observation
import SweetbriarBridge
import Testing

#if canImport(Sweetbriar)
    @testable import Sweetbriar

    /// What the opener asks of the app, and what it did.
    @MainActor
    @Observable
    private final class Desk {
        var admission = MailtoOpener.Admission.later
        @ObservationIgnored private(set) var composed: [[String]] = []
        @ObservationIgnored private(set) var refusals: [any Error] = []

        func opener() -> MailtoOpener {
            MailtoOpener(
                admission: { self.admission }, compose: { self.composed.append($0.to) },
                refuse: { self.refusals.append($0) })
        }

        /// The change reaches the opener with the main actor's next turns.
        func become(_ admission: MailtoOpener.Admission) async {
            self.admission = admission
            for _ in 0..<20 { await Task.yield() }
        }
    }

    private func link(_ name: String) -> URL { URL(string: "mailto:\(name)@example.test")! }

    @MainActor
    @Suite struct MailtoOpenerTests {
        /// The click that launched the app comes before the archive's first
        /// health read, and must not get lost.
        @Test func aLinkWaitsUntilADraftCanBeWritten() async {
            let desk = Desk()
            let opener = desk.opener()
            #expect(opener.open(link("ana")))
            #expect(opener.open(link("bo")))
            #expect(desk.composed.isEmpty)

            await desk.become(.now)
            #expect(desk.composed == [["ana@example.test"], ["bo@example.test"]])
            #expect(opener.open(link("cy")))
            #expect(desk.composed.count == 3)

            // Again later, as during a restore.
            await desk.become(.later)
            #expect(opener.open(link("di")))
            #expect(desk.composed.count == 3)
            await desk.become(.now)
            #expect(desk.composed.last == ["di@example.test"])
            #expect(desk.refusals.isEmpty)
        }

        @Test func anArchiveThatCannotTakeDraftsRefusesWithItsReason() async {
            let desk = Desk()
            let opener = desk.opener()
            #expect(opener.open(link("ana")))
            #expect(opener.open(link("bo")))
            await desk.become(.never(reason: "damaged"))
            #expect(desk.refusals.count == 1, "one message for both")

            #expect(!opener.open(link("cy")))
            #expect(desk.refusals.count == 2)
            #expect(desk.composed.isEmpty)
        }

        /// Links that come after the archive failed to open are refused,
        /// not kept for a day that never comes.
        @Test func aFailedOpenDropsTheWaitingLinksAndRefusesLaterOnes() {
            let desk = Desk()
            let opener = desk.opener()
            #expect(opener.open(link("ana")))
            opener.fail(CoreFailure.locked)
            #expect(desk.refusals.count == 1)
            #expect(!opener.open(link("bo")))
            #expect(desk.refusals.count == 2)
            #expect(desk.composed.isEmpty)
        }

        @Test func aFullQueueAndABadLinkAreRefused() {
            let desk = Desk()
            let opener = desk.opener()
            for index in 0..<MailtoLinkQueue.capacity {
                #expect(opener.open(link("user\(index)")))
            }
            #expect(!opener.open(link("late")))
            #expect(!opener.open(URL(string: "mailto:?subject=%FF")!))
            #expect(desk.refusals.count == 2)
        }
    }
#endif
