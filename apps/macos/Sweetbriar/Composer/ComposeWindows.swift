import AppKit
import SweetbriarBridge

protocol ComposeSource: DraftStore, RecipientSource, ComposeCatalogSource, AppearanceSource, ComposeCueSource
{
    func createDraft(idempotencyKey: String, source: DraftSource) async throws -> DraftCreated
}

extension CoreBridge: ComposeSource {}

/// App-owned opens and windows outlive the action that requested them. A
/// pending create or open holds the same restore admission as the window it
/// installs. There is one window per draft (spec/08 "Drafts (local)").
@MainActor
final class ComposeWindows {
    private let backups: SharedBackups
    private let appearance: SharedAppearance
    private let cues: SharedComposeCue
    private let openCore: @MainActor () async throws -> any ComposeSource
    /// What failed, for the error's title.
    enum Action {
        case create, open, delete
    }

    private let reportError: @MainActor (Action, any Error) -> Void
    private var pending: [UUID: Task<Void, Never>] = [:]
    private(set) var windows: [String: ComposeWindowController] = [:]
    /// Where the next new compose window's top left goes. The first is
    /// centered; later ones step down and across instead of covering it.
    private var cascade = NSPoint.zero
    /// Stored drafts being opened, by draft id.
    private var opening: [String: Task<ComposeWindowController?, Never>] = [:]
    /// Drafts being deleted; none of them opens meanwhile.
    private var deleting: Set<String> = []
    /// A compose window opened or closed, or an open found its draft gone:
    /// the Drafts list reloads.
    var onWindowsChanged: (@MainActor () -> Void)?
    /// Bring the main window's Out Box forward from a scheduled compose window.
    var onOpenOutBox: (@MainActor () -> Void)?
    private var quitting: Task<Bool, Never>?
    private var isQuitting = false
    /// spec/08's `open_compose` span, from the command to the editor
    /// taking keystrokes.
    private let latency: LatencyRecorder

    init(
        backups: SharedBackups, appearance: SharedAppearance, cues: SharedComposeCue,
        openCore: @escaping @MainActor () async throws -> any ComposeSource,
        reportError: @escaping @MainActor (Action, any Error) -> Void,
        latency: LatencyRecorder = .shared
    ) {
        self.latency = latency
        self.backups = backups
        self.appearance = appearance
        self.cues = cues
        self.openCore = openCore
        self.reportError = reportError
    }

    func newMessage(preferredAccountId: String? = nil) {
        create(source: .new, preferredAccountId: preferredAccountId)
    }

    /// A `mailto:` link's new draft (spec/08 "mailto links"): its fields
    /// are saved as the draft's first revision, so the window opens on
    /// them like any stored draft. The link's addresses are checked
    /// before the draft is created, so a refused link leaves none.
    func newMessage(link: MailtoLink) {
        create(source: .new, preferredAccountId: nil, link: link)
    }

    /// A reply, reply-all or forward draft from the message list's
    /// single selection (spec/08 "Cross-account check"). The core
    /// writes the draft's first revision, so the installed window opens
    /// on that stored revision like any draft (spec/05).
    func compose(source: DraftSource) {
        create(source: source, preferredAccountId: nil)
    }

    /// Create a draft and install its window under one admission: the
    /// same restore fence, cue check, error report and quit handling
    /// for a new message and a reply or forward.
    private func create(source: DraftSource, preferredAccountId: String?, link: MailtoLink? = nil) {
        guard !isQuitting, backups.beginCompose() else { return }
        let span = latency.begin(.openCompose)
        let request = UUID()
        pending[request] = Task { [self] in
            defer { pending[request] = nil }
            do {
                let core = try await openCore()
                // Restore is excluded by compose admission. A refused cue means
                // the shared context is fenced or mismatched; do not create an
                // orphan draft or a window that cannot ever follow its cue.
                guard let cue = cues.model(source: core) else {
                    throw CoreFailure.unavailable(
                        reason: "Compose appearance is unavailable. Try again after the current operation.")
                }
                // The composer's own parser checks a link's addresses
                // first: a refused link creates no draft at all.
                let recipients = try await link?.checkedRecipients(source: core)
                let created = try await core.createDraft(
                    idempotencyKey: request.uuidString, source: source)
                if let link, let recipients {
                    // A new draft's content (spec/05): plain, flowed,
                    // unrouted; the window's identity controls route it.
                    let content = DraftContent(
                        identityId: nil, format: .plain, plainFlowed: true,
                        subject: link.subject ?? "", to: recipients.to, cc: recipients.cc,
                        bcc: recipients.bcc, bodySource: link.body ?? "", attachments: [])
                    do {
                        let base = try await core.draft(id: created.draftId).revision?.revisionId
                        _ = try await core.saveDraft(
                            idempotencyKey: UUID().uuidString, draftId: created.draftId,
                            baseRevisionId: base, content: content)
                    } catch {
                        // Leave no empty draft behind the error.
                        _ = try? await core.discardDraft(
                            idempotencyKey: UUID().uuidString, draftId: created.draftId)
                        throw error
                    }
                }
                let controller = install(
                    created.draftId, source: core, cue: cue,
                    preferredAccountId: preferredAccountId, opening: ComposeOpening(source))
                if let span { measureOpen(span, of: controller) }
            } catch {
                backups.endCompose()
                if !isQuitting { reportError(.create, error) }
            }
        }
    }

