// The Out Box pane (spec/08 "Out Box"): a recipient sent in clear is
// named in the details, the selection follows the attempt the user
// chose when a reload adds rows above it, and an action in flight
// holds the pane's retirement. And the list pane that holds it says
// when it shows another pane.

import AppKit
import Foundation
import SweetbriarBridge
import Testing

#if canImport(Sweetbriar)
    @testable import Sweetbriar
#endif

/// Opens once; every waiter before and after resumes.
private actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}

@MainActor
private final class Flag {
    var isSet = false
}

/// An Out Box whose contents the test sets; Cancel Send can be held at
/// a gate, and the other actions aren't used.
private actor FakeOutBoxSource: SendSource {
    private var box = OutBox(live: [], history: [])
    private var cancelGate: Gate?
    private(set) var cancels = 0

    func set(_ box: OutBox) { self.box = box }
    func gateCancels(_ gate: Gate) { cancelGate = gate }

    func outBox() async throws -> OutBox { box }

    func sendDraft(
        idempotencyKey: String, draftId: String, revisionId: String, acks: [String]
    ) async throws -> SendQueued {
        throw CoreFailure.unavailable(reason: "not part of the Out Box pane")
    }

    func scheduleSend(
        idempotencyKey: String, draftId: String, revisionId: String, acks: [String],
        sendAtMs: Int64, unlessAnswered: Bool
    ) async throws -> SendQueued {
        throw CoreFailure.unavailable(reason: "not part of the Out Box pane")
    }
    func sendScheduledNow(idempotencyKey: String, attemptId: String) async throws -> Receipt {
        throw CoreFailure.unavailable(reason: "not part of the Out Box pane")
    }
    func setReplyReminder(
        idempotencyKey: String, attemptId: String, remindAtMs: Int64?
    ) async throws -> Receipt {
        throw CoreFailure.unavailable(reason: "not part of the Out Box pane")
    }
    func cancelSend(idempotencyKey: String, attemptId: String) async throws -> Receipt {
        cancels += 1
        await cancelGate?.wait()
        return Receipt(command: "cancel_send", resultJson: "{}", createdAtMs: 0)
    }

    func resolveUnknownSend(
        idempotencyKey: String, attemptId: String, resolution: UnknownResolution
    ) async throws -> ResolvedUnknown {
        throw CoreFailure.unavailable(reason: "not part of this test")
    }

    func confirmSendRoute(idempotencyKey: String, attemptId: String) async throws -> Receipt {
        throw CoreFailure.unavailable(reason: "not part of this test")
    }

    func retryRejectedRecipients(idempotencyKey: String, attemptId: String) async throws -> Receipt {
        throw CoreFailure.unavailable(reason: "not part of this test")
    }

    func crossAccountNotice(
        draftId: String, revisionId: String
    ) async throws -> CrossAccountNotice? {
        throw CoreFailure.unavailable(reason: "the Out Box never queries a notice")
    }
}

private func heldRow(_ attemptId: String, sendAtMs: Int64? = nil) -> OutBoxRow {
    OutBoxRow(
        attemptId: attemptId, draftId: "draft-\(attemptId)", accountId: "a1",
        identityId: "i1", envelopeFrom: "me@example.test", subject: "Subject \(attemptId)", recipients: [], state: .held,
        createdAtMs: 1_699_999_999_000, updatedAtMs: 1_700_000_000_000,
        holdUntilMs: 1_700_000_005_000, sendAtMs: sendAtMs, resolvedAtMs: nil, sendRequestedAtMs: nil,
        protonDraftId: nil, finalReply: nil, resolution: nil,
        sentCopy: .serverSaves, waitsForConfirmation: false,
        sentCopyAppeared: true, sentCopyWarning: false, evidence: [])
}

