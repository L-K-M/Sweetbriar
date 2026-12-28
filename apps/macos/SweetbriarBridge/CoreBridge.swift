// `CoreBridge`: the L1 boundary (spec/08). It owns the generated
// `Core`, gives every call a fresh `CancelToken` wired to the calling
// task's cancellation, and publishes settings snapshots through the
// owner's `FrameBatcher`. App code never imports `SweetbriarCore`.

import Foundation
import SweetbriarCore

/// A live core. `open` it, call it, `shutdown()` before exit.
///
/// Every call runs inside `withTaskCancellationHandler`: cancelling
/// the caller's task cancels the call's `CancelToken`, and a
/// `Cancelled` from the core comes back to the caller as Swift's
/// `CancellationError` (spec/07). `shutdown()` stays uncancellable.
public final class CoreBridge: Sendable {
    private let core: SweetbriarCore.Core
    private let snapshots: FrameBatcher<[Setting]>
    /// The roots the core opened under.
    public let config: CoreConfig

    private init(core: SweetbriarCore.Core, snapshots: FrameBatcher<[Setting]>, config: CoreConfig) {
        self.core = core
        self.snapshots = snapshots
        self.config = config
    }

    /// Open the core under explicit roots.
    public static func open(
        config: CoreConfig,
        snapshots: FrameBatcher<[Setting]>
    ) async throws -> CoreBridge {
        let token = SweetbriarCore.CancelToken()
        let core = try await withCancellation(token: token) {
            try await SweetbriarCore.openCore(
                token: token,
                config: SweetbriarCore.CoreConfig(
                    dataRoot: config.dataRoot,
                    cacheRoot: config.cacheRoot
                )
            )
        }
        return CoreBridge(core: core, snapshots: snapshots, config: config)
    }

    /// The platform's default roots.
    public static func platformDefaultConfig() throws -> CoreConfig {
        do {
            let config = try SweetbriarCore.platformDefaultConfig()
            return CoreConfig(dataRoot: config.dataRoot, cacheRoot: config.cacheRoot)
        } catch let error as SweetbriarCore.CoreError {
            throw CoreFailure(error)
        }
    }

    /// Open the core under the platform's default roots.
    public static func open(
        snapshots: FrameBatcher<[Setting]>
    ) async throws -> CoreBridge {
        try await open(config: platformDefaultConfig(), snapshots: snapshots)
    }

    /// Whole retained identity metadata and the core's resolved new-draft default.
    public func composeCatalog(preferredAccountId: String? = nil) async throws -> ComposeCatalog {
        let token = SweetbriarCore.CancelToken()
        let value = try await Self.withCancellation(token: token) {
            try await self.core.composeCatalog(token: token, preferredAccountId: preferredAccountId)
        }
        return ComposeCatalog(value)
    }

    /// Parse the whole modern mailbox list, or throw without dropping a member.
    public func parseDraftRecipients(text: String) async throws -> [DraftRecipient] {
        let token = SweetbriarCore.CancelToken()
        let values = try await Self.withCancellation(token: token) {
            try await self.core.parseDraftRecipients(token: token, text: text)
        }
        return values.map(DraftRecipient.init)
    }

    /// Paste as Markdown's conversion (spec/07). Too large or too complex
    /// HTML throws `InvalidInput`; there is no partial answer.
    public func markdownFromHtml(html: String) async throws -> MarkdownPaste {
        let token = SweetbriarCore.CancelToken()
        let value = try await Self.withCancellation(token: token) {
            try await self.core.markdownFromHtml(token: token, html: html)
        }
        return MarkdownPaste(value)
    }

    /// Literal, bounded address-history suggestions. Errors are not empty success.
    public func recipientCompletions(prefix: String, limit: UInt32 = 20) async throws -> [DraftRecipient] {
        let token = SweetbriarCore.CancelToken()
        let values = try await Self.withCancellation(token: token) {
            try await self.core.recipientCompletions(token: token, prefix: prefix, limit: limit)
        }
        return values.map(DraftRecipient.init)
    }

    /// Stored backup rows, including generations whose directories went missing.
    public func listBackups() async throws -> [BackupGeneration] {
        let token = SweetbriarCore.CancelToken()
        let values = try await Self.withCancellation(token: token) {
            try await self.core.listBackups(token: token)
        }
        return values.map(BackupGeneration.init)
    }

    /// Retained names only, not permission to remove or reuse an entry.
    public func listRestoreArtifacts() async throws -> [RestoreArtifact] {
        let token = SweetbriarCore.CancelToken()
        let values = try await Self.withCancellation(token: token) {
            try await self.core.listRestoreArtifacts(token: token)
        }
        return values.map(RestoreArtifact.init)
    }

    /// Scoped coverage stays available while Search is resetting or requeued.
    public func coverage(scope: SearchScope) async throws -> SearchCoverage {
        let token = SweetbriarCore.CancelToken()
        let value = try await Self.withCancellation(token: token) {
            try await self.core.coverage(token: token, scope: scope.generated)
        }
        return SearchCoverage(value)
    }

    /// Start or reuse a durable rebuild; start never releases a hold.
    /// Cancelling the calling task cannot cancel a job already committed.
    public func startSearchRebuild() async throws -> SearchRebuildStarted {
        let token = SweetbriarCore.CancelToken()
        let value = try await Self.withCancellation(token: token) {
            try await self.core.startSearchRebuild(token: token, idempotencyKey: UUID().uuidString)
        }
        return SearchRebuildStarted(value)
    }

    /// Release this active rebuild's user hold, preserving I/O holds and progress.
    /// Completed ids are no-ops; request cancellation never pauses the durable job.
    public func resumeSearchRebuild(jobId: String) async throws -> Receipt {
        let token = SweetbriarCore.CancelToken()
        let value = try await Self.withCancellation(token: token) {
            try await self.core.resumeSearchRebuild(
                token: token, idempotencyKey: UUID().uuidString, jobId: jobId
            )
        }
        return Receipt(value)
    }

    /// Request a global I/O retry; a user hold still requires explicit resume.
    /// Like other commands, a begun retry returns its receipt despite task cancellation.
    public func retrySearchIndex() async throws -> Receipt {
        let token = SweetbriarCore.CancelToken()
        let value = try await Self.withCancellation(token: token) {
            try await self.core.retrySearchIndex(token: token, idempotencyKey: UUID().uuidString)
        }
        return Receipt(value)
    }

    /// Parse Search text into canonical v1 JSON with explicit defaults.
    public func parseSearch(text: String, context: ParseContext) async throws -> String {
        let token = SweetbriarCore.CancelToken()
        return try await Self.withCancellation(token: token) {
            try await self.core.parseSearch(token: token, text: text, context: context.generated)
        }
    }

    /// Validate JSON then return canonical text with explicit zone and clock.
    public func formatSearch(queryJSON: String) async throws -> String {
        let token = SweetbriarCore.CancelToken()
        return try await Self.withCancellation(token: token) {
            try await self.core.formatSearch(token: token, queryJson: queryJSON)
        }
    }

    /// Read the message headers, account and read-only metadata.
    public func getMessage(messageId: Int64) async throws -> ReaderMessage {
        let token = SweetbriarCore.CancelToken()
        let value = try await Self.withCancellation(token: token) {
            try await self.core.getMessage(token: token, messageId: messageId)
        }
        return ReaderMessage(value)
    }

    /// The semantic reading document, or nil for sender layout when the
    /// structure is unsupported (spec/08 Reader: Reading view).
    public func readingDocument(messageId: Int64) async throws -> ReadingDocument? {
        let token = SweetbriarCore.CancelToken()
        let value = try await Self.withCancellation(token: token) {
            try await self.core.readingDocument(token: token, messageId: messageId)
        }
        guard case .supported(let document) = value else { return nil }
        return ReadingDocument(document)
    }

    /// Open a body file. Release the lease when the reader discards it.
    public func openBody(messageID: Int64, preferred: BodyKind) async throws -> BodyLease {
        let token = SweetbriarCore.CancelToken()
        let value = try await Self.withCancellation(token: token) {
            try await self.core.openBody(token: token, messageId: messageID, preferred: preferred.generated)
        }
        return BodyLease(value)
    }

    /// Open a decoded attachment. Release the lease when finished with the file.
    public func openAttachment(messageID: Int64, partID: String) async throws -> AttachmentLease {
        let token = SweetbriarCore.CancelToken()
        let value = try await Self.withCancellation(token: token) {
            try await self.core.openAttachment(token: token, messageId: messageID, partId: partID)
        }
        return AttachmentLease(value)
    }

    /// Revoke immediately; file cleanup runs on the core's worker.
    public func releaseLease(_ leaseID: String) {
        core.releaseLease(leaseId: leaseID)
    }

    /// Resolve a list selection to its logical message.
    public func messageForOccurrence(occurrenceId: Int64) async throws -> Int64 {
        let token = SweetbriarCore.CancelToken()
        let value = try await Self.withCancellation(token: token) {
            try await self.core.messageForOccurrence(token: token, occurrenceId: occurrenceId)
        }
        return value
    }

    /// Every registered setting with its effective value. The snapshot
    /// also goes to the batcher for `@MainActor` observers.
    public func settings() async throws -> [Setting] {
        let token = SweetbriarCore.CancelToken()
        let read = try await Self.withCancellation(token: token) {
            try await self.core.settings(token: token)
        }
        let snapshot = read.map(Setting.init)
        snapshots.post(snapshot)
        return snapshot
    }