    /// spec/08's `open_compose` span ends once the window's draft has
    /// loaded and its editor takes keystrokes; quit doesn't wait for it.
    private func measureOpen(_ span: LatencySpan, of controller: ComposeWindowController) {
        Task { [latency] in
            await controller.waitForLoad()
            guard controller.textView.isEditable, let content = controller.window?.contentView else { return }
            latency.end(span, shownIn: content)
        }
    }

    /// Open a stored draft from the Drafts list. Its window comes forward if
    /// it is open or opening; a failure is reported.
    func open(draftId: String) {
        guard !deleting.contains(draftId) else { return }
        if let controller = windows[draftId] {
            controller.showWindow(nil)
            return
        }
        guard opening[draftId] == nil else { return }
        _ = openStored(draftId, reportsErrors: true)
    }

    /// Delete a draft from the Drafts list, once the user agreed: its
    /// window, if open, closes without saving first.
    func delete(draftId: String) {
        guard !isQuitting, opening[draftId] == nil, !deleting.contains(draftId), backups.beginCompose()
        else { return NSSound.beep() }
        deleting.insert(draftId)
        let request = UUID()
        pending[request] = Task { [self] in
            defer {
                pending[request] = nil
                deleting.remove(draftId)
                backups.endCompose()
                onWindowsChanged?()
            }
            do {
                let core = try await openCore()
                // It may have been sent while the question was open.
                switch try await core.draft(id: draftId).state {
                case .editing: break
                case .queued:
                    throw CoreFailure.unavailable(
                        reason: "It is being sent. Cancel it in the Out Box first.")
                default: return
                }
                if let window = windows[draftId], !(await window.closeForDeletionAndWait()) { return }
                _ = try await core.discardDraft(idempotencyKey: request.uuidString, draftId: draftId)
            } catch {
                if !isQuitting { reportError(.delete, error) }
            }
        }
    }

    /// AppKit restoration (spec/08 "Windows"): the same admission and
    /// one-window rule as `open`, but a refusal restores nothing and
    /// reports nothing.
    func restore(draftId: String) async -> NSWindow? {
        if let controller = windows[draftId] { return controller.window }
        if let task = opening[draftId] { return await task.value?.window }
        return await openStored(draftId, reportsErrors: false)?.value?.window
    }

    private func openStored(
        _ draftId: String, reportsErrors: Bool
    ) -> Task<ComposeWindowController?, Never>? {
        guard !isQuitting, !deleting.contains(draftId), backups.beginCompose() else { return nil }
        let task = Task { [self] () -> ComposeWindowController? in
            defer { opening[draftId] = nil }
            do {
                let source = try await openCore()
                guard let cue = cues.model(source: source) else {
                    throw CoreFailure.unavailable(
                        reason: "Compose appearance is unavailable. Try again after the current operation.")
                }
                let draft = try await source.draft(id: draftId)
                guard draft.state == .editing || draft.state == .queued else {
                    throw CoreFailure.notFound(what: "the draft was sent or discarded")
                }
                guard !isQuitting else {
                    backups.endCompose()
                    return nil
                }
                return install(draftId, source: source, cue: cue, preferredAccountId: nil)
            } catch {
                backups.endCompose()
                if reportsErrors && !isQuitting { reportError(.open, error) }
                onWindowsChanged?()
                return nil
            }
        }
        opening[draftId] = task
        return task
    }

