import Foundation
import SweetbriarBridge
import Synchronization
import Testing

/// The compose window's send flow (spec/05, 07, 08): settle, queue the
/// current revision under a fresh key, hold for the registered undo
/// window and cancel on Undo. The core calls are faked; the sleeper is gated so the hold is
/// observable without waiting real seconds.
private actor FakeSendSource: SendSource {
    struct Send: Equatable {
        var key: String
        var draftId: String
        var revisionId: String
        var acks: [String]
        var sendAtMs: Int64?
        var unlessAnswered = false
    }
    struct Cancel: Equatable {
        var key: String
        var attemptId: String
    }
    struct NoticeQuery: Equatable {
        var draftId: String
        var revisionId: String
    }

    private(set) var sends: [Send] = []
    private(set) var cancels: [Cancel] = []
    private(set) var reminders: [Int64?] = []
    private(set) var noticeQueries: [NoticeQuery] = []
    private var attemptId = "attempt-1"
    private var conflictOnFirstSend = false
    private var error: (any Error)?
    private var cancellationError: (any Error)?
    private var reminderError: (any Error)?
    private var beforeCancellation: (@Sendable () -> Void)?
    private var notice: CrossAccountNotice?
    private var noticeError: (any Error)?

    func configure(
        attemptId: String = "attempt-1", conflictOnFirstSend: Bool = false,
        error: (any Error)? = nil, cancellationError: (any Error)? = nil,
        beforeCancellation: (@Sendable () -> Void)? = nil,
        notice: CrossAccountNotice? = nil, noticeError: (any Error)? = nil
    ) {
        self.attemptId = attemptId
        self.conflictOnFirstSend = conflictOnFirstSend
        self.error = error
        self.cancellationError = cancellationError
        self.beforeCancellation = beforeCancellation
        self.notice = notice
        self.noticeError = noticeError
    }

    func refuseReminders(_ error: any Error) { reminderError = error }

    func sendDraft(
        idempotencyKey: String, draftId: String, revisionId: String, acks: [String]
    ) async throws -> SendQueued {
        sends.append(
            Send(key: idempotencyKey, draftId: draftId, revisionId: revisionId, acks: acks))
        if acks.isEmpty && conflictOnFirstSend {
            conflictOnFirstSend = false
            throw CoreFailure.conflict(
                detail: "this reply sends from another account; acknowledge cross_account")
        }
        if let error { throw error }
        return SendQueued(
            receipt: Receipt(command: "send_draft", resultJson: "{}", createdAtMs: 0),
            attemptId: attemptId)
    }

    func scheduleSend(
        idempotencyKey: String, draftId: String, revisionId: String, acks: [String],
        sendAtMs: Int64, unlessAnswered: Bool
    ) async throws -> SendQueued {
        sends.append(
            Send(
                key: idempotencyKey, draftId: draftId, revisionId: revisionId, acks: acks,
                sendAtMs: sendAtMs, unlessAnswered: unlessAnswered))
        if let error { throw error }
        return SendQueued(
            receipt: Receipt(command: "schedule_send", resultJson: "{}", createdAtMs: 0),
            attemptId: attemptId)
    }

    func sendScheduledNow(idempotencyKey: String, attemptId: String) async throws -> Receipt {
        fatalError("not part of the compose send flow")
    }
    func setReplyReminder(
        idempotencyKey: String, attemptId: String, remindAtMs: Int64?
    ) async throws -> Receipt {
        reminders.append(remindAtMs)
        if let reminderError { throw reminderError }
        return Receipt(command: "set_reply_reminder", resultJson: "{}", createdAtMs: 0)
    }

    func cancelSend(idempotencyKey: String, attemptId: String) async throws -> Receipt {
        cancels.append(Cancel(key: idempotencyKey, attemptId: attemptId))
        beforeCancellation?()
        if let cancellationError { throw cancellationError }
        return Receipt(command: "cancel_send", resultJson: "{}", createdAtMs: 0)
    }

    func resolveUnknownSend(
        idempotencyKey: String, attemptId: String, resolution: UnknownResolution
    ) async throws -> ResolvedUnknown {
        fatalError("not part of the compose send flow")
    }

    func confirmSendRoute(idempotencyKey: String, attemptId: String) async throws -> Receipt {
        fatalError("not part of the compose send flow")
    }

    func retryRejectedRecipients(idempotencyKey: String, attemptId: String) async throws -> Receipt {
        fatalError("not part of the compose send flow")
    }

    func outBox() async throws -> OutBox {
        fatalError("not part of the compose send flow")
    }

    func crossAccountNotice(
        draftId: String, revisionId: String
    ) async throws -> CrossAccountNotice? {
        noticeQueries.append(NoticeQuery(draftId: draftId, revisionId: revisionId))
        if let noticeError { throw noticeError }
        return notice
    }
}

