import AppKit
import SweetbriarBridge
import Testing

#if canImport(Sweetbriar)
    @testable import Sweetbriar

    private func row(
        _ state: AttemptState, sendAtMs: Int64? = nil, waitsForConfirmation: Bool = false
    ) -> OutBoxRow {
        OutBoxRow(
            attemptId: UUID().uuidString, draftId: "d", accountId: "a", identityId: "i",
            envelopeFrom: "me@example.test", subject: "Lunch", recipients: [], state: state,
            createdAtMs: 0, updatedAtMs: 0, holdUntilMs: 0, sendAtMs: sendAtMs, resolvedAtMs: nil,
            sendRequestedAtMs: nil, protonDraftId: nil, finalReply: nil, resolution: nil,
            sentCopy: .serverSaves, waitsForConfirmation: waitsForConfirmation,
            sentCopyAppeared: false, sentCopyWarning: false, evidence: [])
    }

    /// The Out Box and the user of one test.
    @MainActor
    private final class Bench {
        var live: [OutBoxRow]
        var answer = UnsentMailCheck.Answer.cancel
        private(set) var asked: [Int] = []
        private(set) var quits = 0
        var failure: (any Error)?
        init(_ live: [OutBoxRow]) { self.live = live }

        func check(patience: Duration = .seconds(60)) -> UnsentMailCheck {
            UnsentMailCheck(
                outBox: {
                    if let failure = self.failure { throw failure }
                    return OutBox(live: self.live, history: [])
                },
                interval: .milliseconds(1), patience: patience,
                ask: { count in
                    self.asked.append(count)
                    return self.answer
                },
                quit: { self.quits += 1 })
        }

        func untilQuit() async throws {
            for _ in 0..<2_000 where quits == 0 { try await Task.sleep(for: .milliseconds(5)) }
            #expect(quits == 1)
        }
    }

    @MainActor
    @Suite struct UnsentMailCheckTests {
        @Test func onlyMailOnItsWayHoldsAQuitBack() {
            let box = OutBox(
                live: [
                    row(.held), row(.queued), row(.submitting),
                    row(.held, sendAtMs: 1), row(.queued, waitsForConfirmation: true),
                    row(.outcomeUnknown), row(.failed), row(.accepted),
                ], history: [row(.cancelled)])
            #expect(UnsentMailCheck.count(in: box) == 3)
        }

        @Test func aQuitWithNothingOnItsWayAsksNothing() async {
            let bench = Bench([row(.held, sendAtMs: 1)])
            #expect(await bench.check().mayQuit())
            #expect(bench.asked.isEmpty)
        }

        @Test func theUserDecides() async {
            let bench = Bench([row(.queued), row(.held)])
            let check = bench.check()
            #expect(await !check.mayQuit())
            bench.answer = .quitAnyway
            #expect(await check.mayQuit())
            #expect(bench.asked == [2, 2])
            #expect(bench.quits == 0)
        }

        @Test func quitWhenSentQuitsOnceTheMailIsOut() async throws {
            let bench = Bench([row(.held)])
            bench.answer = .quitWhenSent
            let check = bench.check()
            #expect(await !check.mayQuit())
            try await Task.sleep(for: .milliseconds(50))
            #expect(bench.quits == 0)

            bench.live = []
            try await bench.untilQuit()
            #expect(await check.mayQuit(), "that quit goes through")
        }

        /// An Out Box that can't be read says nothing about the mail in it.
        @Test func quitWhenSentOutlastsAFailedRead() async throws {
            let bench = Bench([row(.held)])
            bench.answer = .quitWhenSent
            let check = bench.check()
            #expect(await !check.mayQuit())
            bench.failure = CoreFailure.unavailable(reason: "The store is busy.")
            try await Task.sleep(for: .milliseconds(50))
            #expect(bench.quits == 0)

            bench.failure = nil
            bench.live = []
            try await bench.untilQuit()
        }

        @Test func anUnreadableOutBoxHoldsNoQuitBack() async {
            let bench = Bench([row(.held)])
            bench.failure = CoreFailure.unavailable(reason: "The store is closed.")
            #expect(await bench.check().mayQuit())
            #expect(bench.asked.isEmpty)
        }

        /// A message that can't be sent: the quit comes back, and asks.
        @Test func quitWhenSentGivesUpAfterAWhile() async throws {
            let bench = Bench([row(.queued)])
            bench.answer = .quitWhenSent
            let check = bench.check(patience: .milliseconds(20))
            #expect(await !check.mayQuit())
            try await bench.untilQuit()

            bench.answer = .cancel
            #expect(await !check.mayQuit())
            #expect(bench.asked == [1, 1])
        }

        /// A compose window closes by itself once its undo window ends. The
        /// question must stay up, or the quit would never get its answer.
        @Test(.timeLimit(.minutes(1))) func theQuestionOutlivesTheWindowInFront() async throws {
            let compose = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                styleMask: [.titled, .closable], backing: .buffered, defer: false)
            compose.isReleasedWhenClosed = false
            compose.orderFrontRegardless()
            let answer = Task { await UnsentMailCheck.askUser(1) }

            var cancel: NSButton?
            while cancel == nil {
                try await Task.sleep(for: .milliseconds(10))
                cancel = NSApp.windows.filter(\.isVisible).lazy.compactMap(cancelButton).first
            }
            compose.close()
            try await Task.sleep(for: .milliseconds(50))
            let question = try #require(cancel?.window)
            #expect(question.isVisible && question.sheetParent == nil)
            cancel?.performClick(nil)
            #expect(await answer.value == .cancel)
        }

        /// The question's Cancel, when `window` is the question.
        private func cancelButton(in window: NSWindow) -> NSButton? {
            func buttons(_ view: NSView) -> [NSButton] {
                view.subviews.flatMap { ($0 as? NSButton).map { [$0] } ?? buttons($0) }
            }
            let all = window.contentView.map(buttons) ?? []
            guard all.contains(where: { $0.title == "Quit When Sent" }) else { return nil }
            return all.first { $0.title == "Cancel" }
        }
    }
#endif
