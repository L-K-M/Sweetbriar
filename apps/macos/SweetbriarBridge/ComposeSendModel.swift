// Sending in the compose window across the L1 boundary (spec/05
// "Outbox state machine", spec/08 "Sending"): settle the pending save,
// queue the current revision under a fresh key, hold the attempt for the
// registered undo window, and cancel it on Undo. The window's own close
// stays in the shell. A cross-account reply queries the core's notice
// first: a Keep-remembered acknowledgement is passed without asking,
// otherwise the window confirms and its answer is sent as the ack
// (spec/08 "Cross-account check").

import Foundation
import Observation

/// One compose window's send flow over `SendSource` (spec/05, 07, 08).
/// The window supplies its pending-save settle and its close; tests
/// substitute fakes and a controllable sleeper.
@MainActor
@Observable
public final class ComposeSendModel {
    public enum State: Equatable {
        case idle
        case sending
        case held(attemptId: String, remaining: Int)
        /// The send committed, but the window remains open to explain a
        /// late warning. It is frozen: editing or sending again is unsafe.
        case committed(message: String)
        /// The message is queued for later; the draft is no longer editable.
        /// A warning explains a missing reminder while the Out Box still
        /// owns the attempt.
        case scheduled(message: String?)
        case failed(message: String)
    }

    /// Settle the window's pending save the way Save/Close already do;
    /// answer the current saved revision id, nil when nothing is saved.
    public typealias SettlePendingSave = @MainActor () async throws -> String?
    /// Close the compose window after the hold ends without Undo.
    public typealias CloseAfterHold = @MainActor () -> Void
    /// The window's answer to a cross-account notice at Send (spec/08):
    /// true sends with its acknowledgement, false cancels the send.
    public typealias ConfirmCrossAccount = @MainActor (CrossAccountNotice) async -> Bool
    /// Whether this window already remembered `ack` via the banner's
    /// Keep (spec/05: memory only, never persisted).
    public typealias CrossAccountAcknowledged = @MainActor (String) -> Bool
    /// Whether the window can still begin without first publishing its
    /// busy state. The window uses this to keep marked IME text intact.
    public typealias CanBegin = @MainActor () -> Bool

    public private(set) var state: State = .idle
    /// When to say that nobody answered this message (spec/05 "Answers").
    public var reminder: ReplyReminder = .never
    /// Whether a scheduled reply goes out only if nobody answers first.
    public var unlessAnswered = false
    /// Why the queued message has no reminder, though one was asked for.
    public private(set) var reminderError: String?
    /// Why the last Undo failed while the attempt stayed held; cleared
    /// when the hold starts again or ends.
    public private(set) var undoError: String?

    private let source: any SendSource
    private let settingsSource: any SendSafetySettingsSource
    private let draftId: String
    private let canBegin: CanBegin
    private let settlePendingSave: SettlePendingSave
    private let closeAfterHold: CloseAfterHold
    private let confirmCrossAccount: ConfirmCrossAccount
    private let isCrossAccountAcknowledged: CrossAccountAcknowledged
    private let now: @MainActor () -> Date
    private let holdNow: @Sendable () -> ContinuousClock.Instant
    private let sleep: @Sendable (Duration) async throws -> Void

    /// The action's key, revision, time and scheduled condition: a retry
    /// of the same action replays the key, while a new saved revision,
    /// another time or a changed "unless someone replies" choice starts a
    /// new action (spec/07).
    private var sendKey: String?
    private var sendRevision: String?
    private var sendTime: Date?
    private var sendUnlessAnswered: Bool?
    private var cancelKey: String?
    private var cancelAttemptId: String?
    private var holdTask: Task<Void, Never>?
    /// The send that is being queued.
    private var queueing: Task<Bool, Never>?
    /// When the core's hold ends, as this model's countdown started it.
    /// A countdown restarted after a failed Undo runs to this deadline,
    /// not to a fresh one, so it never outlasts the core's hold.
    private var holdDeadline: ContinuousClock.Instant?