    /// Commit an account appearance change against the displayed revision.
    public func setAccountAppearance(
        accountId: String, expectedRevision: Int64, change: AccountAppearanceChange
    ) async throws -> Receipt {
        let token = SweetbriarCore.CancelToken()
        let receipt = try await Self.withCancellation(token: token) {
            try await self.core.setAccountAppearance(
                token: token, idempotencyKey: UUID().uuidString, accountId: accountId,
                expectedRevision: expectedRevision, change: change.generated
            )
        }
        return Receipt(receipt)
    }

    /// Commit an account logo, or clear it, against the logo row's
    /// displayed revision (spec/07 `set_account_logo`).
    public func setAccountLogo(accountId: String, expectedRevision: Int64?, png: Data?) async throws -> Receipt {
        let token = SweetbriarCore.CancelToken()
        let receipt = try await Self.withCancellation(token: token) {
            try await self.core.setAccountLogo(
                token: token, idempotencyKey: UUID().uuidString, accountId: accountId,
                expectedRevision: expectedRevision, png: png
            )
        }
        return Receipt(receipt)
    }

    /// Commit identity overrides against the displayed revision, or absence.
    public func setIdentityAppearance(
        identityId: String, expectedRevision: Int64?, change: IdentityAppearanceChange
    ) async throws -> Receipt {
        let token = SweetbriarCore.CancelToken()
        let receipt = try await Self.withCancellation(token: token) {
            try await self.core.setIdentityAppearance(
                token: token, idempotencyKey: UUID().uuidString, identityId: identityId,
                expectedRevision: expectedRevision, change: change.generated
            )
        }
        return Receipt(receipt)
    }

    /// `set_identity_signature` (spec/07 "Identities") under a fresh
    /// idempotency key, against the revision the caller displayed. The
    /// request's nil signature clears it.
    public func setIdentitySignature(request: IdentitySignatureRequest) async throws -> Receipt {
        let token = SweetbriarCore.CancelToken()
        let receipt = try await Self.withCancellation(token: token) {
            try await self.core.setIdentitySignature(
                token: token, idempotencyKey: UUID().uuidString, identityId: request.identityId,
                expectedRevision: request.expectedRevision, signature: request.signature
            )
        }
        return Receipt(receipt)
    }

    /// Write one setting under a fresh `UUID` idempotency key.
    ///
    /// Once the core has begun the command it runs to completion
    /// (spec/07): the receipt comes back even if the token is
    /// cancelled meanwhile. The changed snapshot is then published on
    /// a token of its own, so a caller cancelled after the commit
    /// can't leave observers showing the old value; a failed re-read
    /// leaves them until the next snapshot.
    @discardableResult
    public func setSetting(key: String, value: String) async throws -> Receipt {
        let token = SweetbriarCore.CancelToken()
        let receipt = try await Self.withCancellation(token: token) {
            try await self.core.setSetting(
                token: token,
                idempotencyKey: UUID().uuidString,
                key: key,
                value: value
            )
        }
        let fresh = try? await core.settings(token: SweetbriarCore.CancelToken())
        if let fresh {
            snapshots.post(fresh.map(Setting.init))
        }
        return Receipt(receipt)
    }

    /// `start_import(paths, target)` (spec/07, 09) under a fresh `UUID`
    /// idempotency key: record the job and inventory it in the
    /// background. Like every command, once begun it runs to
    /// completion.
    public func startImport(
        paths: [String],
        target: ImportTarget = .localArchive
    ) async throws -> ImportStarted {
        let token = SweetbriarCore.CancelToken()
        let started = try await Self.withCancellation(token: token) {
            try await self.core.startImport(
                token: token,
                idempotencyKey: UUID().uuidString,
                paths: paths,
                target: target.generated
            )
        }
        return ImportStarted(receipt: Receipt(started.receipt), jobId: started.jobId)
    }

    /// `confirm_import(job_id, variants)` (spec/07, 09): a variant for
    /// exactly the sources that need one; then ingest. A missing,
    /// extra or repeated choice is `invalidInput`.
    @discardableResult
    public func confirmImport(
        jobId: String,
        variants: [VariantChoice]
    ) async throws -> Receipt {
        let token = SweetbriarCore.CancelToken()
        let receipt = try await Self.withCancellation(token: token) {
            try await self.core.confirmImport(
                token: token,
                idempotencyKey: UUID().uuidString,
                jobId: jobId,
                variants: variants.map(\.generated)
            )
        }
        return Receipt(receipt)
    }

    /// Cancel an import or durably pause index work; committed work stays.
    /// Completed imports conflict; completed rebuilds are no-ops.
    /// An index user hold survives reopen until `resumeSearchRebuild`.
    @discardableResult
    public func cancelJob(jobId: String) async throws -> Receipt {
        let token = SweetbriarCore.CancelToken()
        let receipt = try await Self.withCancellation(token: token) {
            try await self.core.cancelJob(
                token: token,
                idempotencyKey: UUID().uuidString,
                jobId: jobId
            )
        }
        return Receipt(receipt)
    }

    /// `import_job(job_id)` (spec/07): state, inventory, problems and
    /// counts. An unknown job is `notFound`.
    public func importJob(id: String) async throws -> ImportJob {
        let token = SweetbriarCore.CancelToken()
        let job = try await Self.withCancellation(token: token) {
            try await self.core.importJob(token: token, jobId: id)
        }
        return ImportJob(job)
    }

    /// `import_report(job_id)` (spec/07, 09): a finished job's report,
    /// or `nil` while it is still being written. An unfinished job is
    /// `conflict`.
    public func importReport(jobId: String) async throws -> ImportReport? {
        let token = SweetbriarCore.CancelToken()
        let report = try await Self.withCancellation(token: token) {
            try await self.core.importReport(token: token, jobId: jobId)
        }
        return report.map { ImportReport(path: $0.path, json: $0.json) }
    }

    /// `accounts()` (spec/07): every account, by sort order then id.
    public func accounts() async throws -> [Account] {
        let token = SweetbriarCore.CancelToken()
        let accounts = try await Self.withCancellation(token: token) {
            try await self.core.accounts(token: token)
        }
        return accounts.map(Account.init)
    }

    /// `mailboxes(account_id)` (spec/07): the account's mailboxes with
    /// their counts, as of one list generation. An unknown account is
    /// `notFound`.
    public func mailboxes(accountId: String) async throws -> Mailboxes {
        let token = SweetbriarCore.CancelToken()
        let list = try await Self.withCancellation(token: token) {
            try await self.core.mailboxes(token: token, accountId: accountId)
        }
        return Mailboxes(
            generation: list.generation,
            mailboxes: list.mailboxes.map(Mailbox.init)
        )
    }

    /// `saved_views()` (spec/07 Views): every view in sidebar order.
    public func savedViews() async throws -> [SavedView] {
        let token = SweetbriarCore.CancelToken()
        let views = try await Self.withCancellation(token: token) {
            try await self.core.savedViews(token: token)
        }
        return views.map(SavedView.init)
    }

    /// `upsert_saved_view(params)` (spec/07 Views) under a shell-made key.
    @discardableResult
    public func upsertSavedView(
        idempotencyKey: String, params: SavedViewParams
    ) async throws -> Receipt {
        let token = SweetbriarCore.CancelToken()
        let receipt = try await Self.withCancellation(token: token) {
            try await self.core.upsertSavedView(
                token: token, idempotencyKey: idempotencyKey, params: params.generated
            )
        }
        return Receipt(receipt)
    }

    /// `delete_saved_view(id)` (spec/07 Views) under a shell-made key.
    @discardableResult
    public func deleteSavedView(
        idempotencyKey: String, viewId: String
    ) async throws -> Receipt {
        let token = SweetbriarCore.CancelToken()
        let receipt = try await Self.withCancellation(token: token) {
            try await self.core.deleteSavedView(
                token: token, idempotencyKey: idempotencyKey, viewId: viewId
            )
        }
        return Receipt(receipt)
    }

    /// `add_tag(selection, tag)` (spec/07 Messages) under a shell-made key.
    @discardableResult
    public func addTag(
        idempotencyKey: String, selection: MessageSelection, tag: String
    ) async throws -> Receipt {
        let token = SweetbriarCore.CancelToken()
        let receipt = try await Self.withCancellation(token: token) {
            try await self.core.addTag(
                token: token, idempotencyKey: idempotencyKey,
                selection: selection.generated, tag: tag
            )
        }
        return Receipt(receipt)
    }

    /// `set_flags(selection, add, remove)` (spec/07 "Flags") under a
    /// shell-made key: the undo token, or nil when every flag held.
    @discardableResult
    public func setFlags(
        idempotencyKey: String, selection: MessageSelection, add: [String], remove: [String]
    ) async throws -> String? {
        let token = SweetbriarCore.CancelToken()
        return try await Self.withCancellation(token: token) {
            try await self.core.setFlags(
                token: token, idempotencyKey: idempotencyKey,
                selection: selection.generated, add: add, remove: remove
            )
        }
    }

