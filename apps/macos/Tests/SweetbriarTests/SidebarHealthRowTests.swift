// The sidebar's account health row (plan M2.7d2, spec/08 "Activity /
// account health"): a healthy account with no open events shows no
// row; a non-healthy condition shows its title; open events show one
// summed "Review N disappeared messages" line.

import Foundation
import SweetbriarBridge
import Testing

#if canImport(Sweetbriar)
    @testable import Sweetbriar
#endif

@Suite("Sidebar health row")
@MainActor
struct SidebarHealthRowTests {
    private let presentation = ActivityPresentation(
        locale: Locale(identifier: "en_US"),
        timeZone: TimeZone(identifier: "UTC")!)
    private let now = Date(timeIntervalSince1970: 1_000)

    @Test func healthyWithoutEventsShowsNoRow() {
        let text = SidebarViewController.healthRowText(
            condition: .healthy, breakerEvents: [],
            presentation: presentation, now: now)
        #expect(text == nil)
    }

    @Test func aNonHealthyConditionShowsItsTitle() {
        let text = SidebarViewController.healthRowText(
            condition: .disconnected, breakerEvents: [],
            presentation: presentation, now: now)
        #expect(text == "Disconnected")
    }

    @Test func openEventsSumTheirDisappearedMessages() {
        let events = [
            AccountBreakerEvent(eventId: "a", mailboxId: nil, disappeared: 1, detectedAt: now),
            AccountBreakerEvent(eventId: "b", mailboxId: nil, disappeared: 4, detectedAt: now),
        ]
        let text = SidebarViewController.healthRowText(
            condition: .healthy, breakerEvents: events,
            presentation: presentation, now: now)
        #expect(text == "Review 5 disappeared messages")
    }

    @Test func aSingleDisappearedMessageUsesTheSingular() {
        let events = [
            AccountBreakerEvent(eventId: "a", mailboxId: nil, disappeared: 1, detectedAt: now),
        ]
        let text = SidebarViewController.healthRowText(
            condition: .healthy, breakerEvents: events,
            presentation: presentation, now: now)
        #expect(text == "Review 1 disappeared message")
    }

    /// The summed count goes through a number formatter rather than
    /// being interpolated, so the row reads the way the rest of the
    /// presentation does. Both the presentation and the expectation are
    /// pinned to `en_US`, so the test does not follow the host's region
    /// settings either way.
    @Test func aGroupedCountIsFormattedForTheLocale() {
        let events = [
            AccountBreakerEvent(eventId: "a", mailboxId: nil, disappeared: 1234, detectedAt: now),
        ]
        let text = SidebarViewController.healthRowText(
            condition: .healthy, breakerEvents: events,
            presentation: presentation, now: now)
        let grouped = NumberFormatter()
        grouped.locale = Locale(identifier: "en_US")
        grouped.numberStyle = .decimal
        let expected = grouped.string(from: 1234) ?? "1234"
        #expect(text == "Review \(expected) disappeared messages")
    }

    /// Every account that syncs can fail to, so each has the row; the
    /// local archive has none.
    @Test func everySyncedAccountShowsItsCondition() async throws {
        let model = SidebarModel(source: SyncedAccounts())
        await model.reload()
        let activity = ActivityModel(source: RefusedAccounts())
        let sidebar = SidebarViewController(
            model: model, appearance: AppearanceModel(source: SidebarAppearanceSource()),
            activity: activity)
        _ = sidebar.view
        sidebar.reloadSections()
        activity.start()
        defer { activity.stop() }
        for _ in 0..<1_000 where sidebar.shownHealthRows.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(
            sidebar.shownHealthRows == [
                "proton": "Sign in again", "graph": "Sign in again",
                "imap": "The server refused the username or password",
            ])
    }
}

private let kinds: [(id: String, kind: AccountKind)] = [
    ("local", .local), ("proton", .proton), ("graph", .graph), ("imap", .imap),
]

private actor SyncedAccounts: SidebarSource {
    func accounts() async throws -> [Account] {
        kinds.map {
            Account(
                accountId: $0.id, kind: $0.kind, displayName: $0.id, state: .needsAttention,
                stateReason: nil, sortOrder: 0)
        }
    }
    func mailboxes(accountId: String) async throws -> Mailboxes {
        Mailboxes(generation: 1, mailboxes: [])
    }
    func savedViews() async throws -> [SavedView] { [] }
    func upsertSavedView(idempotencyKey: String, params: SavedViewParams) async throws -> Receipt {
        throw CoreFailure.unavailable(reason: "unused")
    }
    func deleteSavedView(idempotencyKey: String, viewId: String) async throws -> Receipt {
        throw CoreFailure.unavailable(reason: "unused")
    }
}

/// Every account's sign-in was refused.
private actor RefusedAccounts: ActivitySource {
    struct NoEvents: ActivityHealthEvents {
        func next() async throws { try await Task.sleep(for: .seconds(3_600)) }
    }

    func accountHealth() async throws -> [AccountHealth] {
        kinds.map {
            AccountHealth(
                accountId: $0.id, state: .needsAttention, stateReason: nil, condition: .signInAgain,
                warnings: [], breakerEvents: [],
                coverage: SearchCoverage(
                    generation: 0, extractorVersion: 1, totalMessages: 0, headersSynced: 0,
                    bodiesAcquired: 0, indexed: 0, partial: 0, failed: 0, pending: 0, queueLength: 0,
                    indexState: .ready, rebuild: nil, limitations: []),
                lastSync: nil)
        }
    }
    func subscribeAccountHealth() async throws -> NoEvents { NoEvents() }
    func intents(filter: IntentFilter, after: String?, limit: UInt32) async throws -> IntentPage {
        IntentPage(rows: [], after: nil, hasMore: false)
    }
    func recovery(accountId: String?, after: String?, limit: UInt32) async throws -> RecoveryPage {
        RecoveryPage(rows: [], after: nil, hasMore: false)
    }
    func resolveBreakerEvent(
        idempotencyKey: String, eventId: String, resolution: BreakerResolution
    ) async throws -> Receipt { throw CoreFailure.unavailable(reason: "unused") }
    func releaseIntents(idempotencyKey: String, intentIds: [String]) async throws -> Receipt {
        throw CoreFailure.unavailable(reason: "unused")
    }
    func cancelIntents(idempotencyKey: String, intentIds: [String]) async throws -> Receipt {
        throw CoreFailure.unavailable(reason: "unused")
    }
}