    public init(
        source: any SendSource,
        settingsSource: any SendSafetySettingsSource,
        draftId: String,
        canBegin: @escaping CanBegin = { true },
        settlePendingSave: @escaping SettlePendingSave,
        closeAfterHold: @escaping CloseAfterHold = {},
        confirmCrossAccount: @escaping ConfirmCrossAccount = { _ in false },
        isCrossAccountAcknowledged: @escaping CrossAccountAcknowledged = { _ in false },
        now: @escaping @MainActor () -> Date = { Date() },
        holdNow: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.source = source
        self.settingsSource = settingsSource
        self.draftId = draftId
        self.canBegin = canBegin
        self.settlePendingSave = settlePendingSave
        self.closeAfterHold = closeAfterHold
        self.confirmCrossAccount = confirmCrossAccount
        self.isCrossAccountAcknowledged = isCrossAccountAcknowledged
        self.now = now
        self.holdNow = holdNow
        self.sleep = sleep
    }

    /// True while a send, committed send, or its cancellation owns the
    /// window: the editor stays frozen and the Send button disabled.
    public var isBusy: Bool {
        switch state {
        case .sending, .held, .committed, .scheduled: return true
        case .idle, .failed: return false
        }
    }

    /// Settle, queue and hold the current saved revision. A failure
    /// keeps the draft editable and carries its message.
    @discardableResult
    public func send() async -> Bool { await send(at: nil) }

    /// Settle the current saved revision and queue it for `time`. The
    /// window then closes: the Out Box holds the message and cancels it.
    @discardableResult
    public func schedule(at time: Date) async -> Bool { await send(at: time) }

    private func send(at time: Date?) async -> Bool {
        // Publishing .sending freezes the editor. Check before that:
        // freezing AppKit's text view commits marked input, which would
        // let the settle guard below see already-committed text.
        guard !isBusy, canBegin() else { return false }
        state = .sending
        let task = Task { await queue(at: time) }
        queueing = task
        defer { if queueing == task { queueing = nil } }
        return await task.value
    }

    /// Returns once a send that has begun is in the Out Box or was given
    /// up, never waiting for its undo window. A window that closes and a
    /// quit wait for this, or the message stays behind as a draft.
    public func waitUntilQueued() async { _ = await queueing?.value }

    private func queue(at time: Date?) async -> Bool {
        let revision: String
        do {
            guard let settled = try await settlePendingSave() else {
                throw CoreFailure.unavailable(reason: "Save this draft before sending it.")
            }
            revision = settled
        } catch {
            fail(with: error)
            return false
        }
        let condition = time == nil ? nil : unlessAnswered
        if sendRevision != revision || sendTime != time
            || sendUnlessAnswered != condition
        {
            sendRevision = revision
            sendTime = time
            sendUnlessAnswered = condition
            sendKey = UUID().uuidString
        }
        guard let key = sendKey else {
            fail(with: CoreFailure.internalError(detail: "the send action has no idempotency key"))
            return false
        }
        do {
            guard let acks = try await crossAccountAcks(for: revision) else {
                return false
            }
            if let time {
                let queued = try await source.scheduleSend(
                    idempotencyKey: key, draftId: draftId, revisionId: revision, acks: acks,
                    sendAtMs: Self.milliseconds(time), unlessAnswered: unlessAnswered)
                await setReminder(for: queued.attemptId, sentAt: time)
                clearAction()
                if let reminderError {
                    // Scheduled all the same: say what is missing first.
                    state = .scheduled(
                        message: "The message is scheduled. \(reminderError)")
                    return true
                }
                state = .scheduled(message: nil)
                closeAfterHold()
                return true
            }
            let queued = try await source.sendDraft(
                idempotencyKey: key, draftId: draftId, revisionId: revision, acks: acks)
            await setReminder(for: queued.attemptId, sentAt: now())
            await beginHold(queued.attemptId)
            return true
        } catch {
            fail(with: error)
            return false
        }
    }

    /// Ask for the chosen reminder. The message is queued whatever becomes
    /// of it, so a failure is shown and never undoes the send.
    private func setReminder(for attemptId: String, sentAt: Date) async {
        reminderError = nil
        guard let time = reminder.time(after: sentAt) else { return }
        do {
            _ = try await source.setReplyReminder(
                idempotencyKey: UUID().uuidString, attemptId: attemptId,
                remindAtMs: Self.milliseconds(time))
        } catch {
            let reason = (error as? CoreFailure)?.errorDescription ?? error.localizedDescription
            reminderError = "The reminder couldn't be set: \(reason)"
        }
    }

    private static func milliseconds(_ time: Date) -> Int64 {
        Int64((time.timeIntervalSince1970 * 1000).rounded())
    }