    /// `selection_flags(selection)` (spec/07 "Flags"): how many of the
    /// selection's occurrences list as unread and as flagged.
    public func selectionFlags(selection: MessageSelection) async throws -> SelectionFlags {
        let token = SweetbriarCore.CancelToken()
        let flags = try await Self.withCancellation(token: token) {
            try await self.core.selectionFlags(token: token, selection: selection.generated)
        }
        return SelectionFlags(flags)
    }

    /// `move_messages(selection, to_mailbox)` (spec/07 Messages) under a
    /// shell-made key: the undo token.
    public func moveMessages(
        idempotencyKey: String, selection: MessageSelection, toMailboxId: Int64
    ) async throws -> String? {
        let token = SweetbriarCore.CancelToken()
        return try await Self.withCancellation(token: token) {
            try await self.core.moveMessages(
                token: token, idempotencyKey: idempotencyKey,
                selection: selection.generated, toMailboxId: toMailboxId
            )
        }
    }

    /// `delete_to_trash(selection)` (spec/07 Messages): a move to the
    /// account's Trash. Nothing is deleted. Answers the undo token.
    public func deleteToTrash(
        idempotencyKey: String, selection: MessageSelection
    ) async throws -> String? {
        let token = SweetbriarCore.CancelToken()
        return try await Self.withCancellation(token: token) {
            try await self.core.deleteToTrash(
                token: token, idempotencyKey: idempotencyKey, selection: selection.generated
            )
        }
    }

    /// `add_label(selection, label_mailbox)` (spec/07 Messages); label
    /// undo is out of the pilot.
    public func addLabel(
        idempotencyKey: String, selection: MessageSelection, labelMailboxId: Int64
    ) async throws {
        let token = SweetbriarCore.CancelToken()
        try await Self.withCancellation(token: token) {
            try await self.core.addLabel(
                token: token, idempotencyKey: idempotencyKey,
                selection: selection.generated, labelMailboxId: labelMailboxId
            )
        }
    }

    /// `remove_label(selection, label_mailbox)` (spec/07 Messages).
    public func removeLabel(
        idempotencyKey: String, selection: MessageSelection, labelMailboxId: Int64
    ) async throws {
        let token = SweetbriarCore.CancelToken()
        try await Self.withCancellation(token: token) {
            try await self.core.removeLabel(
                token: token, idempotencyKey: idempotencyKey,
                selection: selection.generated, labelMailboxId: labelMailboxId
            )
        }
    }

    /// `undo(token)` (spec/07 Undo): the inverse of what the token's
    /// command did.
    public func undo(idempotencyKey: String, undoToken: String) async throws {
        let token = SweetbriarCore.CancelToken()
        try await Self.withCancellation(token: token) {
            try await self.core.undo(
                token: token, idempotencyKey: idempotencyKey, undoToken: undoToken
            )
        }
    }

    /// `remove_tag(selection, tag)` (spec/07 Messages) under a shell-made key.
    @discardableResult
    public func removeTag(
        idempotencyKey: String, selection: MessageSelection, tag: String
    ) async throws -> Receipt {
        let token = SweetbriarCore.CancelToken()
        let receipt = try await Self.withCancellation(token: token) {
            try await self.core.removeTag(
                token: token, idempotencyKey: idempotencyKey,
                selection: selection.generated, tag: tag
            )
        }
        return Receipt(receipt)
    }

    /// `set_note(message_id, text)` (spec/07 Messages) under a shell-made key.
    @discardableResult
    public func setNote(
        idempotencyKey: String, messageId: Int64, text: String
    ) async throws -> Receipt {
        let token = SweetbriarCore.CancelToken()
        let receipt = try await Self.withCancellation(token: token) {
            try await self.core.setNote(
                token: token, idempotencyKey: idempotencyKey, messageId: messageId, text: text
            )
        }
        return Receipt(receipt)
    }

    /// `appearance()` (spec/07 "Other queries"): every account's and
    /// identity's resolved color, monogram and rendering tokens at one
    /// committed appearance generation — `subscribeAppearance`'s mark.
    public func appearance() async throws -> Appearance {
        let token = SweetbriarCore.CancelToken()
        let value = try await Self.withCancellation(token: token) {
            try await self.core.appearance(token: token)
        }
        return Appearance(value)
    }

    /// `subscribe_appearance` (spec/07 "Subscriptions"): committed
    /// appearance generations from `generation` — what the caller's
    /// last `appearance()` answer reported.
    public func subscribeAppearance(generation: UInt64) async throws -> AppearanceSubscription {
        let token = SweetbriarCore.CancelToken()
        let subscription = try await Self.withCancellation(token: token) {
            try await self.core.subscribeAppearance(token: token, generation: generation)
        }
        return AppearanceSubscription(subscription)
    }

    /// Prepare and consume under one keyed call. Cancellation raises the flag
    /// while continuing to await; a restored outcome is not discarded on cancel.
    public func startRestore(idempotencyKey: String, generationId: String) async throws -> RestoreOutcome {
        let token = SweetbriarCore.CancelToken()
        let value = try await Self.withCancellation(token: token) {
            try await self.core.startRestore(
                token: token, idempotencyKey: idempotencyKey, generationId: generationId)
        }
        return RestoreOutcome(value)
    }

    /// `health()` (spec/07 "Queries"): whether the store is read-only
    /// after an integrity finding (spec/03), with the finding, its
    /// time and its copy.
    public func health() async throws -> Health {
        let token = SweetbriarCore.CancelToken()
        let value = try await Self.withCancellation(token: token) {
            try await self.core.health(token: token)
        }
        return Health(value)
    }

    /// `subscribe_health` (spec/07 "Subscriptions"): changes of
    /// `health()` from now on. Subscribe first, then read `health()`,
    /// and none is missed.
    public func subscribeHealth() async throws -> HealthSubscription {
        let token = SweetbriarCore.CancelToken()
        let subscription = try await Self.withCancellation(token: token) {
            try await self.core.subscribeHealth(token: token)
        }
        return HealthSubscription(subscription)
    }

    /// `account_health()` (spec/07 "Queries"): every account's state,
    /// condition, warnings, open breaker events, coverage and last
    /// sync time, in `accounts()` order.
    public func accountHealth() async throws -> [AccountHealth] {
        let token = SweetbriarCore.CancelToken()
        let values = try await Self.withCancellation(token: token) {
            try await self.core.accountHealth(token: token)
        }
        return values.map(AccountHealth.init)
    }

    /// `subscribe_account_health` (spec/07 "Subscriptions"): changes
    /// of `account_health()` from now on. Subscribe first, then read
    /// `account_health()`, and none is missed.
    public func subscribeAccountHealth() async throws -> AccountHealthSubscription {
        let token = SweetbriarCore.CancelToken()
        let subscription = try await Self.withCancellation(token: token) {
            try await self.core.subscribeAccountHealth(token: token)
        }
        return AccountHealthSubscription(subscription)
    }

    /// `intents(filter)` (spec/07 "Queries"): one page of parked and
    /// quarantined intents, oldest first; a nil `after` is the top.
    public func intents(
        filter: IntentFilter, after: String?, limit: UInt32
    ) async throws -> IntentPage {
        let token = SweetbriarCore.CancelToken()
        let anchor = after.map { SweetbriarCore.IntentAnchor.after(cursor: $0) } ?? .top
        let page = try await Self.withCancellation(token: token) {
            try await self.core.intents(
                token: token, filter: filter.generated, anchor: anchor, limit: limit
            )
        }
        return IntentPage(page)
    }

    /// `recovery(account_id?)` (spec/07 "Queries"): one page of the
    /// Recovery list, newest first; a nil `after` is the top.
    public func recovery(
        accountId: String?, after: String?, limit: UInt32
    ) async throws -> RecoveryPage {
        let token = SweetbriarCore.CancelToken()
        let anchor = after.map { SweetbriarCore.RecoveryAnchor.after(cursor: $0) } ?? .top
        let page = try await Self.withCancellation(token: token) {
            try await self.core.recovery(
                token: token, accountId: accountId, anchor: anchor, limit: limit
            )
        }
        return RecoveryPage(page)
    }

    /// `resolve_breaker_event` (spec/07 "Safety") under a shell-made
    /// key: Accept applies the disappearances, Keep leaves them
    /// withheld. A repeated key answers its stored receipt.
    public func resolveBreakerEvent(
        idempotencyKey: String, eventId: String, resolution: BreakerResolution
    ) async throws -> Receipt {
        let token = SweetbriarCore.CancelToken()
        let receipt = try await Self.withCancellation(token: token) {
            try await self.core.resolveBreakerEvent(
                token: token, idempotencyKey: idempotencyKey,
                eventId: eventId, resolution: resolution.generated
            )
        }
        return Receipt(receipt)
    }

    /// `release_intents` (spec/07 "Intents") under a shell-made key:
    /// every named parked or quarantined intent becomes pending again,
    /// ready for the account worker's next poll. All or nothing. A
    /// repeated key answers its stored receipt.
    public func releaseIntents(
        idempotencyKey: String, intentIds: [String]
    ) async throws -> Receipt {
        let token = SweetbriarCore.CancelToken()
        let receipt = try await Self.withCancellation(token: token) {
            try await self.core.releaseIntents(
                token: token, idempotencyKey: idempotencyKey, intentIds: intentIds
            )
        }
        return Receipt(receipt)
    }