#if canImport(Sweetbriar)
    @MainActor
    @Test func outBoxAttemptRowsUseTheFullHeightAroundTheHistoryHeader() async throws {
        let fake = FakeOutBoxSource()
        await fake.set(OutBox(live: [heldRow("live")], history: [heldRow("history")]))
        let model = OutBoxModel(source: fake)
        let pane = OutBoxViewController(model: model)
        _ = pane.view
        await model.reload()
        pane.render()

        #expect(pane.tableView(pane.tableView, heightOfRow: 0) == 74)
        #expect(pane.tableView(pane.tableView, heightOfRow: 1) == 24)
        #expect(pane.tableView(pane.tableView, heightOfRow: 2) == 74)
    }

    /// A recipient Proton was asked to send in clear says so; one sent
    /// to its Proton keys, and one whose scheme isn't known yet, don't.
    @MainActor
    @Test func outBoxDetailsNameARecipientSentInClear() {
        let clear = OutBoxRecipient(
            address: "pat@example.net", kind: .cc, state: .sent, scheme: .clear)
        #expect(
            OutBoxViewController.recipientLine(clear)
                == "Cc: pat@example.net — Sent · Not end-to-end encrypted")

        let sealed = OutBoxRecipient(
            address: "sam@proton.example", kind: .to, state: .sent, scheme: .internal)
        #expect(OutBoxViewController.recipientLine(sealed) == "To: sam@proton.example — Sent")

        let unknown = OutBoxRecipient(address: "kim@example.org", kind: .to, state: .pending)
        #expect(
            OutBoxViewController.recipientLine(unknown) == "To: kim@example.org — Pending")
    }

    /// VoiceOver gets the same update time the row draws, while a
    /// scheduled row keeps its single send-time phrase.
    @MainActor
    @Test func outBoxVoiceOverIncludesTheDisplayedUpdateTime() async throws {
        let fake = FakeOutBoxSource()
        await fake.set(OutBox(
            live: [heldRow("plain")],
            history: [heldRow("scheduled", sendAtMs: 1_700_000_000_000)]))
        let model = OutBoxModel(source: fake)
        await model.reload()

        let plain = OutBoxRowView(identifier: NSUserInterfaceItemIdentifier("plain"))
        plain.configure(model.rows[0], appearance: nil)
        let updated = Date(timeIntervalSince1970: 1_700_000_000).formatted(
            Date.FormatStyle(date: .abbreviated, time: .shortened))
        let plainLabel = try #require(plain.accessibilityLabel())
        #expect(plainLabel.contains("Updated \(updated)"))

        let scheduled = OutBoxRowView(identifier: NSUserInterfaceItemIdentifier("scheduled"))
        scheduled.configure(model.rows[1], appearance: nil)
        let scheduledLabel = try #require(scheduled.accessibilityLabel())
        #expect(!scheduledLabel.contains("Updated"))
        #expect(scheduledLabel.contains(model.rows[1].status))
    }

    /// A new attempt above the selected one moves it down a row; the
    /// selection moves with it instead of landing on the newcomer.
    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func outBoxSelectionFollowsItsAttemptWhenARowArrivesAbove() async throws {
        let fake = FakeOutBoxSource()
        await fake.set(OutBox(live: [heldRow("a")], history: []))
        let model = OutBoxModel(source: fake)
        let pane = OutBoxViewController(model: model)
        _ = pane.view
        await model.reload()
        pane.render()

        pane.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        #expect(pane.tableView.selectedRow == 0)

        await fake.set(OutBox(live: [heldRow("new"), heldRow("a")], history: []))
        await model.reload()
        pane.render()

        #expect(pane.tableView.selectedRow == 1, "the selection stays on attempt a")
    }

    /// An archive restore waits for the pane's retirement before it
    /// swaps the archive, so an action still writing holds it.
    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func outBoxRetirementWaitsForAnActionInFlight() async throws {
        let fake = FakeOutBoxSource()
        await fake.set(OutBox(live: [heldRow("a")], history: []))
        let gate = Gate()
        await fake.gateCancels(gate)
        let model = OutBoxModel(source: fake)
        let pane = OutBoxViewController(model: model)
        _ = pane.view
        await model.reload()

        pane.perform(.cancelSend, on: "a")
        var tries = 0
        while await fake.cancels == 0, tries < 500 {
            tries += 1
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await fake.cancels == 1)

        pane.retire()
        let retired = Flag()
        let waiting = Task { @MainActor in
            await pane.waitForRetirement()
            retired.isSet = true
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(!retired.isSet, "the cancel is still writing to the old archive")

        await gate.open()
        await waiting.value
        #expect(retired.isSet)
    }

    /// Drafts and the Out Box replace the messages: the list pane says
    /// so as it changes, so the main window can end the filing flight
    /// over the rows (spec/08).
    @MainActor
    @Test func theListPaneSaysWhenAnotherPaneShows() {
        let panes = ListPaneController(
            messages: NSViewController(), drafts: DraftsListViewController(model: DraftListModel(source: NoDrafts())),
            outBox: OutBoxViewController(model: OutBoxModel(source: FakeOutBoxSource())))
        let shown = ShownPanes()
        panes.onShow = { shown.panes.append($0) }
        panes.show(.messages)
        panes.show(.drafts)
        panes.show(.drafts)
        panes.show(.outBox)
        panes.show(.messages)
        #expect(shown.panes == [.drafts, .outBox, .messages])
    }

    @MainActor
    private final class ShownPanes {
        var panes: [ListPaneController.Pane] = []
    }

    private struct NoDrafts: DraftListSource {
        func drafts() async throws -> [DraftSummary] { [] }
    }
#endif