    /// Keep Both (spec/08 "Saving"): create the copy, save the conflicted
    /// window's content as its first revision, then open it. The caller
    /// keeps both keys for an explicit retry, so a lost receipt never makes
    /// a second copy. Nothing here retries by itself.
    func openCopy(
        source copySource: DraftSource, content: DraftContent, createKey: String, saveKey: String
    ) async throws {
        guard !isQuitting, backups.beginCompose() else {
            throw CoreFailure.unavailable(reason: "Drafts can't be copied during quit or restore.")
        }
        do {
            let source = try await openCore()
            guard let cue = cues.model(source: source) else {
                throw CoreFailure.unavailable(
                    reason: "Compose appearance is unavailable. Try again after the current operation.")
            }
            let created = try await source.createDraft(idempotencyKey: createKey, source: copySource)
            let base = try await source.draft(id: created.draftId).revision?.revisionId
            _ = try await source.saveDraft(
                idempotencyKey: saveKey, draftId: created.draftId, baseRevisionId: base, content: content)
            install(created.draftId, source: source, cue: cue, preferredAccountId: nil)
        } catch {
            backups.endCompose()
            throw error
        }
    }

    /// Install the draft's window, or bring its open one forward: either
    /// way the caller's admission is settled exactly once.
    @discardableResult
    private func install(
        _ draftId: String, source: any ComposeSource, cue: ComposeCueModel, preferredAccountId: String?,
        opening: ComposeOpening = .stored
    ) -> ComposeWindowController {
        if let open = windows[draftId] {
            backups.endCompose()
            if !isQuitting { open.showWindow(nil) }
            return open
        }
        let controller = ComposeWindowController(
            source: source, draftId: draftId, preferredAccountId: preferredAccountId,
            appearance: appearance.model(source: source), cue: cue,
            canWrite: { [backups] in backups.canWrite },
            openCopy: { [weak self] in
                guard let self else { throw CoreFailure.unavailable(reason: "Sweetbriar is closing.") }
                try await openCopy(source: $0, content: $1, createKey: $2, saveKey: $3)
            },
            sendSource: source as? any SendSource,
            settingsSource: source as? any SendSafetySettingsSource,
            pasteSource: source as? any PasteConversionSource,
            externalEditor: (source as? any ExternalEditRootSource).map {
                ExternalEditor(root: $0.externalEditRoot, opener: WorkspaceEditorOpener())
            },
            replyAccountSource: source as? any ReplyAccountSource,
            fenceSource: source as? any RecipientFenceSource,
            opening: opening,
            onOpenOutBox: { [weak self] in self?.onOpenOutBox?() })
        if windows.isEmpty { cascade = .zero }
        if let window = controller.window { cascade = window.cascadeTopLeft(from: cascade) }
        windows[draftId] = controller
        controller.onClosed = { [weak self] in
            guard let self else { return }
            windows[draftId] = nil
            if windows.isEmpty { cascade = .zero }
            backups.endCompose()
            onWindowsChanged?()
        }
        // Quit may have arrived during create. Finish ownership, but
        // do not bring a late window in front of the quit decision.
        if !isQuitting { controller.showWindow(nil) }
        onWindowsChanged?()
        return controller
    }

    /// Every send that has begun is in the Out Box, or was given up: a
    /// quit asks about unsent mail after this.
    func finishQueueing() async {
        for controller in Array(windows.values) { await controller.finishQueueing() }
    }

    func quitRefused() {
        for controller in windows.values { controller.quitRefused() }
    }

    /// Called before Backups/Core shutdown. A failure leaves the owner usable
    /// for an explicit retry; no shutdown happens while unsaved text remains.
    func closeForQuit() async -> Bool {
        if let quitting { return await quitting.value }
        isQuitting = true
        let opens = Array(pending.values)
        let stored = Array(opening.values)
        let task = Task { [self] in
            for open in opens { await open.value }
            for open in stored { _ = await open.value }
            var allClosed = true
            for controller in Array(windows.values) {
                if !(await controller.closeAndWait()) {
                    allClosed = false
                    controller.showWindow(nil)
                }
            }
            if !allClosed { isQuitting = false }
            return allClosed
        }
        quitting = task
        let result = await task.value
        if !result { quitting = nil }
        return result
    }
}