    /// `cancel_intents` (spec/07 "Intents") under a shell-made key:
    /// every named pending, parked or quarantined intent becomes
    /// cancelled, and a flag intent's local effect is reverted unless a
    /// later live intent changes the same flag. All or nothing. A
    /// repeated key answers its stored receipt.
    public func cancelIntents(
        idempotencyKey: String, intentIds: [String]
    ) async throws -> Receipt {
        let token = SweetbriarCore.CancelToken()
        let receipt = try await Self.withCancellation(token: token) {
            try await self.core.cancelIntents(
                token: token, idempotencyKey: idempotencyKey, intentIds: intentIds
            )
        }
        return Receipt(receipt)
    }

    /// `retry_connections` (spec/07 "Account management"): a lifecycle
    /// signal for a Mac that woke or whose network changed.
    public func retryConnections() async throws {
        // The core call takes no cancel token: it only raises a signal.
        try await core.retryConnections()
    }

    /// `report_hang` (spec/07 "Account management"): the main thread
    /// didn't answer for this long. Adds a line to the core's event log.
    public func reportHang(_ duration: Duration) async throws {
        let milliseconds = duration / .milliseconds(1)
        try await core.reportHang(milliseconds: UInt32(clamping: Int64(milliseconds)))
    }

    /// `set_app_active` (spec/07 "Account management"): a lifecycle
    /// signal, not a command — no key, no receipt, nothing stored.
    public func setAppActive(_ active: Bool) async throws {
        // The core call takes no cancel token: it only records a flag.
        try await core.setAppActive(active: active)
    }

    /// `check_for_new_mail` (spec/07 "Account management"): a lifecycle
    /// signal for Mailbox → Get New Mail. Every account worker resting
    /// between polls syncs now; a repeat within 5 s changes nothing.
    public func checkForNewMail() async throws {
        // Like `setAppActive`, it only raises a signal: no cancel token.
        try await core.checkForNewMail()
    }

    /// Take a generation under a caller-made key. Once begun, cancellation
    /// cannot hide its receipt. Await the optional copy handle separately.
    public func startBackup(idempotencyKey: String) async throws -> BackupStarted {
        let token = SweetbriarCore.CancelToken()
        let started = try await Self.withCancellation(token: token) {
            try await self.core.startBackup(token: token, idempotencyKey: idempotencyKey)
        }
        return BackupStarted(started)
    }

    /// The v1 account palette (spec/02), a constant — the in-memory
    /// value spec/07's one synchronous getter kind allows.
    public func palette() -> [PaletteColor] {
        SweetbriarCore.palette().map(PaletteColor.init)
    }

    /// Local draft summaries for the sidebar (spec/07).
    public func drafts() async throws -> [DraftSummary] {
        let token = SweetbriarCore.CancelToken()
        let rows = try await Self.withCancellation(token: token) {
            try await self.core.drafts(token: token)
        }
        return rows.map(DraftSummary.init)
    }

    /// The draft, current revision and live attempt; an unknown id is NotFound.
    public func draft(id: String) async throws -> Draft {
        let token = SweetbriarCore.CancelToken()
        let value = try await Self.withCancellation(token: token) {
            try await self.core.draft(token: token, draftId: id)
        }
        return Draft(value)
    }

    /// `create_draft(context)` (spec/07) under a shell-made key: a new
    /// `editing` draft; a repeated key replays its receipt and id.
    public func createDraft(
        idempotencyKey: String, source: DraftSource
    ) async throws -> DraftCreated {
        let token = SweetbriarCore.CancelToken()
        let created = try await Self.withCancellation(token: token) {
            try await self.core.createDraft(
                token: token, idempotencyKey: idempotencyKey, context: source.generated
            )
        }
        return DraftCreated(created)
    }

    /// `publish_draft_attachment` (spec/02): the bytes publish
    /// durably; the opaque handle retains the native reservation.
    public func publishDraftAttachment(bytes: Data) async throws -> DraftAttachmentObject {
        let token = SweetbriarCore.CancelToken()
        let object = try await Self.withCancellation(token: token) {
            try await self.core.publishDraftAttachment(
                token: token, input: SweetbriarCore.DraftAttachmentPublish(bytes: bytes)
            )
        }
        return DraftAttachmentObject(object)
    }

    /// Stream a selected local file into a durable attachment publication.
    /// A security scope, when provided by the system, stays active until the
    /// native command returns, including after cancellation of a begun call.
    public func publishDraftAttachment(file: URL) async throws -> DraftAttachmentObject {
        guard file.isFileURL else {
            throw CoreFailure.invalidInput(field: "path", message: "Choose a local file.")
        }
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        let token = SweetbriarCore.CancelToken()
        let object = try await Self.withCancellation(token: token) {
            try await self.core.publishDraftAttachmentFile(token: token, path: file.path)
        }
        return DraftAttachmentObject(object)
    }

    /// `republish_draft_attachment` (spec/07): re-publish one stored
    /// attachment reference from an exact immutable revision; an older
    /// revision or a terminal source draft stays a valid source. The
    /// opaque handle carries a fresh reservation a following save
    /// spends once; each call reserves independently. No key, no
    /// receipt.
    public func republishDraftAttachment(
        draftId: String, revisionId: String, reference: DraftAttachmentRef
    ) async throws -> DraftAttachmentObject {
        let token = SweetbriarCore.CancelToken()
        let object = try await Self.withCancellation(token: token) {
            try await self.core.republishDraftAttachment(
                token: token, draftId: draftId, revisionId: revisionId,
                reference: reference.generated
            )
        }
        return DraftAttachmentObject(object)
    }

    /// `save_draft(draft_id, base_revision_id, content)` (spec/07)
    /// under a shell-made key: append a revision, make it current and
    /// spend each new attachment's reservation in one transaction. A
    /// repeated key replays its receipt before validation or spending.
    public func saveDraft(
        idempotencyKey: String,
        draftId: String,
        baseRevisionId: String?,
        content: DraftContent
    ) async throws -> DraftSaved {
        let token = SweetbriarCore.CancelToken()
        let saved = try await Self.withCancellation(token: token) {
            try await self.core.saveDraft(
                token: token,
                idempotencyKey: idempotencyKey,
                draftId: draftId,
                baseRevisionId: baseRevisionId,
                content: content.generated
            )
        }
        return DraftSaved(saved)
    }

    /// `discard_draft(id)` (spec/07, spec/05) under a shell-made key:
    /// mark the draft discarded, keeping every revision.
    public func discardDraft(
        idempotencyKey: String, draftId: String
    ) async throws -> Receipt {
        let token = SweetbriarCore.CancelToken()
        let receipt = try await Self.withCancellation(token: token) {
            try await self.core.discardDraft(
                token: token, idempotencyKey: idempotencyKey, draftId: draftId
            )
        }
        return Receipt(receipt)
    }

    /// `open_window` (spec/07): register a window over `spec` and
    /// return its first page at the source's current generation.
    public func openWindow(
        spec: WindowSpec,
        anchor: Anchor,
        limit: UInt32
    ) async throws -> ListWindow {
        let token = SweetbriarCore.CancelToken()
        let window = try await Self.withCancellation(token: token) {
            try await self.core.openWindow(
                token: token,
                spec: spec.generated,
                anchor: anchor.generated,
                limit: limit
            )
        }
        return ListWindow(window)
    }

    /// `read_window` (spec/07): the page `anchor` picks out of the
    /// window at the generation the caller holds. A stale generation
    /// or cursor is `resetRequired`; an unknown or closed window is
    /// `notFound`.
    public func readWindow(
        id: UInt64,
        generation: UInt64,
        anchor: Anchor,
        limit: UInt32
    ) async throws -> ListWindow {
        let token = SweetbriarCore.CancelToken()
        // Signpost "ffi" (plan M0.10): the model's read crossing the
        // bridge into the core.
        let span = ListPrototypeSignposts.begin("ffi")
        defer { ListPrototypeSignposts.end("ffi", span) }
        let window = try await Self.withCancellation(token: token) {
            try await self.core.readWindow(
                token: token,
                windowId: id,
                generation: generation,
                anchor: anchor.generated,
                limit: limit
            )
        }
        return ListWindow(window)
    }

    /// `window_ids` (spec/07 "The id index"): every row's occurrence
    /// id in window order, with the source's current generation.
    public func windowIDs(id: UInt64) async throws -> WindowIDs {
        let token = SweetbriarCore.CancelToken()
        let index = try await Self.withCancellation(token: token) {
            try await self.core.windowIds(token: token, windowId: id)
        }
        return WindowIDs(generation: index.generation, ids: index.ids)
    }

    /// `subscribe` (spec/07 "Subscriptions"): the window's changes from
    /// what it last delivered, pulled with `WindowSubscription.next()`.
    public func subscribe(windowId: UInt64) async throws -> WindowSubscription {
        let token = SweetbriarCore.CancelToken()
        let subscription = try await Self.withCancellation(token: token) {
            try await self.core.subscribe(token: token, windowId: windowId)
        }
        return WindowSubscription(subscription)
    }

    /// `close_window` (spec/07): release the handle. No token — like
    /// `shutdown`, the call can't be cancelled; closing twice is
    /// harmless.
    public func closeWindow(id: UInt64) async {
        await core.closeWindow(windowId: id)
    }

