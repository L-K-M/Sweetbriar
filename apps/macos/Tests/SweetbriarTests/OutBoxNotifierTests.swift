import Foundation
import SweetbriarBridge
import Testing

#if canImport(Sweetbriar)
    @testable import Sweetbriar

    /// An Out Box to look at; nothing else is asked of it.
    private actor StaticOutBox: SendSource {
        private var box: OutBox
        init(_ rows: [OutBoxRow]) { box = OutBox(live: rows, history: []) }
        func outBox() async throws -> OutBox { box }

        private func unused() -> CoreFailure { .unavailable(reason: "not part of this test") }
        func sendDraft(
            idempotencyKey: String, draftId: String, revisionId: String, acks: [String]
        ) async throws -> SendQueued { throw unused() }
        func scheduleSend(
            idempotencyKey: String, draftId: String, revisionId: String, acks: [String], sendAtMs: Int64
        ) async throws -> SendQueued { throw unused() }
        func sendScheduledNow(idempotencyKey: String, attemptId: String) async throws -> Receipt {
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
        private var grants: [Bool]
        init(grants: [Bool] = []) { self.grants = grants }
        func requestAuthorization() async -> Bool { grants.isEmpty ? true : grants.removeFirst() }
        func post(_ notification: NewMailNotification) async { notifications.append(notification) }
        func withdraw(accountId: String) async {}
    }

    private func scheduled(_ attemptId: String, missed: Bool) -> OutBoxRow {
        OutBoxRow(
            attemptId: attemptId, draftId: "d", accountId: "a", identityId: "i",
            envelopeFrom: "me@example.test", subject: "Private plans", recipients: [], state: .held,
            createdAtMs: 0, updatedAtMs: 0, holdUntilMs: 1_700_000_000_000,
            sendAtMs: 1_700_000_000_000, missed: missed, resolvedAtMs: nil, sendRequestedAtMs: nil,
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
    }
#endif
