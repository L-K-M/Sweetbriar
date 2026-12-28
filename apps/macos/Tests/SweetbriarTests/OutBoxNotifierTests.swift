import Foundation
import SweetbriarBridge
import Testing

#if canImport(Sweetbriar)
    @testable import Sweetbriar

    /// An Out Box to look at; nothing else is asked of it.
    private actor StaticOutBox: SendSource {
        private var box: OutBox
        init(_ rows: [OutBoxRow], history: [OutBoxRow] = []) { box = OutBox(live: rows, history: history) }
        func set(_ box: OutBox) { self.box = box }
        func outBox() async throws -> OutBox { box }

        private func unused() -> CoreFailure { .unavailable(reason: "not part of this test") }
        func sendDraft(
            idempotencyKey: String, draftId: String, revisionId: String, acks: [String]
        ) async throws -> SendQueued { throw unused() }
        func scheduleSend(
            idempotencyKey: String, draftId: String, revisionId: String, acks: [String],
            sendAtMs: Int64, unlessAnswered: Bool
        ) async throws -> SendQueued { throw unused() }
        func sendScheduledNow(idempotencyKey: String, attemptId: String) async throws -> Receipt {
            throw unused()
        }
        func setReplyReminder(
            idempotencyKey: String, attemptId: String, remindAtMs: Int64?
        ) async throws -> Receipt {
            throw unused()
        }
        func cancelSend(idempotencyKey: String, attemptId: String) async throws -> Receipt { throw unused() }
        func resolveUnknownSend(
            idempotencyKey: String, attemptId: String, resolution: UnknownResolution
        ) async throws -> ResolvedUnknown { throw unused() }
        func confirmSendRoute(idempotencyKey: String, attemptId: String) async throws -> Receipt {
            throw unused()
        }
        func retryRejectedRecipients(idempotencyKey: String, attemptId: String) async throws -> Receipt {
            throw unused()
        }
        func crossAccountNotice(
            draftId: String, revisionId: String
        ) async throws -> CrossAccountNotice? { throw unused() }
    }

    private actor RecordingPoster: NewMailPoster {
        private(set) var notifications: [NewMailNotification] = []
        private(set) var withdrawnIdentifiers: [String] = []
        private var grants: [Bool]
        init(grants: [Bool] = []) { self.grants = grants }
        func requestAuthorization() async -> Bool { grants.isEmpty ? true : grants.removeFirst() }
        func post(_ notification: NewMailNotification) async { notifications.append(notification) }
        func withdraw(accountId: String) async {}
        func withdraw(identifier: String) async { withdrawnIdentifiers.append(identifier) }
    }

    private func scheduled(
        _ attemptId: String, missed: Bool, state: AttemptState = .held, remindAtMs: Int64? = nil,
        unanswered: Bool = false, answeredAtMs: Int64? = nil
    ) -> OutBoxRow {
        OutBoxRow(
            attemptId: attemptId, draftId: "d", accountId: "a", identityId: "i",
            envelopeFrom: "me@example.test", subject: "Private plans", recipients: [], state: state,
            createdAtMs: 0, updatedAtMs: 0, holdUntilMs: 1_700_000_000_000,
            sendAtMs: 1_700_000_000_000, missed: missed, remindAtMs: remindAtMs,
            unanswered: unanswered, answeredAtMs: answeredAtMs, resolvedAtMs: nil, sendRequestedAtMs: nil,
            protonDraftId: nil, finalReply: nil, resolution: nil, sentCopy: .serverSaves,
            waitsForConfirmation: false, sentCopyAppeared: false, sentCopyWarning: false, evidence: [])
    }

    @MainActor
    @Suite struct OutBoxNotifierTests {
        /// Only a missed send is announced, once, and without its subject.
        @Test func aMissedSendIsAnnouncedOnce() async throws {
            let source = StaticOutBox([
                scheduled("ahead", missed: false), scheduled("late", missed: true),
            ])
            let poster = RecordingPoster()
            let notifier = OutBoxNotifier(source: source, poster: poster)

            await notifier.check()
            await notifier.check()

            let posted = await poster.notifications
            #expect(posted.map(\.identifier) == ["missed-send.late"])
            let notification = try #require(posted.first)
            #expect(notification.userInfo[OutBoxNotifier.outBoxKey] == "late")
            #expect(!"\(notification)".contains("Private plans"))
        }

        /// A reply that never came, and one that came before the message
        /// went out; only what was found since the launch.
        @Test func repliesAndTheirAbsenceAreAnnounced() async throws {
            let started = Date(timeIntervalSince1970: 1_700_000_000)
            let source = StaticOutBox(
                [scheduled("quiet", missed: false, state: .accepted, remindAtMs: 5, unanswered: true)],
                history: [
                    scheduled("before", missed: false, state: .cancelled, answeredAtMs: 1_699_999_999_000),
                    scheduled("since", missed: false, state: .cancelled, answeredAtMs: 1_700_000_001_000),
                    scheduled("plain", missed: false, state: .cancelled),
                    scheduled("over", missed: false, state: .accepted, answeredAtMs: 1_700_000_001_000),
                ])
            let poster = RecordingPoster()
            let notifier = OutBoxNotifier(source: source, poster: poster, started: started)

            await notifier.check()
            await notifier.check()

            let posted = await poster.notifications
            #expect(posted.map(\.identifier) == ["no-reply.quiet.5", "answered-send.since"])
            #expect(posted.last?.title == "A scheduled message was cancelled")
            #expect(!"\(posted)".contains("Private plans"))
            let cancelled = try #require(
                posted.first { $0.identifier == "answered-send.since" })
            #expect(
                cancelled.body.contains(
                    SendLater.formatted(Date(timeIntervalSince1970: 1_700_000_000))))
        }

        /// Refused permission isn't an announcement: a later grant shows it.
        @Test func aRefusedNotificationIsTriedAgain() async {
            let poster = RecordingPoster(grants: [false])
            let notifier = OutBoxNotifier(
                source: StaticOutBox([scheduled("late", missed: true)]), poster: poster)

            await notifier.check()
            #expect(await poster.notifications.isEmpty)
            await notifier.check()
            #expect(await poster.notifications.count == 1)
        }

        /// Resolved news is taken out of Notification Center without
        /// disturbing unrelated entries.
        @Test func resolvedNotificationsAreWithdrawn() async {
            let source = StaticOutBox(
                [scheduled("late", missed: true)],
                history: [
                    scheduled(
                        "quiet", missed: false, state: .accepted, remindAtMs: 5,
                        unanswered: true)
                ])
            let poster = RecordingPoster()
            let notifier = OutBoxNotifier(source: source, poster: poster)

            await notifier.check()
            #expect(await poster.notifications.count == 2)
            await source.set(OutBox(
                live: [scheduled("late", missed: false, state: .accepted)], history: []))
            await notifier.check()

            #expect(
                await poster.withdrawnIdentifiers
                    == ["missed-send.late", "no-reply.quiet.5"])
            #expect(await poster.notifications.count == 2)
        }

        /// Tapping one banner removes that attempt's entries and does
        /// not let the next poll post the absorbed news again.
        @Test func aTapWithdrawsOnlyThatAttempt() async {
            let source = StaticOutBox([
                scheduled("first", missed: true),
                scheduled("second", missed: true),
            ])
            let poster = RecordingPoster()
            let notifier = OutBoxNotifier(source: source, poster: poster)

            await notifier.check()
            await notifier.withdraw(attemptId: "first")
            #expect(await poster.withdrawnIdentifiers == ["missed-send.first"])
            #expect(await poster.notifications.count == 2)

            await notifier.check()
            #expect(await poster.notifications.count == 2)
        }
    }
#endif