    /// `debug_fill_synthetic` (spec/07 "Debug source"): replace the
    /// synthetic source with `count` rows and return the new
    /// generation. The token counts only until the replacement.
    public func debugFillSynthetic(count: UInt32) async throws -> UInt64 {
        let token = SweetbriarCore.CancelToken()
        return try await Self.withCancellation(token: token) {
            try await self.core.debugFillSynthetic(token: token, count: count)
        }
    }

    /// Close the core. Uncancellable by spec/07: it waits for calls in
    /// flight, so the caller just awaits it.
    public func shutdown() async {
        await core.shutdown()
    }

    /// Run `work` with `token` bound to the surrounding task's
    /// cancellation, and translate core errors into the bridge's
    /// public surface: `Cancelled` becomes `CancellationError`, the
    /// rest `CoreFailure`. Internal, not private: tests drive it with
    /// their own `CallToken` to hold a call in flight.
    static func withCancellation<T>(
        token: some CallToken,
        _ work: () async throws -> T
    ) async throws -> T {
        try await withTaskCancellationHandler {
            do {
                return try await work()
            } catch let error as SweetbriarCore.CoreError {
                if case .Cancelled = error {
                    throw CancellationError()
                }
                throw CoreFailure(error)
            }
        } onCancel: {
            token.cancel()
        }
    }
}

/// One window's stream of events (spec/07 "Subscriptions"). Pull with
/// `next()`, one call at a time; cancelling the calling task cancels
/// the call, and a pending call ends with `unavailable` once the core
/// shuts down.
public final class WindowSubscription: Sendable {
    private let subscription: SweetbriarCore.Subscription

    fileprivate init(_ subscription: SweetbriarCore.Subscription) {
        self.subscription = subscription
    }

    /// The next event: at once when the window's source already moved
    /// past the last one, else when it does. A closed window is
    /// `notFound`; a second concurrent call is `invalidInput`.
    public func next() async throws -> WindowEvent {
        let token = SweetbriarCore.CancelToken()
        let event = try await CoreBridge.withCancellation(token: token) {
            try await self.subscription.next(token: token)
        }
        switch event {
        case .invalidated(let generation):
            return .invalidated(generation: generation)
        case .resetRequired:
            return .resetRequired
        }
    }
}

/// The appearance stream (spec/07): one in-flight `next` at a time,
/// in-memory only. Cancelling the calling task cancels the call, and
/// a pending call ends with `unavailable` once the core shuts down.
public final class AppearanceSubscription: Sendable {
    private let subscription: SweetbriarCore.AppearanceSubscription

    fileprivate init(_ subscription: SweetbriarCore.AppearanceSubscription) {
        self.subscription = subscription
    }

    /// The next event: at once when the source already moved past the
    /// mark, else when it does. A second concurrent call is
    /// `invalidInput`.
    public func next() async throws -> AppearanceEvent {
        let token = SweetbriarCore.CancelToken()
        let event = try await CoreBridge.withCancellation(token: token) {
            try await self.subscription.next(token: token)
        }
        switch event {
        case .invalidated(let generation):
            return .invalidated(generation: generation)
        case .resetRequired:
            return .resetRequired
        }
    }
}

extension AppearanceSubscription: AppearanceEventSource {}

/// The health stream (spec/07): one in-flight `next` at a time,
/// in-memory only. Cancelling the calling task cancels the call, and
/// a pending call ends with `unavailable` once the core shuts down.
public final class HealthSubscription: Sendable {
    private let subscription: SweetbriarCore.HealthSubscription

    fileprivate init(_ subscription: SweetbriarCore.HealthSubscription) {
        self.subscription = subscription
    }

    /// Returns once `health()` changed since this subscription's last
    /// answer; read `health()` again then. Several changes are one
    /// answer. A second concurrent call is `invalidInput`.
    public func next() async throws {
        let token = SweetbriarCore.CancelToken()
        try await CoreBridge.withCancellation(token: token) {
            try await self.subscription.next(token: token)
        }
    }
}

/// The account-health stream (spec/07): one in-flight `next` at a
/// time, in-memory only. Cancelling the calling task cancels the call,
/// and a pending call ends with `unavailable` once the core shuts down.
public final class AccountHealthSubscription: Sendable {
    private let subscription: SweetbriarCore.AccountHealthSubscription

    fileprivate init(_ subscription: SweetbriarCore.AccountHealthSubscription) {
        self.subscription = subscription
    }

    /// Returns once `account_health()` changed since this
    /// subscription's last answer; read `account_health()` again
    /// then. Several changes are one answer. A second concurrent call
    /// is `invalidInput`.
    public func next() async throws {
        let token = SweetbriarCore.CancelToken()
        try await CoreBridge.withCancellation(token: token) {
            try await self.subscription.next(token: token)
        }
    }
}

/// What `withCancellation` cancels when the calling task is
/// cancelled: the core's `CancelToken`, or a test's stand-in.
protocol CallToken: Sendable {
    func cancel()
}

extension SweetbriarCore.CancelToken: CallToken {}

extension CoreBridge: ListWindowSource {
    public func windowEvents(id: UInt64) async throws -> any WindowEventSource {
        try await subscribe(windowId: id)
    }
}

extension WindowSubscription: WindowEventSource {}

extension ParseContext {
    fileprivate var generated: SweetbriarCore.ParseContext {
        SweetbriarCore.ParseContext(tz: tz, clock: clock, typing: typing)
    }
}

extension Setting {
    /// Map the generated record field by field.
    fileprivate init(_ generated: SweetbriarCore.Setting) {
        self.init(
            key: generated.key,
            value: generated.value,
            isDefault: generated.isDefault
        )
    }
}

/// Proton Bridge account setup (spec/07, spec/10); the types and their
/// mapping live in `AccountSetup.swift`.
extension CoreBridge: AccountSetupSource {
    public func addBridgeAccount(
        idempotencyKey: String, request: BridgeAccountRequest
    ) async throws -> BridgeAccountAdded {
        let token = SweetbriarCore.CancelToken()
        let value = try await Self.withCancellation(token: token) {
            try await self.core.addBridgeAccount(
                token: token, idempotencyKey: idempotencyKey, params: request.generated
            )
        }
        return BridgeAccountAdded(value)
    }

    public func bridgeCertificate(port: UInt16, security: EndpointSecurity) async throws -> String {
        let token = SweetbriarCore.CancelToken()
        return try await Self.withCancellation(token: token) {
            try await self.core.bridgeCertificate(token: token, port: port, security: security.generated)
        }
    }

    public func certificateFingerprint(pem: Data) throws -> String {
        do {
            return try SweetbriarCore.certificateFingerprintFromPem(pem: pem)
        } catch let error as SweetbriarCore.CoreError {
            throw CoreFailure(error)
        }
    }
}

/// Finishes a Microsoft 365 sign-in (spec/04-sync-graph).
public protocol GraphAccountSetupSource: Sendable {
    /// The connected account's ID. Microsoft's page decides which mailbox
    /// that is, and without a `tenant` which organization.
    @discardableResult
    func connectGraph(
        idempotencyKey: String, tenant: String?, client: String, code: Data, verifier: Data
    ) async throws -> String
}

extension CoreBridge: GraphAccountSetupSource {
    @discardableResult
    public func connectGraph(
        idempotencyKey: String, tenant: String?, client: String, code: Data, verifier: Data
    ) async throws -> String {
        let token = SweetbriarCore.CancelToken()
        return try await Self.withCancellation(token: token) {
            try await self.core.connectGraph(
                token: token, key: idempotencyKey, tenant: tenant,
                client: client, code: code, verifier: verifier
            )
        }
    }
}

/// Generic IMAP account setup (spec/07); the types and their mapping
/// live in `ImapAccountSetup.swift`.
extension CoreBridge: ImapAccountSetupSource {
    public func addImapAccount(
        idempotencyKey: String, request: ImapAccountRequest
    ) async throws -> BridgeAccountAdded {
        let token = SweetbriarCore.CancelToken()
        let value = try await Self.withCancellation(token: token) {
            try await self.core.addImapAccount(
                token: token, idempotencyKey: idempotencyKey, params: request.generated
            )
        }
        return BridgeAccountAdded(value)
    }
}

extension CoreBridge: ImapPasswordSource {
    public func updateImapPassword(
        idempotencyKey: String, accountId: String, password: Data
    ) async throws {
        let token = SweetbriarCore.CancelToken()
        _ = try await Self.withCancellation(token: token) {
            try await self.core.updateImapPassword(
                token: token, idempotencyKey: idempotencyKey, accountId: accountId,
                password: password
            )
        }
    }
}

/// Proton sign-in (spec/07); the types and their mapping live in
/// `ProtonSignIn.swift`.
extension CoreBridge: ProtonSignInSource {
    public func beginProtonSignIn(
        idempotencyKey: String, params: ProtonSignInRequest
    ) async throws -> BeginProtonSignIn {
        let token = SweetbriarCore.CancelToken()
        let value = try await Self.withCancellation(token: token) {
            try await self.core.beginProtonSignIn(
                token: token, idempotencyKey: idempotencyKey, params: params.generated
            )
        }
        return BeginProtonSignIn(value)
    }