    /// The acknowledgements for the revision being sent (spec/05, 08):
    /// none without a notice; a Keep-remembered ack passes without
    /// asking; otherwise the window confirms and its answer is the ack.
    /// A query failure throws, so the send fails without queueing; a
    /// cancelled confirmation answers nil and sends nothing.
    private func crossAccountAcks(for revision: String) async throws -> [String]? {
        let notice = try await source.crossAccountNotice(
            draftId: draftId, revisionId: revision)
        guard let notice else { return [] }
        if isCrossAccountAcknowledged(notice.ack) { return [notice.ack] }
        guard await confirmCrossAccount(notice) else {
            // Cancel does nothing: the action and its key stay for a retry.
            state = .idle
            return nil
        }
        return [notice.ack]
    }

    /// Cancel a held attempt exactly once. Success returns the draft to
    /// editing. A `Conflict` (the hold already ended) shows its message
    /// and freezes the committed window; any other failure keeps the
    /// hold and Undo, with `undoError` saying why, since the attempt is
    /// still counting down in the core.
    @discardableResult
    public func undo() async -> Bool {
        guard case .held(let attemptId, _) = state, let holdDeadline else { return false }
        holdTask?.cancel()
        holdTask = nil
        if cancelAttemptId != attemptId {
            cancelAttemptId = attemptId
            cancelKey = UUID().uuidString
        }
        guard let key = cancelKey else {
            state = .idle
            return false
        }
        // Freeze only while the cancellation is in flight; its outcome
        // decides whether the editor returns.
        state = .sending
        do {
            _ = try await source.cancelSend(idempotencyKey: key, attemptId: attemptId)
            state = .idle
            clearAction()
            return true
        } catch CoreFailure.conflict(let detail) {
            // The attempt left `held`: it is already being sent.
            clearAction()
            state = .committed(message: Self.description(of: CoreFailure.conflict(detail: detail)))
            return false
        } catch {
            // Anything else leaves the attempt held and counting down in
            // the core, so Undo stays offered and a retry replays the key
            // — for as long as the core's hold still has to run. The
            // request may have taken longer than that: the countdown
            // then ends at once instead of starting over from the value
            // Undo was clicked at.
            hold(attemptId, until: holdDeadline)
            if holdNow() < holdDeadline {
                undoError = (error as? CoreFailure)?.errorDescription ?? error.localizedDescription
            }
            return false
        }
    }

    private func beginHold(_ attemptId: String) async {
        let seconds = await currentUndoSeconds()
        hold(attemptId, until: holdNow() + .seconds(seconds))
    }

    private func hold(_ attemptId: String, until deadline: ContinuousClock.Instant) {
        undoError = nil
        holdDeadline = deadline
        let sleep = sleep
        let now = holdNow
        state = .held(attemptId: attemptId, remaining: Self.secondsRemaining(deadline - now()))
        holdTask = Task { [weak self] in
            while !Task.isCancelled {
                let remaining = deadline - now()
                guard remaining > .zero else { break }
                self?.state = .held(attemptId: attemptId, remaining: Self.secondsRemaining(remaining))
                do {
                    try await sleep(min(remaining, .seconds(1)))
                } catch {
                    return
                }
            }
            guard !Task.isCancelled, let self else { return }
            self.state = .idle
            self.clearAction()
            self.closeAfterHold()
        }
    }

    private static func secondsRemaining(_ duration: Duration) -> Int {
        max(0, Int((duration / .seconds(1)).rounded(.up)))
    }

    /// The window mirrors the attempt's hold from the setting read at
    /// send time. Only a failed read falls back to the registry default;
    /// a valid stored choice always wins.
    private func currentUndoSeconds() async -> Int {
        if let settings = try? await settingsSource.settings(),
            let seconds = SendSafety.undoSeconds(in: settings)
        {
            return seconds
        }
        return SendSafety.fallbackUndoSeconds
    }

    private func clearAction() {
        holdDeadline = nil
        undoError = nil
        sendKey = nil
        sendRevision = nil
        sendTime = nil
        sendUnlessAnswered = nil
        cancelKey = nil
        cancelAttemptId = nil
    }

    /// The send or its hold has ended, so an earlier Undo failure no
    /// longer applies.
    private func fail(with error: any Error) {
        undoError = nil
        state = .failed(message: Self.description(of: error))
    }

    private static func description(of error: any Error) -> String {
        (error as? CoreFailure)?.errorDescription ?? error.localizedDescription
    }
}