private actor FakeSendSettingsSource: SendSafetySettingsSource {
    private(set) var reads = 0
    private var answer: [Setting] = [
        Setting(key: SendSafety.undoSecondsKey, value: "7", isDefault: true)
    ]

    func answer(with value: Int) {
        answer = [Setting(key: SendSafety.undoSecondsKey, value: String(value), isDefault: false)]
    }

    func settings() async throws -> [Setting] {
        reads += 1
        return answer
    }

    func setSetting(key: String, value: String) async throws -> Receipt {
        throw CoreFailure.unavailable(reason: "the send model never writes settings")
    }
}

/// A controllable hold clock: every tick waits until released, so Undo
/// happens inside the window and expiry is observable.
private actor GatedSleep {
    private let instant = Mutex(ContinuousClock.now)
    private(set) var requests: [Duration] = []
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func sleep(_ duration: Duration) async {
        guard !Task.isCancelled else { return }
        requests.append(duration)
        if !opened {
            await withCheckedContinuation { waiters.append($0) }
        }
        if !Task.isCancelled { advance(duration) }
    }

    nonisolated func now() -> ContinuousClock.Instant {
        instant.withLock { $0 }
    }

    nonisolated func advance(_ duration: Duration) {
        instant.withLock { $0 += duration }
    }

    func release() {
        opened = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

@MainActor
private final class SettleSpy {
    private(set) var calls = 0
    var revision: String? = "revision-1"
    var error: (any Error)?

    func settle() async throws -> String? {
        calls += 1
        if let error { throw error }
        return revision
    }
}

@MainActor
private final class CloseSpy {
    private(set) var calls = 0
    func close() { calls += 1 }
}

@MainActor
private final class ConfirmationProbe {
    private(set) var calls = 0
    private(set) var notices: [CrossAccountNotice] = []
    var answer = true
    func confirm(_ notice: CrossAccountNotice) async -> Bool {
        calls += 1
        notices.append(notice)
        return answer
    }
}

/// A Keep-remembered ack set the confirmation closure reads; a class,
/// so the closure captures a reference rather than a mutable local.
@MainActor
private final class AcknowledgementBox {
    var acks: Set<String> = []
    func contains(_ ack: String) -> Bool { acks.contains(ack) }
}

private func makeNotice(ack: String = "cross_account:[1]") -> CrossAccountNotice {
    CrossAccountNotice(
        sourceAccountId: "account-source", routeAccountId: "account-route", ack: ack)
}

@MainActor
private func makeModel(
    _ source: FakeSendSource, _ settings: FakeSendSettingsSource, _ sleepBox: GatedSleep,
    _ settle: SettleSpy, _ close: CloseSpy,
    canBegin: @escaping @MainActor () -> Bool = { true },
    confirm: @escaping @MainActor (CrossAccountNotice) async -> Bool = { _ in true },
    acknowledged: @escaping @MainActor (String) -> Bool = { _ in false }
) -> ComposeSendModel {
    ComposeSendModel(
        source: source, settingsSource: settings, draftId: "draft-1",
        canBegin: canBegin,
        settlePendingSave: { try await settle.settle() },
        closeAfterHold: { close.close() },
        confirmCrossAccount: confirm,
        isCrossAccountAcknowledged: acknowledged,
        holdNow: { sleepBox.now() },
        sleep: { duration in await sleepBox.sleep(duration) })
}

@MainActor
private func eventually(_ predicate: @MainActor () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(5)
    while !(await predicate()) {
        if ContinuousClock.now >= deadline { return false }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return true
}

/// After the gate opens, gives any hold still running time to run out:
/// a hold that Undo failed to stop would close the window once more.
@MainActor
private func closes(_ close: CloseSpy, stayAt count: Int) async -> Bool {
    try? await Task.sleep(for: .milliseconds(100))
    return close.calls == count
}

/// What the window would have seen of a send, at each of its renders.
@MainActor
private final class BusyLog {
    var seen: [Bool] = []
}

@MainActor
@Suite(.serialized) struct ComposeSendModelTests {
    /// Refusing marked input happens before `.sending`, so the window
    /// never freezes the editor and commits the composition.
    @Test func aRefusedStartDoesNotPublishBusyOrSettleTheDraft() async throws {
        let log = BusyLog()
        let source = FakeSendSource()
        let settings = FakeSendSettingsSource()
        let settle = SettleSpy()
        let close = CloseSpy()
        let model = makeModel(
            source, settings, GatedSleep(), settle, close, canBegin: { false })
        withObservationTracking {
            _ = model.state
        } onChange: {
            Task { @MainActor in log.seen.append(model.isBusy) }
        }

        #expect(await model.send() == false)
        #expect(await model.schedule(at: Date(timeIntervalSince1970: 1_900_000_000)) == false)
        try await Task.sleep(for: .milliseconds(10))
        #expect(log.seen.allSatisfy { !$0 })
        #expect(model.state == .idle)
        #expect(!model.isBusy)
        #expect(settle.calls == 0)
        #expect(await source.sends.isEmpty)
        #expect(await settings.reads == 0)
        #expect(close.calls == 0)
    }

    @Test func sendSettlesThenQueuesTheCurrentRevisionWithNoAcks() async throws {
        let source = FakeSendSource()
        let settings = FakeSendSettingsSource()
        let sleepBox = GatedSleep()
        let settle = SettleSpy()
        let close = CloseSpy()
        let model = makeModel(source, settings, sleepBox, settle, close)

        #expect(await model.send())

        let send = try #require(await source.sends.first)
        #expect(send.draftId == "draft-1")
        #expect(send.revisionId == "revision-1")
        #expect(send.acks.isEmpty)
        #expect(await source.sends.count == 1)
        #expect(await source.cancels.isEmpty)
        #expect(settle.calls == 1)
        #expect(await settings.reads == 1, "the undo delay is read at send time")
        #expect(model.state == .held(attemptId: "attempt-1", remaining: 7))
        #expect(model.isBusy)

        await sleepBox.release()
        #expect(await eventually({ close.calls == 1 }))
        #expect(model.state == .idle, "the hold ended without Undo")
    }

    /// A scheduled send has no countdown: the window closes and the Out
    /// Box holds the message (spec/08 "Sending").
    @Test func aScheduledSendClosesTheWindowAtOnce() async throws {
        let source = FakeSendSource()
        await source.configure(notice: makeNotice(ack: "ack-1"))
        let settle = SettleSpy()
        let close = CloseSpy()
        let model = makeModel(source, FakeSendSettingsSource(), GatedSleep(), settle, close)

        #expect(await model.schedule(at: Date(timeIntervalSince1970: 1_900_000_000)))

        let send = try #require(await source.sends.first)
        #expect(send.sendAtMs == 1_900_000_000_000)
        #expect(send.revisionId == "revision-1" && send.acks == ["ack-1"])
        #expect(settle.calls == 1 && close.calls == 1)
        #expect(model.state == .scheduled(message: nil))
    }

    /// A reminder counts from the time the message is sent (spec/05
    /// "Answers").
    @Test func theChosenReminderFollowsTheSend() async throws {
        let source = FakeSendSource()
        let close = CloseSpy()
        let model = makeModel(source, FakeSendSettingsSource(), GatedSleep(), SettleSpy(), close)
        let time = Date(timeIntervalSince1970: 1_900_000_000)
        #expect(await model.schedule(at: time))
        #expect(await source.reminders.isEmpty, "none unless chosen")

        let second = makeModel(source, FakeSendSettingsSource(), GatedSleep(), SettleSpy(), close)
        second.reminder = .threeDays
        second.unlessAnswered = true
        #expect(await second.schedule(at: time))
        let due = try #require(ReplyReminder.threeDays.time(after: time))
        #expect(await source.reminders == [Int64(due.timeIntervalSince1970) * 1000])
        #expect(await source.sends.map(\.unlessAnswered) == [false, true])
        #expect(close.calls == 2)
    }

    /// The message is on its way whatever becomes of its reminder. A
    /// scheduled message is already committed, so its warning must not
    /// make the draft editable again.
    @Test func aRefusedReminderLeavesAScheduledMessageCommittedAndFrozen() async throws {
        let source = FakeSendSource()
        await source.refuseReminders(CoreFailure.unavailable(reason: "not now"))
        let close = CloseSpy()
        let model = makeModel(source, FakeSendSettingsSource(), GatedSleep(), SettleSpy(), close)
        model.reminder = .oneDay

        #expect(await model.schedule(at: Date(timeIntervalSince1970: 1_900_000_000)))
        guard case .scheduled(let message) = model.state, let message else {
            Issue.record("the missing reminder shows: \(model.state)")
            return
        }
        #expect(message.hasPrefix("The message is scheduled. The reminder couldn't be set"))
        #expect(model.isBusy)
        #expect(close.calls == 0)
        #expect(await !model.send())
        #expect(model.state == .scheduled(message: message))
        #expect(await !model.undo())
        #expect(await source.sends.count == 1)

        #expect(model.reminderError != nil)

        let direct = makeModel(source, FakeSendSettingsSource(), GatedSleep(), SettleSpy(), close)
        direct.reminder = .oneDay
        #expect(await direct.send())
        #expect(direct.state == .held(attemptId: "attempt-1", remaining: 7))
        #expect(direct.reminderError != nil)
    }

    /// Another time is another action; the same time again is a retry.
    @Test func aRefusedScheduleKeepsTheWindowAndItsKey() async throws {
        let source = FakeSendSource()
        await source.configure(error: CoreFailure.unavailable(reason: "not now"))
        let close = CloseSpy()
        let model = makeModel(source, FakeSendSettingsSource(), GatedSleep(), SettleSpy(), close)
        let time = Date(timeIntervalSince1970: 1_900_000_000)

        #expect(await !model.schedule(at: time))
        guard case .failed = model.state else {
            Issue.record("the refusal shows: \(model.state)")
            return
        }
        #expect(close.calls == 0)
        await model.schedule(at: time)
        await model.schedule(at: time.addingTimeInterval(60))

        let keys = await source.sends.map(\.key)
        #expect(keys.count == 3 && keys[0] == keys[1] && keys[1] != keys[2])
    }

    /// The scheduled condition is part of the action: retrying with a
    /// different "unless someone replies" choice cannot replay the old
    /// success receipt and keep the old condition.
    @Test func changingUnlessAnsweredStartsANewScheduledAction() async throws {
        let source = FakeSendSource()
        await source.configure(error: CoreFailure.unavailable(reason: "not now"))
        let model = makeModel(
            source, FakeSendSettingsSource(), GatedSleep(), SettleSpy(), CloseSpy())
        let time = Date(timeIntervalSince1970: 1_900_000_000)

        #expect(await !model.schedule(at: time))
        model.unlessAnswered = true
        #expect(await !model.schedule(at: time))
        #expect(await !model.schedule(at: time))

        let sends = await source.sends
        #expect(sends.count == 3)
        #expect(sends[0].key != sends[1].key)
        #expect(sends[1].key == sends[2].key)
        #expect(sends.map(\.unlessAnswered) == [false, true, true])
    }

    @Test func anUnacknowledgedNoticeAsksAndSendPassesItsAck() async throws {
        let source = FakeSendSource()
        await source.configure(notice: makeNotice(ack: "ack-1"))
        let settings = FakeSendSettingsSource()
        let sleepBox = GatedSleep()
        let settle = SettleSpy()
        let close = CloseSpy()
        let probe = ConfirmationProbe()
        let model = makeModel(
            source, settings, sleepBox, settle, close,
            confirm: { notice in await probe.confirm(notice) })

        #expect(await model.send())

        #expect(await source.sends.count == 1)
        #expect(await source.sends.first?.acks == ["ack-1"])
        #expect(await source.noticeQueries.count == 1)
        #expect(await source.noticeQueries.first?.revisionId == "revision-1")
        #expect(await source.noticeQueries.first?.draftId == "draft-1")
        #expect(probe.calls == 1)
        #expect(probe.notices.first?.ack == "ack-1")

        await sleepBox.release()
        #expect(await eventually({ close.calls == 1 }))
    }

    @Test func aCancelledConfirmationSendsNothing() async throws {
        let source = FakeSendSource()
        await source.configure(notice: makeNotice(ack: "ack-1"))
        let settings = FakeSendSettingsSource()
        let sleepBox = GatedSleep()
        let settle = SettleSpy()
        let close = CloseSpy()
        let probe = ConfirmationProbe()
        probe.answer = false
        let model = makeModel(
            source, settings, sleepBox, settle, close,
            confirm: { notice in await probe.confirm(notice) })

        #expect(!(await model.send()))

        #expect(await source.sends.isEmpty)
        #expect(probe.calls == 1)
        #expect(model.state == .idle)
        #expect(!model.isBusy)
        #expect(close.calls == 0)
    }

    @Test func aKeepRememberedAckSendsWithoutAsking() async throws {
        let source = FakeSendSource()
        await source.configure(notice: makeNotice(ack: "ack-1"))
        let settings = FakeSendSettingsSource()
        let sleepBox = GatedSleep()
        let settle = SettleSpy()
        let close = CloseSpy()
        let probe = ConfirmationProbe()
        let model = makeModel(
            source, settings, sleepBox, settle, close,
            confirm: { notice in await probe.confirm(notice) },
            acknowledged: { $0 == "ack-1" })

        #expect(await model.send())

        #expect(await source.sends.first?.acks == ["ack-1"])
        #expect(probe.calls == 0, "a Keep-remembered ack does not ask again")

        await sleepBox.release()
        #expect(await eventually({ close.calls == 1 }))
    }

    @Test func aChangedAckAsksAgain() async throws {
        let source = FakeSendSource()
        await source.configure(notice: makeNotice(ack: "ack-1"))
        let settings = FakeSendSettingsSource()
        let sleepBox = GatedSleep()
        let settle = SettleSpy()
        let close = CloseSpy()
        let probe = ConfirmationProbe()
        let acknowledged = AcknowledgementBox()
        let model = makeModel(
            source, settings, sleepBox, settle, close,
            confirm: { notice in await probe.confirm(notice) },
            acknowledged: { acknowledged.contains($0) })

        #expect(await model.send())
        #expect(probe.calls == 1)
        #expect(await model.undo())

        // Keep remembers the first ack; resending the same revision
        // passes it without asking (spec/08).
        acknowledged.acks.insert("ack-1")
        #expect(await model.send())
        #expect(probe.calls == 1)
        #expect(await source.sends.last?.acks == ["ack-1"])
        #expect(await model.undo())

        // A changed revision ack asks again (spec/05, 08).
        await source.configure(notice: makeNotice(ack: "ack-2"))
        #expect(await model.send())
        #expect(probe.calls == 2)
        #expect(await source.sends.last?.acks == ["ack-2"])

        await sleepBox.release()
        #expect(await eventually({ close.calls == 1 }))
    }

    @Test func aFailingNoticeQueryDoesNotSend() async throws {
        let source = FakeSendSource()
        await source.configure(noticeError: CoreFailure.unavailable(reason: "offline"))
        let settings = FakeSendSettingsSource()
        let sleepBox = GatedSleep()
        let settle = SettleSpy()
        let close = CloseSpy()
        let model = makeModel(source, settings, sleepBox, settle, close)

        #expect(!(await model.send()))

        #expect(await source.sends.isEmpty)
        #expect(await source.noticeQueries.count == 1)
        #expect(model.state == .failed(message: "Unavailable: offline"))
        #expect(!model.isBusy)
    }

    @Test func aCrossAccountConflictShowsItsMessageAndSendsNothingMore() async throws {
        // Without a notice the core's refusal is shown as is (spec/08).
        let source = FakeSendSource()
        await source.configure(conflictOnFirstSend: true)
        let settings = FakeSendSettingsSource()
        let sleepBox = GatedSleep()
        let settle = SettleSpy()
        let close = CloseSpy()
        let model = makeModel(source, settings, sleepBox, settle, close)

        #expect(!(await model.send()))

        #expect(await source.sends.count == 1)
        #expect(await source.sends.first?.acks.isEmpty == true)
        #expect(await source.cancels.isEmpty)
        guard case .failed(let message) = model.state else {
            Issue.record("expected the refusal to show, got \(model.state)")
            return
        }
        #expect(message.contains("another account"))
        #expect(!model.isBusy, "a refused send leaves the draft editable")
        #expect(close.calls == 0)
    }

    @Test func undoWithinTheHoldCancelsExactlyOnceAndNeverResends() async throws {
        let source = FakeSendSource()
        let settings = FakeSendSettingsSource()
        let sleepBox = GatedSleep()
        let settle = SettleSpy()
        let close = CloseSpy()
        let model = makeModel(source, settings, sleepBox, settle, close)
        #expect(await model.send())

        #expect(await model.undo())

        #expect(await source.cancels.count == 1)
        let cancel = try #require(await source.cancels.first)
        #expect(cancel.attemptId == "attempt-1")
        #expect(await source.sends.count == 1, "Undo must not queue another attempt")
        #expect(model.state == .idle)
        #expect(!model.isBusy, "the draft is editable again after Undo")
        #expect(close.calls == 0, "Undo cancels before the window closes")

        // A next send starts a fresh action, not a replay of the cancelled one.
        settle.revision = "revision-2"
        #expect(await model.send())
        #expect(await source.sends.count == 2)
        await sleepBox.release()
        #expect(await eventually({ close.calls == 1 }))
        #expect(await closes(close, stayAt: 1), "the undone hold must never close the window")
    }

    @Test func aConflictDuringUndoLeavesTheCommittedMessageFrozen() async throws {
        let source = FakeSendSource()
        await source.configure(cancellationError: CoreFailure.conflict(detail: "the hold already ended"))
        let settings = FakeSendSettingsSource()
        let sleepBox = GatedSleep()
        let settle = SettleSpy()
        let close = CloseSpy()
        let model = makeModel(source, settings, sleepBox, settle, close)
        #expect(await model.send())

        #expect(!(await model.undo()))

        #expect(await source.cancels.count == 1)
        #expect(await source.sends.count == 1)
        #expect(model.state == .committed(message: "Conflict: the hold already ended"))
        #expect(model.isBusy)
        #expect(await !model.send(), "the committed message cannot be sent again")
        #expect(await source.sends.count == 1)
        #expect(close.calls == 0)

        await sleepBox.release()
        #expect(await closes(close, stayAt: 0), "the undone hold must never close the window")
    }

    /// A cancel that fails for any reason but `Conflict` leaves the
    /// attempt held in the core: the hold and Undo stay, and the retry
    /// replays the same key.
    @Test func aTransientCancelFailureKeepsTheHoldAndTheRetryReplaysItsKey() async throws {
        let source = FakeSendSource()
        await source.configure(cancellationError: CoreFailure.unavailable(reason: "store busy"))
        let settings = FakeSendSettingsSource()
        let sleepBox = GatedSleep()
        let settle = SettleSpy()
        let close = CloseSpy()
        let model = makeModel(source, settings, sleepBox, settle, close)
        #expect(await model.send())

        #expect(!(await model.undo()))
        guard case .held(let attemptId, _) = model.state else {
            Issue.record("a transient cancel failure must keep the hold, got \(model.state)")
            return
        }
        #expect(attemptId == "attempt-1")
        #expect(model.undoError == "Unavailable: store busy")

        await source.configure(cancellationError: nil)
        #expect(await model.undo())
        let cancels = await source.cancels
        #expect(cancels.count == 2)
        #expect(cancels.map(\.key) == [cancels[0].key, cancels[0].key], "the retry replays its key")
        #expect(model.state == .idle)
        #expect(model.undoError == nil)
        #expect(close.calls == 0)

        await sleepBox.release()
        #expect(await closes(close, stayAt: 0), "the undone hold must never close the window")
    }

    /// A cancel that fails after the core's hold has run out must not
    /// start a fresh countdown from the value Undo was clicked at: the
    /// hold is over, so the window closes as it would have.
    @Test func aCancelThatFailsAfterTheHoldExpiredEndsTheHold() async throws {
        let source = FakeSendSource()
        let sleepBox = GatedSleep()
        await source.configure(
            cancellationError: CoreFailure.unavailable(reason: "store busy"),
            beforeCancellation: { sleepBox.advance(.milliseconds(5500)) })
        let settings = FakeSendSettingsSource()
        await settings.answer(with: 5)
        let settle = SettleSpy()
        let close = CloseSpy()
        let model = makeModel(source, settings, sleepBox, settle, close)
        #expect(await model.send())
        guard case .held(_, 5) = model.state else {
            Issue.record("the hold must start at the registered window, got \(model.state)")
            return
        }

        #expect(!(await model.undo()))
        #expect(await eventually { model.state == .idle })
        #expect(close.calls == 1)
        #expect(model.undoError == nil)

        await sleepBox.release()
        #expect(await closes(close, stayAt: 1), "the expired hold must close the window once")
    }

    @Test func aFailedUndoSleepsOnlyUntilTheOriginalDeadline() async {
        let source = FakeSendSource()
        let sleepBox = GatedSleep()
        await source.configure(
            cancellationError: CoreFailure.unavailable(reason: "store busy"),
            beforeCancellation: { sleepBox.advance(.milliseconds(4500)) })
        let settings = FakeSendSettingsSource()
        await settings.answer(with: 5)
        let close = CloseSpy()
        let model = makeModel(source, settings, sleepBox, SettleSpy(), close)
        #expect(await model.send())
        #expect(await eventually { await sleepBox.requests.count == 1 })

        #expect(!(await model.undo()))
        #expect(await eventually { await sleepBox.requests.count == 2 })
        #expect(await sleepBox.requests.last == .milliseconds(500))
        #expect(model.state == .held(attemptId: "attempt-1", remaining: 1))

        await sleepBox.release()
        #expect(await eventually { close.calls == 1 })
    }

    /// A retried Undo that meets a `Conflict` ends the hold: the
    /// earlier transient failure's Undo error goes with it, so the
    /// failed state never shows a stale reason beside its own.
    @Test func aConflictAfterATransientCancelFailureClearsTheUndoError() async throws {
        let source = FakeSendSource()
        await source.configure(cancellationError: CoreFailure.unavailable(reason: "store busy"))
        let settings = FakeSendSettingsSource()
        let sleepBox = GatedSleep()
        let settle = SettleSpy()
        let close = CloseSpy()
        let model = makeModel(source, settings, sleepBox, settle, close)
        #expect(await model.send())

        #expect(!(await model.undo()))
        #expect(model.undoError == "Unavailable: store busy")

        await source.configure(
            cancellationError: CoreFailure.conflict(detail: "the hold already ended"))
        #expect(!(await model.undo()))
        #expect(model.state == .committed(message: "Conflict: the hold already ended"))
        #expect(model.isBusy)
        #expect(model.undoError == nil)

        await sleepBox.release()
        #expect(await closes(close, stayAt: 0), "the ended hold must never close the window")
    }

    @Test func anyOtherErrorShowsItsMessageAndKeepsTheDraftEditable() async throws {
        let source = FakeSendSource()
        await source.configure(error: CoreFailure.unavailable(reason: "offline"))
        let settings = FakeSendSettingsSource()
        let sleepBox = GatedSleep()
        let settle = SettleSpy()
        let close = CloseSpy()
        let model = makeModel(source, settings, sleepBox, settle, close)

        #expect(!(await model.send()))

        #expect(model.state == .failed(message: "Unavailable: offline"))
        #expect(!model.isBusy)
        #expect(await source.cancels.isEmpty)
        #expect(close.calls == 0)
    }

    @Test func aRetryReplaysTheActionKeyAndANewRevisionStartsAFreshOne() async throws {
        let source = FakeSendSource()
        await source.configure(error: CoreFailure.unavailable(reason: "offline"))
        let settings = FakeSendSettingsSource()
        let sleepBox = GatedSleep()
        let settle = SettleSpy()
        let close = CloseSpy()
        let model = makeModel(source, settings, sleepBox, settle, close)
        #expect(!(await model.send()))
        await source.configure(error: nil)

        #expect(await model.send(), "an unchanged retry of the same action")
        #expect(await source.sends.count == 2)
        let failed = try #require(await source.sends.first)
        let retried = try #require(await source.sends.dropFirst().first)
        #expect(retried.key == failed.key)

        #expect(await model.undo())
        settle.revision = "revision-2"
        #expect(await model.send())
        #expect(await source.sends.count == 3)
        let edited = try #require(await source.sends.dropFirst(2).first)
        #expect(edited.key != retried.key, "a new saved revision is a new user action")
        #expect(edited.revisionId == "revision-2")

        await sleepBox.release()
        #expect(await eventually({ close.calls == 1 }))
        #expect(await closes(close, stayAt: 1), "the undone hold must never close the window")
    }

    @Test func theUndoDelayIsReadAtSendTime() async throws {
        let source = FakeSendSource()
        let settings = FakeSendSettingsSource()
        await settings.answer(with: 10)
        let sleepBox = GatedSleep()
        let settle = SettleSpy()
        let close = CloseSpy()
        let model = makeModel(source, settings, sleepBox, settle, close)

        #expect(await model.send())
        #expect(model.state == .held(attemptId: "attempt-1", remaining: 10))
        #expect(await settings.reads == 1)
        #expect(await model.undo())

        await settings.answer(with: 30)
        #expect(await model.send())
        #expect(model.state == .held(attemptId: "attempt-1", remaining: 30))
        #expect(await settings.reads == 2, "each send reads the current setting")

        await sleepBox.release()
        #expect(await eventually({ close.calls == 1 }))
        #expect(await closes(close, stayAt: 1), "the undone hold must never close the window")
    }
}