    public func continueProtonSignIn(
        signInId: String, step: ProtonSignInStep
    ) async throws -> ProtonSignInState {
        let token = SweetbriarCore.CancelToken()
        let value = try await Self.withCancellation(token: token) {
            try await self.core.continueProtonSignIn(
                token: token, signInId: signInId, step: step.generated
            )
        }
        return ProtonSignInState(value)
    }

    public func cancelProtonSignIn(signInId: String) async throws {
        let token = SweetbriarCore.CancelToken()
        _ = try await Self.withCancellation(token: token) {
            try await self.core.cancelProtonSignIn(token: token, signInId: signInId)
        }
    }

    public func disconnectAccount(accountId: String) async throws {
        let token = SweetbriarCore.CancelToken()
        _ = try await Self.withCancellation(token: token) {
            try await self.core.disconnectAccount(
                token: token, idempotencyKey: UUID().uuidString, accountId: accountId
            )
        }
    }
}

/// Human verification during sync (spec/04, spec/07); the types live
/// in `SyncVerification.swift`.
extension CoreBridge {
    public func protonVerification(accountId: String) async throws -> SyncVerificationChallenge? {
        let token = SweetbriarCore.CancelToken()
        let challenge = try await Self.withCancellation(token: token) {
            try await self.core.protonVerification(token: token, accountId: accountId)
        }
        return challenge.map { SyncVerificationChallenge(url: $0.url, methods: $0.methods) }
    }

    public func verifyProtonAccount(
        accountId: String, token answerToken: String?, tokenType: String?
    ) async throws {
        let answer = answerToken.map {
            SweetbriarCore.ProtonVerificationAnswer(token: $0, tokenType: tokenType ?? "")
        }
        let token = SweetbriarCore.CancelToken()
        _ = try await Self.withCancellation(token: token) {
            try await self.core.verifyProtonAccount(
                token: token, idempotencyKey: UUID().uuidString, accountId: accountId,
                answer: answer
            )
        }
    }
}

/// Account settings (spec/07 "Account management", spec/10
/// "Notifications"); the types and their mapping live in
/// `AccountSettings.swift`.
extension CoreBridge: AccountSettingsSource {
    /// `update_account` under a shell-made idempotency key: the display
    /// name only (spec/07).
    public func updateAccount(accountId: String, displayName: String) async throws -> Receipt {
        let token = SweetbriarCore.CancelToken()
        let receipt = try await Self.withCancellation(token: token) {
            try await self.core.updateAccount(
                token: token, idempotencyKey: UUID().uuidString,
                accountId: accountId, displayName: displayName
            )
        }
        return Receipt(receipt)
    }

    /// `choose_folder` under a shell-made idempotency key: a generic
    /// IMAP account's Archive or Trash folder (spec/07).
    public func chooseFolder(accountId: String, role: FolderRole, mailboxId: Int64?) async throws
        -> Receipt
    {
        let token = SweetbriarCore.CancelToken()
        let receipt = try await Self.withCancellation(token: token) {
            try await self.core.chooseFolder(
                token: token, idempotencyKey: UUID().uuidString,
                accountId: accountId, role: role.generated, mailboxId: mailboxId
            )
        }
        return Receipt(receipt)
    }

    /// `pause_account` under a shell-made idempotency key: an active
    /// account's worker stops before the receipt (spec/07).
    public func pauseAccount(accountId: String) async throws -> Receipt {
        let token = SweetbriarCore.CancelToken()
        let receipt = try await Self.withCancellation(token: token) {
            try await self.core.pauseAccount(
                token: token, idempotencyKey: UUID().uuidString, accountId: accountId
            )
        }
        return Receipt(receipt)
    }

    /// `resume_account` under a shell-made idempotency key: a paused
    /// account's worker starts once the state change commits
    /// (spec/07).
    public func resumeAccount(accountId: String) async throws -> Receipt {
        let token = SweetbriarCore.CancelToken()
        let receipt = try await Self.withCancellation(token: token) {
            try await self.core.resumeAccount(
                token: token, idempotencyKey: UUID().uuidString, accountId: accountId
            )
        }
        return Receipt(receipt)
    }
}

/// Diagnostics (spec/07 "Queries", spec/10 "Privacy"); the protocol
/// lives in `Diagnostics.swift`.
extension CoreBridge: DiagnosticsSource {
    public func diagnosticsPackage(appVersion: String, osVersion: String) async throws -> String {
        let token = SweetbriarCore.CancelToken()
        return try await Self.withCancellation(token: token) {
            try await self.core.diagnosticsPackage(
                token: token, appVersion: appVersion, osVersion: osVersion)
        }
    }
}

/// New mail (spec/07 "Subscriptions", spec/10 "Notifications");
/// the types and their mapping live in `NewMail.swift`.
extension CoreBridge: NewMailSource {
    public func subscribeNewMail() async throws -> any NewMailStream {
        let token = SweetbriarCore.CancelToken()
        let subscription = try await Self.withCancellation(token: token) {
            try await self.core.subscribeNewMail(token: token)
        }
        return NewMailSubscription(subscription)
    }
}

/// Sending (spec/07 "Commands", "Other queries"); the types and
/// their mapping live in `Send.swift`.
extension CoreBridge: SendSource {
    /// `send_draft(draft_id, revision_id, acks)` under a shell-made
    /// key: a repeated key replays its receipt and the first attempt
    /// id. Once begun the command runs to completion (spec/07).
    public func sendDraft(
        idempotencyKey: String, draftId: String, revisionId: String, acks: [String]
    ) async throws -> SendQueued {
        let token = SweetbriarCore.CancelToken()
        let queued = try await Self.withCancellation(token: token) {
            try await self.core.sendDraft(
                token: token, idempotencyKey: idempotencyKey, draftId: draftId,
                revisionId: revisionId, acks: acks
            )
        }
        return SendQueued(queued)
    }

    /// `schedule_send(draft_id, revision_id, acks, send_at,
    /// unless_answered)` under a shell-made key, like `sendDraft`.
    public func scheduleSend(
        idempotencyKey: String, draftId: String, revisionId: String, acks: [String],
        sendAtMs: Int64, unlessAnswered: Bool
    ) async throws -> SendQueued {
        let token = SweetbriarCore.CancelToken()
        let queued = try await Self.withCancellation(token: token) {
            try await self.core.scheduleSend(
                token: token, idempotencyKey: idempotencyKey, draftId: draftId,
                revisionId: revisionId, acks: acks,
                schedule: SweetbriarCore.SendSchedule(sendAtMs: sendAtMs, unlessAnswered: unlessAnswered)
            )
        }
        return SendQueued(queued)
    }

    /// `send_scheduled_now(attempt_id)` under a shell-made key.
    public func sendScheduledNow(idempotencyKey: String, attemptId: String) async throws -> Receipt {
        let token = SweetbriarCore.CancelToken()
        let receipt = try await Self.withCancellation(token: token) {
            try await self.core.sendScheduledNow(
                token: token, idempotencyKey: idempotencyKey, attemptId: attemptId
            )
        }
        return Receipt(receipt)
    }

    /// `set_reply_reminder(attempt_id, remind_at)` under a shell-made key.
    public func setReplyReminder(
        idempotencyKey: String, attemptId: String, remindAtMs: Int64?
    ) async throws -> Receipt {
        let token = SweetbriarCore.CancelToken()
        let receipt = try await Self.withCancellation(token: token) {
            try await self.core.setReplyReminder(
                token: token, idempotencyKey: idempotencyKey, attemptId: attemptId,
                remindAtMs: remindAtMs
            )
        }
        return Receipt(receipt)
    }

    /// `cancel_send(attempt_id)` under a shell-made key.
    public func cancelSend(idempotencyKey: String, attemptId: String) async throws -> Receipt {
        let token = SweetbriarCore.CancelToken()
        let receipt = try await Self.withCancellation(token: token) {
            try await self.core.cancelSend(
                token: token, idempotencyKey: idempotencyKey, attemptId: attemptId
            )
        }
        return Receipt(receipt)
    }

    /// `resolve_unknown_send(attempt_id, resolution)` under a
    /// shell-made key: the answer crosses both ways (spec/05 step 6).
    public func resolveUnknownSend(
        idempotencyKey: String, attemptId: String, resolution: UnknownResolution
    ) async throws -> ResolvedUnknown {
        let token = SweetbriarCore.CancelToken()
        let resolved = try await Self.withCancellation(token: token) {
            try await self.core.resolveUnknownSend(
                token: token, idempotencyKey: idempotencyKey,
                attemptId: attemptId, resolution: resolution.generated
            )
        }
        return ResolvedUnknown(resolved)
    }

    /// `confirm_send_route(attempt_id)` under a shell-made key.
    public func confirmSendRoute(
        idempotencyKey: String, attemptId: String
    ) async throws -> Receipt {
        let token = SweetbriarCore.CancelToken()
        let receipt = try await Self.withCancellation(token: token) {
            try await self.core.confirmSendRoute(
                token: token, idempotencyKey: idempotencyKey, attemptId: attemptId
            )
        }
        return Receipt(receipt)
    }

    /// `retry_rejected_recipients(attempt_id)` under a shell-made key.
    public func retryRejectedRecipients(
        idempotencyKey: String, attemptId: String
    ) async throws -> Receipt {
        let token = SweetbriarCore.CancelToken()
        let receipt = try await Self.withCancellation(token: token) {
            try await self.core.retryRejectedRecipients(
                token: token, idempotencyKey: idempotencyKey, attemptId: attemptId
            )
        }
        return Receipt(receipt)
    }

    /// `out_box()` (spec/07 "Other queries"): live attempts, then
    /// history. A query: the token races every wait.
    public func outBox() async throws -> OutBox {
        let token = SweetbriarCore.CancelToken()
        let value = try await Self.withCancellation(token: token) {
            try await self.core.outBox(token: token)
        }
        return OutBox(value)
    }

    /// `cross_account_notice(draft_id, revision_id)` (spec/07 "Other
    /// queries"): the cross-account warning for that revision of a
    /// reply or reply-all, or none. A query: the token races every
    /// wait.
    public func crossAccountNotice(
        draftId: String, revisionId: String
    ) async throws -> CrossAccountNotice? {
        let token = SweetbriarCore.CancelToken()
        let value = try await Self.withCancellation(token: token) {
            try await self.core.crossAccountNotice(
                token: token, draftId: draftId, revisionId: revisionId)
        }
        return value.map { CrossAccountNotice($0) }
    }
}

extension Receipt {
    /// Map the generated record field by field.
    init(_ generated: SweetbriarCore.Receipt) {
        self.init(
            command: generated.command,
            resultJson: generated.resultJson,
            createdAtMs: generated.createdAtMs
        )
    }
}

extension SearchRebuildStarted {
    init(_ generated: SweetbriarCore.SearchRebuildStarted) {
        self.init(receipt: Receipt(generated.receipt), jobId: generated.jobId)
    }
}

extension ImportTarget {
    /// Map the bridge enum onto the generated one.
    fileprivate var generated: SweetbriarCore.ImportTarget {
        switch self {
        case .localArchive:
            return .localArchive
        }
    }
}

extension VariantChoice {
    /// Map the bridge record onto the generated one.
    fileprivate var generated: SweetbriarCore.VariantChoice {
        let variant: SweetbriarCore.MboxVariant
        switch self.variant {
        case .mboxo:
            variant = .mboxo
        case .mboxrd:
            variant = .mboxrd
        }
        return SweetbriarCore.VariantChoice(ordinal: ordinal, variant: variant)
    }
}

extension MboxVariant {
    /// Map the generated enum case by case.
    fileprivate init(_ generated: SweetbriarCore.MboxVariant) {
        switch generated {
        case .mboxo:
            self = .mboxo
        case .mboxrd:
            self = .mboxrd
        }
    }
}

extension ImportJobState {
    /// Map the generated enum case by case.
    fileprivate init(_ generated: SweetbriarCore.ImportJobState) {
        switch generated {
        case .inventory:
            self = .inventory
        case .awaitingConfirmation:
            self = .awaitingConfirmation
        case .running:
            self = .running
        case .completed:
            self = .completed
        case .cancelled:
            self = .cancelled
        case .failed:
            self = .failed
        }
    }
}

extension ImportSource {
    /// Map the generated record field by field.
    fileprivate init(_ generated: SweetbriarCore.ImportSource) {
        let kind: ImportSourceKind
        switch generated.kind {
        case .mbox:
            kind = .mbox
        case .eml:
            kind = .eml
        }
        self.init(
            ordinal: generated.ordinal,
            path: generated.path,
            mailbox: generated.mailbox,
            kind: kind,
            messages: generated.messages,
            bytes: generated.bytes,
            sha256: generated.sha256,
            needsVariant: generated.needsVariant,
            variant: generated.variant.map(MboxVariant.init),
            messagesDone: generated.messagesDone
        )
    }
}

extension ImportProblem {
    /// Map the generated record field by field.
    fileprivate init(_ generated: SweetbriarCore.ImportProblem) {
        let kind: ImportProblemKind
        switch generated.kind {
        case .inaccessible:
            kind = .inaccessible
        case .unsupported:
            kind = .unsupported
        case .nonUtf8:
            kind = .nonUtf8
        case .failed:
            kind = .failed
        }
        self.init(path: generated.path, kind: kind, detail: generated.detail)
    }
}

extension ImportJob {
    /// Map the generated record field by field.
    fileprivate init(_ generated: SweetbriarCore.ImportJob) {
        let totals = generated.totals
        self.init(
            id: generated.id,
            state: ImportJobState(generated.state),
            sources: generated.sources.map(ImportSource.init),
            problems: generated.problems.map(ImportProblem.init),
            problemCount: generated.problemCount,
            totals: ImportTotals(
                processed: totals.processed,
                imported: totals.imported,
                duplicates: totals.duplicates,
                rejected: totals.rejected,
                bytesStored: totals.bytesStored,
                readFromHeaders: totals.readFromHeaders,
                readDefault: totals.readDefault,
                flagsIncomplete: totals.flagsIncomplete
            ),
            failure: generated.failure,
            reportPath: generated.reportPath
        )
    }
}

extension Account {
    /// Map the generated record field by field.
    fileprivate init(_ generated: SweetbriarCore.Account) {
        let kind: AccountKind
        switch generated.kind {
        case .local:
            kind = .local
        case .imap:
            kind = .imap
        case .proton:
            kind = .proton
        case .graph:
            kind = .graph
        }
        let state: AccountState
        switch generated.state {
        case .active:
            state = .active
        case .paused:
            state = .paused
        case .needsAttention:
            state = .needsAttention
        case .disconnected:
            state = .disconnected
        }
        self.init(
            accountId: generated.accountId,
            kind: kind,
            displayName: generated.displayName,
            state: state,
            stateReason: generated.stateReason,
            sortOrder: generated.sortOrder,
            username: generated.username,
            graphCanFile: generated.graphCanFile
        )
    }
}

extension MailboxRole {
    /// Map the generated enum case by case.
    fileprivate init(_ generated: SweetbriarCore.MailboxRole) {
        switch generated {
        case .inbox:
            self = .inbox
        case .sent:
            self = .sent
        case .drafts:
            self = .drafts
        case .trash:
            self = .trash
        case .junk:
            self = .junk
        case .archive:
            self = .archive
        case .all:
            self = .all
        case .flagged:
            self = .flagged
        }
    }

    /// Map the bridge enum onto the generated one.
    fileprivate var generated: SweetbriarCore.MailboxRole {
        switch self {
        case .inbox:
            return .inbox
        case .sent:
            return .sent
        case .drafts:
            return .drafts
        case .trash:
            return .trash
        case .junk:
            return .junk
        case .archive:
            return .archive
        case .all:
            return .all
        case .flagged:
            return .flagged
        }
    }
}

extension Mailbox {
    /// Map the generated record field by field.
    fileprivate init(_ generated: SweetbriarCore.Mailbox) {
        let kind: MailboxKind
        switch generated.kind {
        case .folder:
            kind = .folder
        case .label:
            kind = .label
        case .virtual:
            kind = .virtual
        }
        self.init(
            mailboxId: generated.mailboxId,
            accountId: generated.accountId,
            name: generated.name,
            delimiter: generated.delimiter,
            role: generated.role.map(MailboxRole.init),
            roleChosen: generated.roleChosen,
            takesArchived: generated.takesArchived,
            gone: generated.gone,
            kind: kind,
            selectable: generated.selectable,
            total: generated.total,
            unread: generated.unread
        )
    }
}

extension WindowSpec {
    /// Map the bridge enum onto the generated one.
    var generated: SweetbriarCore.WindowSpec {
        switch self {
        case .debugSynthetic:
            return .debugSynthetic
        case .mailbox(let mailboxId):
            return .mailbox(mailboxId: mailboxId)
        case .unified(let role):
            return .unified(role: role.generated)
        case .flagged:
            return .flagged
        case .thread(let threadId):
            return .thread(threadId: threadId)
        case .search(let spec):
            return .search(spec: spec.generated)
        case .view(let viewId):
            return .view(viewId: viewId)
        }
    }
}

extension Anchor {
    /// Map the bridge enum onto the generated one.
    fileprivate var generated: SweetbriarCore.Anchor {
        switch self {
        case .top:
            return .top
        case .after(let cursor):
            return .after(cursor: cursor)
        case .before(let cursor):
            return .before(cursor: cursor)
        case .around(let occurrenceId):
            return .around(occurrenceId: occurrenceId)
        }
    }
}

extension ListCount {
    /// Map the generated enum case by case.
    fileprivate init(_ generated: SweetbriarCore.Count) {
        switch generated {
        case .exact(let n):
            self = .exact(n: n)
        case .atLeast(let n):
            self = .atLeast(n: n)
        case .unknown:
            self = .unknown
        }
    }
}

extension ListRow {
    /// Map the generated record field by field.
    fileprivate init(_ generated: SweetbriarCore.ListRow) {
        self.init(
            occurrenceId: generated.occurrenceId,
            messageId: generated.messageId,
            accountId: generated.accountId,
            mailboxId: generated.mailboxId,
            sortDate: generated.sortDate,
            sender: generated.sender,
            subject: generated.subject,
            snippet: generated.snippet,
            unread: generated.unread,
            flagged: generated.flagged,
            hasAttachments: generated.hasAttachments,
            tags: generated.tags
        )
    }
}

extension ListWindow {
    /// Map the generated record field by field.
    init(_ generated: SweetbriarCore.Window) {
        self.init(
            windowId: generated.windowId,
            generation: generated.generation,
            rows: generated.rows.map { ListRow($0) },
            before: generated.before,
            after: generated.after,
            hasMoreAfter: generated.hasMoreAfter,
            hasMoreBefore: generated.hasMoreBefore,
            total: ListCount(generated.total),
            search: generated.search.map(SearchStatus.init)
        )
    }
}

extension BodyAvailability {
    fileprivate init(_ generated: SweetbriarCore.BodyAvailability) {
        switch generated {
        case .notAcquired: self = .notAcquired
        case .acquired: self = .acquired
        case .acquisitionMissing: self = .acquisitionMissing
        case .acquisitionCorrupt: self = .acquisitionCorrupt
        }
    }
}

extension ReaderAddress {
    fileprivate init(_ generated: SweetbriarCore.ReaderAddress) {
        self.init(
            name: generated.name,
            address: generated.address
        )
    }
}

extension ReaderHeaders {
    fileprivate init(_ generated: SweetbriarCore.ReaderHeaders) {
        self.init(
            from: generated.from.map { ReaderAddress($0) },
            to: generated.to.map { ReaderAddress($0) },
            cc: generated.cc.map { ReaderAddress($0) },
            date: generated.date,
            subject: generated.subject,
            messageId: generated.messageId
        )
    }
}

extension ReaderOccurrence {
    fileprivate init(_ generated: SweetbriarCore.ReaderOccurrence) {
        self.init(
            occurrenceId: generated.occurrenceId,
            mailboxId: generated.mailboxId,
            mailboxName: generated.mailboxName
        )
    }
}

extension ReaderTag {
    fileprivate init(_ generated: SweetbriarCore.ReaderTag) {
        self.init(
            tagId: generated.tagId,
            name: generated.name,
            colorSrgb: generated.colorSrgb
        )
    }
}

extension MessageSelection {
    /// Map the bridge enum onto the generated one.
    var generated: SweetbriarCore.MessageSelection {
        switch self {
        case .occurrenceIds(let ids):
            return .occurrenceIds(ids)
        case .window(let windowId, let generation):
            return .window(windowId: windowId, generation: generation)
        }
    }
}

extension ReaderMessage {
    fileprivate init(_ generated: SweetbriarCore.ReaderMessage) {
        self.init(
            messageId: generated.messageId,
            headers: ReaderHeaders(generated.headers),
            accountId: generated.accountId,
            accountDisplayName: generated.accountDisplayName,
            occurrences: generated.occurrences.map { ReaderOccurrence($0) },
            threadId: generated.threadId,
            tags: generated.tags.map { ReaderTag($0) },
            note: generated.note,
            bodyAvailability: BodyAvailability(generated.bodyAvailability)
        )
    }
}

extension BodyKind {
    fileprivate var generated: SweetbriarCore.BodyKind {
        switch self {
        case .sanitizedHtml: .sanitizedHtml
        case .plainText: .plainText
        case .source: .source
        }
    }

    fileprivate init(_ generated: SweetbriarCore.BodyKind) {
        switch generated {
        case .sanitizedHtml: self = .sanitizedHtml
        case .plainText: self = .plainText
        case .source: self = .source
        }
    }
}

extension RenderWarningCode {
    fileprivate init(_ generated: SweetbriarCore.RenderWarningCode) {
        switch generated {
        case .partialParse: self = .partialParse
        case .charsetReplaced: self = .charsetReplaced
        case .unsupportedContent: self = .unsupportedContent
        case .missingCid: self = .missingCid
        case .ambiguousCid: self = .ambiguousCid
        case .unsafeUrl: self = .unsafeUrl
        case .renditionLimit: self = .renditionLimit
        case .countSaturated: self = .countSaturated
        }
    }
}

extension BodyLease {
    fileprivate init(_ generated: SweetbriarCore.BodyLease) {
        self.init(
            leaseId: generated.leaseId, kind: BodyKind(generated.kind),
            filePath: generated.filePath, byteLength: generated.byteLength,
            remoteContentBlocked: generated.remoteContentBlocked,
            failedSender: generated.failedSender,
            warnings: generated.warnings.map {
                RenderWarning(code: RenderWarningCode($0.code), partId: $0.partId)
            },
            manifestPath: generated.manifestPath
        )
    }
}

extension AttachmentLease {
    fileprivate init(_ generated: SweetbriarCore.AttachmentLease) {
        self.init(
            leaseId: generated.leaseId, filePath: generated.filePath,
            byteLength: generated.byteLength, partId: generated.partId,
            displayName: generated.displayName, mediaType: generated.mediaType
        )
    }
}

// The reading document's generated DTOs cross L1 field for field; the
// app only sees ReadingTypes.swift's mirror (spec/08 import boundary).

extension ReadingDocument {
    fileprivate init(_ generated: SweetbriarCore.ReadingDocument) {
        self.init(
            sourcePartID: generated.sourcePartId, version: generated.version,
            blocks: generated.blocks.map(ReadingBlock.init)
        )
    }
}

extension ReadingBlock {
    fileprivate init(_ generated: SweetbriarCore.ReadingBlock) {
        switch generated {
        case .paragraph(let value):
            self = .paragraph(partID: value.partId, inlines: value.inlines.map(ReadingInline.init))
        case .heading(let value):
            self = .heading(
                partID: value.partId, level: ReadingHeadingLevel(value.level),
                inlines: value.inlines.map(ReadingInline.init)
            )
        case .quote(let value):
            self = .quote(partID: value.partId, blocks: value.blocks.map(ReadingBlock.init))
        case .list(let value):
            self = .list(
                partID: value.partId, ordered: value.ordered, start: value.start,
                reversed: value.reversed, items: value.items.map(ReadingListItem.init)
            )
        case .preformatted(let value):
            self = .preformatted(partID: value.partId, text: value.text)
        }
    }
}

extension ReadingListItem {
    fileprivate init(_ generated: SweetbriarCore.ReadingListItem) {
        self.init(
            partID: generated.partId, number: generated.number,
            blocks: generated.blocks.map(ReadingBlock.init)
        )
    }
}

extension ReadingInline {
    fileprivate init(_ generated: SweetbriarCore.ReadingInline) {
        switch generated {
        case .text(let value):
            self = .text(partID: value.partId, text: value.text)
        case .emphasis(let value):
            self = .emphasis(
                partID: value.partId, strong: value.strong,
                inlines: value.inlines.map(ReadingInline.init)
            )
        case .link(let value):
            self = .link(
                partID: value.partId, destination: value.destination,
                inlines: value.inlines.map(ReadingInline.init)
            )
        case .image(let value):
            self = .image(
                partID: value.partId, alt: value.alt,
                reference: ReadingImageReference(value.reference)
            )
        case .lineBreak(let value):
            self = .lineBreak(partID: value.partId)
        }
    }
}

extension ReadingHeadingLevel {
    fileprivate init(_ generated: SweetbriarCore.ReadingHeadingLevel) {
        switch generated {
        case .h1: self = .h1
        case .h2: self = .h2
        case .h3: self = .h3
        case .h4: self = .h4
        case .h5: self = .h5
        case .h6: self = .h6
        }
    }
}

extension ReadingImageReference {
    fileprivate init(_ generated: SweetbriarCore.ReadingImageReference) {
        switch generated {
        case .remote(let url): self = .remote(url: url)
        case .attachment(let contentId, let partId):
            self = .attachment(contentId: contentId, partId: partId)
        }
    }
}

// The recipient check (spec/07, M6.7a); in this file for `core`.
extension CoreBridge: RecipientFenceSource {
    /// `recipient_fence(draft_id, revision_id)`: a query, so the token
    /// races every wait.
    public func recipientFence(draftId: String, revisionId: String) async throws -> RecipientFence {
        let token = SweetbriarCore.CancelToken()
        let value = try await Self.withCancellation(token: token) {
            try await self.core.recipientFence(token: token, draftId: draftId, revisionId: revisionId)
        }
        return RecipientFence(value)
    }

    /// `allow_recipient` under a fresh idempotency key.
    public func allowRecipient(accountId: String, address: String) async throws -> Receipt {
        let token = SweetbriarCore.CancelToken()
        let receipt = try await Self.withCancellation(token: token) {
            try await self.core.allowRecipient(
                token: token, idempotencyKey: UUID().uuidString, accountId: accountId, address: address)
        }
        return Receipt(receipt)
    }

    /// `remove_recipient_allowance` under a fresh idempotency key.
    public func removeRecipientAllowance(accountId: String, address: String) async throws -> Receipt {
        let token = SweetbriarCore.CancelToken()
        let receipt = try await Self.withCancellation(token: token) {
            try await self.core.removeRecipientAllowance(
                token: token, idempotencyKey: UUID().uuidString, accountId: accountId, address: address)
        }
        return Receipt(receipt)
    }

    /// `recipient_allowances()`, for Settings → Sending.
    public func recipientAllowances() async throws -> [RecipientAllowance] {
        let token = SweetbriarCore.CancelToken()
        let value = try await Self.withCancellation(token: token) {
            try await self.core.recipientAllowances(token: token)
        }
        return value.map(RecipientAllowance.init)
    }
}
