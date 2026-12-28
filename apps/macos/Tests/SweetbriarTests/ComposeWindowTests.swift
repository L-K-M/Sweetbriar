import AppKit
import SweetbriarBridge
import SwiftUI
import Testing

#if canImport(Sweetbriar)
    @testable import Sweetbriar
#endif

private actor ComposeGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        opened = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

/// Real native commands, with an optional held answer AFTER save committed.
/// This is receipt-delivery qualification, not physical disk-failure injection.
private actor ComposeTestSource: ComposeSource {
    let bridge: CoreBridge
    private var createGate: ComposeGate?
    private var draftGate: ComposeGate?
    private var answerGate: ComposeGate?
    private var publishGate: ComposeGate?
    private(set) var publishes = 0
    func holdPublish(_ gate: ComposeGate) { publishGate = gate }
    private var failure: CoreFailure?
    private var parseHold: (text: String, gate: ComposeGate)?
    private(set) var parsed: [String] = []
    private var draftFailures = 0
    private(set) var draftReads = 0
    func failDraftReads(_ count: Int) { draftFailures = count }
    func holdParse(_ text: String, gate: ComposeGate) { parseHold = (text, gate) }
    private(set) var creates = 0
    private(set) var createdIds: [String] = []
    private(set) var saves = 0
    private(set) var acknowledged = 0
    private(set) var preferredQueries: [String?] = []
    init(_ bridge: CoreBridge) { self.bridge = bridge }
    func holdCreate(_ gate: ComposeGate) { createGate = gate }
    func holdDraft(_ gate: ComposeGate) { draftGate = gate }
    func holdAnswer(_ gate: ComposeGate) { answerGate = gate }
    func failSave(_ error: CoreFailure?) { failure = error }
    func release() async {
        await createGate?.open()
        await draftGate?.open()
        await answerGate?.open()
        await publishGate?.open()
        if let parseHold { await parseHold.gate.open() }
        failure = nil
    }
    func createDraft(idempotencyKey: String, source: DraftSource) async throws -> DraftCreated {
        creates += 1
        await createGate?.wait()
        let created = try await bridge.createDraft(idempotencyKey: idempotencyKey, source: source)
        createdIds.append(created.draftId)
        return created
    }
    func draft(id: String) async throws -> Draft {
        await draftGate?.wait()
        draftReads += 1
        if draftFailures > 0 {
            draftFailures -= 1
            throw CoreFailure.unavailable(reason: "The draft read failed.")
        }
        return try await bridge.draft(id: id)
    }
    func composeCue() async throws -> ComposeCueMode { try await bridge.composeCue() }
    func setComposeCue(_ mode: ComposeCueMode) async throws -> Receipt {
        try await bridge.setComposeCue(mode)
    }
    func appearance() async throws -> Appearance { try await bridge.appearance() }
    func appearanceEvents(generation: UInt64) async throws -> any AppearanceEventSource {
        try await bridge.appearanceEvents(generation: generation)
    }
    func setAccountAppearance(
        accountId: String, expectedRevision: Int64, change: AccountAppearanceChange
    ) async throws -> Receipt {
        try await bridge.setAccountAppearance(
            accountId: accountId, expectedRevision: expectedRevision, change: change)
    }
    func setIdentityAppearance(
        identityId: String, expectedRevision: Int64?, change: IdentityAppearanceChange
    ) async throws -> Receipt {
        try await bridge.setIdentityAppearance(
            identityId: identityId, expectedRevision: expectedRevision, change: change)
    }
    nonisolated func palette() -> [PaletteColor] { bridge.palette() }
    func composeCatalog(preferredAccountId: String?) async throws -> ComposeCatalog {
        preferredQueries.append(preferredAccountId)
        return try await bridge.composeCatalog(preferredAccountId: preferredAccountId)
    }
    func parseDraftRecipients(text: String) async throws -> [DraftRecipient] {
        let answer = try await bridge.parseDraftRecipients(text: text)
        parsed.append(text)
        if let parseHold, parseHold.text.utf8.elementsEqual(text.utf8) { await parseHold.gate.wait() }
        return answer
    }
    func recipientCompletions(prefix: String, limit: UInt32) async throws -> [DraftRecipient] {
        try await bridge.recipientCompletions(prefix: prefix, limit: limit)
    }
    func saveDraft(
        idempotencyKey: String, draftId: String, baseRevisionId: String?,
        content: DraftContent
    ) async throws -> DraftSaved {
        saves += 1
        if let failure { throw failure }
        let saved = try await bridge.saveDraft(
            idempotencyKey: idempotencyKey, draftId: draftId,
            baseRevisionId: baseRevisionId, content: content)
        acknowledged += 1
        await answerGate?.wait()
        return saved
    }
    func discardDraft(idempotencyKey: String, draftId: String) async throws -> Receipt {
        try await bridge.discardDraft(idempotencyKey: idempotencyKey, draftId: draftId)
    }
    func publishDraftAttachment(file: URL) async throws -> DraftAttachmentObject {
        publishes += 1
        // Held after the object is durable: a begun native command.
        let object = try await bridge.publishDraftAttachment(file: file)
        await publishGate?.wait()
        return object
    }
    func publishDraftAttachment(bytes: Data) async throws -> DraftAttachmentObject {
        publishes += 1
        let object = try await bridge.publishDraftAttachment(bytes: bytes)
        await publishGate?.wait()
        return object
    }
    func republishDraftAttachment(
        draftId: String, revisionId: String, reference: DraftAttachmentRef
    ) async throws -> DraftAttachmentObject {
        try await bridge.republishDraftAttachment(
            draftId: draftId, revisionId: revisionId, reference: reference)
    }
}

/// A send source whose queue call waits on a gate, so a test can hold
/// the window in `.sending`.
private actor HoldingSendSource: SendSource {
    private var gate: ComposeGate?
    /// The revisions handed to the queue, in order.
    private(set) var queuedRevisions: [String] = []
    private var reminderError: (any Error)?
    func hold(_ gate: ComposeGate) { self.gate = gate }
    func refuseReminder(_ error: any Error) { reminderError = error }

    func sendDraft(
        idempotencyKey: String, draftId: String, revisionId: String, acks: [String]
    ) async throws -> SendQueued {
        queuedRevisions.append(revisionId)
        if let gate { await gate.wait() }
        return SendQueued(
            receipt: Receipt(command: "send_draft", resultJson: "{}", createdAtMs: 0),
            attemptId: "attempt-1")
    }
    func scheduleSend(
        idempotencyKey: String, draftId: String, revisionId: String, acks: [String],
        sendAtMs: Int64, unlessAnswered: Bool
    ) async throws -> SendQueued {
        queuedRevisions.append(revisionId)
        return SendQueued(
            receipt: Receipt(command: "schedule_send", resultJson: "{}", createdAtMs: 0),
            attemptId: "attempt-1")
    }
    func sendScheduledNow(idempotencyKey: String, attemptId: String) async throws -> Receipt {
        fatalError("not part of this test")
    }
    func setReplyReminder(
        idempotencyKey: String, attemptId: String, remindAtMs: Int64?
    ) async throws -> Receipt {
        if let reminderError { throw reminderError }
        return Receipt(command: "set_reply_reminder", resultJson: "{}", createdAtMs: 0)
    }
    func cancelSend(idempotencyKey: String, attemptId: String) async throws -> Receipt {
        Receipt(command: "cancel_send", resultJson: "{}", createdAtMs: 0)
    }
    func resolveUnknownSend(
        idempotencyKey: String, attemptId: String, resolution: UnknownResolution
    ) async throws -> ResolvedUnknown {
        fatalError("not part of this test")
    }
    func confirmSendRoute(idempotencyKey: String, attemptId: String) async throws -> Receipt {
        fatalError("not part of this test")
    }
    func retryRejectedRecipients(idempotencyKey: String, attemptId: String) async throws -> Receipt {
        fatalError("not part of this test")
    }
    func outBox() async throws -> OutBox {
        fatalError("not part of this test")
    }
    func crossAccountNotice(draftId: String, revisionId: String) async throws -> CrossAccountNotice? {
        nil
    }
}

/// The send safety settings the hold reads.
private actor StaticSendSettings: SendSafetySettingsSource {
    func settings() async throws -> [Setting] {
        [Setting(key: SendSafety.undoSecondsKey, value: "7", isDefault: true)]
    }
    func setSetting(key: String, value: String) async throws -> Receipt {
        throw CoreFailure.unavailable(reason: "the test never writes send settings")
    }
}

private struct ComposeClock: FrameClock { func nextFrame() async { await Task.yield() } }

@MainActor
private func composeEventually(_ predicate: @MainActor () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(10)
    while !(await predicate()) {
        if ContinuousClock.now >= deadline { return false }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return true
}

@MainActor
private final class ComposeFixture {
    let bridge: CoreBridge
    let source: ComposeTestSource
    let backups = SharedBackups(didRestore: {}, didClose: {})
    let appearance = SharedAppearance()
    lazy var cues = SharedComposeCue(canWrite: { [backups] in backups.canWrite })
    var controllers: [ComposeWindowController] = []
    var editors: [ArchiveWriteTasks] = []
    var owner: ComposeWindows?
    var errors: [any Error] = []
    init(_ bridge: CoreBridge) {
        self.bridge = bridge
        source = ComposeTestSource(bridge)
    }
    func makeWindow(
        id: String? = nil, canWrite: @escaping @MainActor () -> Bool = { true },
        openCopy: ComposeWindowController.OpenCopy? = nil,
        sendSource: (any SendSource)? = nil,
        settingsSource: (any SendSafetySettingsSource)? = nil,
        externalEditor: ExternalEditor? = nil
    ) async throws -> ComposeWindowController {
        let draftId: String
        if let id {
            draftId = id
        } else {
            draftId = try await bridge.createDraft(idempotencyKey: UUID().uuidString, source: .new).draftId
        }
        let controller = ComposeWindowController(
            source: source, draftId: draftId, canWrite: canWrite, openCopy: openCopy,
            sendSource: sendSource, settingsSource: settingsSource, externalEditor: externalEditor)
        controllers.append(controller)
        try #require(
            await composeEventually { controller.model.content != nil && controller.textView.isEditable })
        return controller
    }
    func makeSavedWindow(subject: String, body: String) async throws -> ComposeWindowController {
        let created = try await bridge.createDraft(idempotencyKey: UUID().uuidString, source: .new)
        let content = DraftContent(
            identityId: nil, format: .plain, plainFlowed: true,
            subject: subject, to: [], cc: [], bcc: [], bodySource: body, attachments: [])
        _ = try await bridge.saveDraft(
            idempotencyKey: UUID().uuidString, draftId: created.draftId,
            baseRevisionId: nil, content: content)
        return try await makeWindow(id: created.draftId)
    }

    func makeEditor() -> ArchiveWriteTasks {
        let editor = ArchiveWriteTasks()
        editors.append(editor)
        return editor
    }

    func makeOwner(latency: LatencyRecorder = .shared) -> ComposeWindows {
        let source = source
        let owner = ComposeWindows(
            backups: backups, appearance: appearance, cues: cues, openCore: { source },
            reportError: { [weak self] in
                self?.errors.append($1)
            }, latency: latency)
        self.owner = owner
        return owner
    }
    func cleanUp() async -> Bool {
        await source.release()
        for editor in editors { await editor.cancelAndWait() }
        let all = controllers + (owner.map { Array($0.windows.values) } ?? [])
        for controller in all {
            if !(await controller.closeAndWait()) {
                // Explicitly abandon only synthetic test edits during cleanup.
                if !(await controller.closeWithoutSavingAndWait()) { return false }
            }
        }
        let closed = await owner?.closeForQuit() != false
        await cues.stopAndWait()
        await appearance.reset()
        return closed
    }
}

@MainActor
private func withComposeFixture(
    reopened: (@MainActor (CoreBridge) async throws -> Void)? = nil,
    body: @MainActor (ComposeFixture) async throws -> Void
) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "sb-compose-\(UUID().uuidString)")
    let config = CoreConfig(
        dataRoot: root.appendingPathComponent("data").path,
        cacheRoot: root.appendingPathComponent("cache").path)
    let bridge = try await CoreBridge.open(
        config: config,
        snapshots: FrameBatcher<[Setting]>(clock: ComposeClock()) { _ in })
    let fixture = ComposeFixture(bridge)
    let result: Result<Void, any Error>
    do {
        let model = try #require(fixture.backups.model(source: bridge))
        await model.refresh()
        try #require(await composeEventually { fixture.backups.canWrite })
        try await body(fixture)
        result = .success(())
    } catch { result = .failure(error) }
    let closed = await fixture.cleanUp()
    #expect(closed, "Retain failed fixture roots instead of deleting evidence: \(root.path)")
    await fixture.backups.cancelAndWait()
    await bridge.shutdown()
    if closed, let reopened {
        let second = try await CoreBridge.open(
            config: config,
            snapshots: FrameBatcher<[Setting]>(clock: ComposeClock()) { _ in })
        do { try await reopened(second) } catch {
            await second.shutdown()
            throw error
        }
        await second.shutdown()
    }
    if closed { try FileManager.default.removeItem(at: root) }
    try result.get()
}

@MainActor
private func editCompose(_ controller: ComposeWindowController, subject: String, body: String) {
    controller.subjectField.stringValue = subject
    controller.textView.string = body
    controller.textDidChange(Notification(name: NSText.didChangeNotification, object: controller.textView))
}

@MainActor
@discardableResult
private func editRecipient(_ field: RecipientField, in controller: ComposeWindowController, text: String)
    throws -> NSTextView
{
    controller.showWindow(nil)
    // Starting a fresh field-editing session resets AppKit's typing undo.
    // Replacements in an already-active editor must use that same session.
    if field.control.currentEditor() == nil { field.control.selectText(nil) }
    let editor = try #require(field.control.currentEditor() as? NSTextView)
    editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
    return editor
}

@MainActor
private final class ComposeCompletion {
    var started = false
    var finished = false
}

@MainActor
private func firstComposeView<T: NSView>(
    _ type: T.Type, in view: NSView, matching: (T) -> Bool = { _ in true }
) -> T? {
    if let result = view as? T, matching(result) { return result }
    for child in view.subviews {
        if let result = firstComposeView(type, in: child, matching: matching) { return result }
    }
    return nil
}

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor
struct ComposeWindowTests {
    @Test func loadingANewDraftPreservesExplicitBodyFocus() async throws {
        try await withComposeFixture { fixture in
            let draft = try await fixture.source.createDraft(idempotencyKey: UUID().uuidString, source: .new)
            let gate = ComposeGate()
            await fixture.source.holdDraft(gate)
            let controller = ComposeWindowController(
                source: fixture.source, draftId: draft.draftId, opening: .newMessage)
            fixture.controllers.append(controller)
            let window = try #require(controller.window)
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            try #require(await composeEventually { window.isKeyWindow })
            try #require(window.makeFirstResponder(controller.textView))
            try #require(controller.model.content == nil && window.firstResponder === controller.textView)

            await gate.open()
            await controller.waitForLoad()
            #expect(controller.textView.isEditable)
            #expect(window.firstResponder === controller.textView)
        }
    }

    /// AppKit leaves the caret behind text a view is given, which is below
    /// the quote. The answer goes above it.
    @Test(arguments: [ComposeOpening.reply, .forward, .stored])
    func aFreshQuoteOpensWithTheCaretAboveIt(_ opening: ComposeOpening) async throws {
        try await withComposeFixture { fixture in
            let created = try await fixture.source.createDraft(
                idempotencyKey: UUID().uuidString, source: .new)
            let content = DraftContent(
                identityId: nil, format: .plain, plainFlowed: true, subject: "Re: Hello", to: [],
                cc: [], bcc: [], bodySource: "\n\nOn Monday, Mira wrote:\n> Hello", attachments: [])
            _ = try await fixture.source.saveDraft(
                idempotencyKey: UUID().uuidString, draftId: created.draftId, baseRevisionId: nil,
                content: content)
            let controller = ComposeWindowController(
                source: fixture.source, draftId: created.draftId, opening: opening)
            fixture.controllers.append(controller)
            await controller.waitForLoad()

            #expect(controller.textView.string == content.bodySource)
            let caret = controller.textView.selectedRange()
            #expect(caret.length == 0)
            #expect((caret.location == 0) == opening.quotesOriginal)
            let startsInTo = controller.window?.initialFirstResponder is NSTokenField
            #expect(startsInTo == opening.startsInRecipients)
        }
    }

    @Test func aFailedFirstDraftLoadCanBeRetriedInTheSameWindow() async throws {
        try await withComposeFixture { fixture in
            let draft = try await fixture.source.createDraft(
                idempotencyKey: UUID().uuidString, source: .new)
            await fixture.source.failDraftReads(2)
            let controller = ComposeWindowController(source: fixture.source, draftId: draft.draftId)
            fixture.controllers.append(controller)
            await controller.waitForLoad()
            #expect(controller.model.content == nil)
            #expect(controller.model.failure != nil)

            let content = try #require(controller.window?.contentView)
            let save = try #require(firstComposeView(NSButton.self, in: content) {
                $0.accessibilityIdentifier() == "composeSave"
            })
            #expect(!save.isEnabled)
            let retry = try #require(firstComposeView(NSButton.self, in: content) {
                $0.accessibilityIdentifier() == "composeRetryDraft"
            })
            #expect(retry.isEnabled)
            retry.performClick(nil)
            try #require(await composeEventually {
                await fixture.source.draftReads == 2 && controller.model.failure != nil
                    && !controller.model.isLoading
            })
            #expect(retry.isEnabled)
            #expect(controller.statusLabel.stringValue.contains("Couldn't load the draft"))
            #expect(controller.statusLabel.stringValue.contains("Retry Draft"))
            retry.performClick(nil)
            try #require(await composeEventually { controller.model.content != nil })
            #expect(save.isEnabled)
            let visibleRetry = firstComposeView(NSButton.self, in: content) {
                $0.accessibilityIdentifier() == "composeRetryDraft" && !$0.isHidden
            }
            #expect(visibleRetry == nil)
        }
    }

    /// Every header row's label shares one width, so the controls they
    /// introduce start at one x. The From row's pop-up button used to be
    /// laid out against its own label's intrinsic width, which put it 17 pt
    /// left of the To, Cc, Bcc and Subject fields.
    @Test func theHeaderControlsShareOneLeadingEdge() async throws {
        try await withComposeFixture { fixture in
            let controller = try await fixture.makeWindow()
            let window = try #require(controller.window)
            window.makeKeyAndOrderFront(nil)
            window.layoutIfNeeded()
            let content = try #require(window.contentView)
            let from = try #require(
                firstComposeView(NSControl.self, in: content) {
                    $0.accessibilityIdentifier() == "composeFrom"
                })
            let to = try #require(
                firstComposeView(NSControl.self, in: content) {
                    $0.accessibilityIdentifier() == "composeTo"
                })
            let subject = try #require(
                firstComposeView(NSControl.self, in: content) {
                    $0.accessibilityIdentifier() == "composeSubject"
                })
            let leading = { (control: NSControl) in
                control.convert(control.bounds.origin, to: content).x
            }
            // Auto Layout's frames are floating point: a rounding
            // difference of a fraction of a point is the same edge.
            let epsilon: CGFloat = 0.5
            #expect(abs(leading(from) - leading(to)) < epsilon)
            #expect(abs(leading(to) - leading(subject)) < epsilon)
        }
    }

    @Test func newMessageCapturesAccountContextBeforeTheHeldCreate() async throws {
        try await withComposeFixture { f in
            let gate = ComposeGate()
            await f.source.holdCreate(gate)
            let owner = f.makeOwner()
            var selectedAccount = "previous-account"
            owner.newMessage(preferredAccountId: selectedAccount)
            selectedAccount = "later-account"
            let began = await composeEventually { await f.source.creates == 1 }
            try #require(began)
            await gate.open()
            let queried = await composeEventually { await f.source.preferredQueries.count == 1 }
            try #require(queried)
            #expect(await f.source.preferredQueries == ["previous-account"])
            #expect(selectedAccount == "later-account")
            let controller = try #require(owner.windows.values.first)
            #expect(controller.identityStrip.strip.accessibilityLabel() == "Without a sending identity")
            #expect(
                controller.window?.titlebarAccessoryViewControllers.contains {
                    $0 === controller.identityStrip
                } == true)
        }
    }

    @Test func ownerSharesCueWithBothNativeWindows() async throws {
        try await withComposeFixture { f in
            let owner = f.makeOwner()
            owner.newMessage()
            owner.newMessage()
            try #require(
                await composeEventually {
                    owner.windows.count == 2 && owner.windows.values.allSatisfy { $0.model.content != nil }
                })
            let cue = try #require(f.cues.model(source: f.source))
            try #require(await composeEventually { cue.mode == .wash })
            #expect(await cue.setMode(.strong))
            try #require(
                await composeEventually {
                    owner.windows.values.allSatisfy {
                        !$0.cueStatusLabel.isHidden
                            && $0.cueStatusLabel.stringValue.contains("Strong appearance is unavailable")
                    }
                })
            #expect(
                owner.windows.values.allSatisfy {
                    $0.window?.styleMask.contains(.fullSizeContentView) == false
                })
        }
    }

    @Test func newComposeWindowsCascadeInsteadOfStacking() async throws {
        try await withComposeFixture { f in
            let owner = f.makeOwner()
            owner.newMessage()
            owner.newMessage()
            try #require(
                await composeEventually {
                    owner.windows.count == 2 && owner.windows.values.allSatisfy { $0.model.content != nil }
                })
            let origins = owner.windows.values.compactMap { $0.window?.frame.origin }
            #expect(origins.count == 2)
            #expect(origins.first != origins.last)
        }
    }

    /// spec/08 "Latency log": New Message's span ends once the window's
    /// editor takes keystrokes.
    @Test func newMessageEndsItsOpenSpanWhenTheEditorTakesKeystrokes() async throws {
        let fixture = try LatencyFixture()
        defer { fixture.cleanUp() }
        try await withComposeFixture { f in
            let owner = f.makeOwner(latency: fixture.recorder)
            owner.newMessage()
            #expect(try await fixture.interactions(count: 1) == [.openCompose])
            let window = try #require(owner.windows.values.first)
            #expect(window.textView.isEditable)
        }
    }

    @Test func nativeSettingsChoiceReachesBothComposeWindows() async throws {
        try await withComposeFixture { f in
            let owner = f.makeOwner()
            owner.newMessage()
            owner.newMessage()
            try #require(
                await composeEventually {
                    owner.windows.count == 2 && owner.windows.values.allSatisfy { $0.model.content != nil }
                })
            let windows = Array(owner.windows.values)
            let cue = try #require(f.cues.model(source: f.source))
            try #require(await composeEventually { cue.mode == .wash })
            let editor = f.makeEditor()
            let view = ComposeCueSettingsView(cue: cue, editor: editor, revision: editor.revision) {
                f.backups.canWrite
            }
            let host = NSHostingView(rootView: view)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 500, height: 320),
                styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            defer { window.close() }
            try #require(
                await composeEventually {
                    firstComposeView(NSButton.self, in: host) {
                        $0.accessibilityIdentifier() == "composeCueStrong"
                    }?.isEnabled == true
                })
            let before = windows.map { $0.model.content }
            let undo = windows.map { $0.textView.undoManager?.canUndo }
            try #require(
                firstComposeView(NSButton.self, in: host) {
                    $0.accessibilityIdentifier() == "composeCueStrong"
                }
            ).performClick(nil)
            try #require(
                await composeEventually {
                    cue.mode == .strong
                        && windows.allSatisfy {
                            $0.cueStatusLabel.stringValue.contains("Strong appearance is unavailable")
                        }
                })
            #expect(windows.map { $0.model.content } == before)
            #expect(windows.map { $0.textView.undoManager?.canUndo } == undo)
        }
    }

    @Test func unavailableCueRefusesBeforeCreatingADraft() async throws {
        try await withComposeFixture { f in
            f.cues.freezeForRestore()
            let owner = f.makeOwner()
            owner.newMessage()
            try #require(await composeEventually { !f.errors.isEmpty })
            #expect(await f.source.creates == 0)
            #expect(owner.windows.isEmpty)
            #expect(f.backups.restoreBlockedReason == nil)
            #expect(try await f.bridge.drafts().isEmpty)
        }
    }

    @Test func quietRecipientValidationKeepsFocusAndSavesCompleteNamedTokens() async throws {
        try await withComposeFixture { f in
            let c = try await f.makeWindow()
            let editor = try editRecipient(
                c.toRecipients, in: c,
                text: "\"Doe, Alex\" <User@EXAMPLE.test>; 東京 <other@example.test>")
            #expect(c.toRecipients.isPending && c.model.isDirty)
            try #require(await composeEventually { c.statusLabel.stringValue == "Saved" })
            #expect(c.toRecipients.control.currentEditor() === editor)
            #expect((c.toRecipients.control.objectValue as? [NSObject])?.count == 2)
            let revision = try #require(try await f.bridge.draft(id: c.model.draftId).revision)
            #expect(
                revision.to == [
                    DraftRecipient(address: "User@EXAMPLE.test", name: "Doe, Alex"),
                    DraftRecipient(address: "other@example.test", name: "東京"),
                ])
            #expect(await f.source.saves == 1)
        }
    }

    @Test func allRecipientFieldsSurviveFormatChangesAndNativeTokenRemoval() async throws {
        try await withComposeFixture { f in
            let c = try await f.makeWindow()
            try editRecipient(c.toRecipients, in: c, text: "To Name <to@example.test>")
            try editRecipient(c.ccRecipients, in: c, text: "\"Cc, Name\" <cc@example.test>")
            try editRecipient(c.bccRecipients, in: c, text: "Bcc Name <Bcc@EXAMPLE.test>")
            editCompose(c, subject: "Named recipients", body: "**Source**")
            let view = try #require(c.window?.contentView)
            let format = try #require(firstComposeView(NSSegmentedControl.self, in: view))
            format.selectedSegment = 1
            let action = try #require(format.action)
            #expect(NSApp.sendAction(action, to: format.target, from: format))
            c.saveNow()
            try #require(await composeEventually { c.statusLabel.stringValue == "Saved" })
            let first = try #require(try await f.bridge.draft(id: c.model.draftId).revision)
            #expect(
                first.to.first?.name == "To Name" && first.cc.first?.name == "Cc, Name"
                    && first.bcc.first?.name == "Bcc Name")
            #expect(
                first.format == .markdown && first.plainFlowed && first.identityId == nil
                    && first.attachments.isEmpty)
            try editRecipient(c.ccRecipients, in: c, text: "")
            #expect(await c.closeAndWait())
            let final = try #require(try await f.bridge.draft(id: c.model.draftId).revision)
            #expect(final.cc.isEmpty && final.to == first.to && final.bcc == first.bcc)
            #expect(
                final.bodySource == "**Source**" && final.subject == "Named recipients"
                    && final.format == .markdown)
        }
    }

    @Test func anInvalidMemberRefusesCloseWithoutDroppingTheValidOne() async throws {
        try await withComposeFixture { f in
            let c = try await f.makeWindow()
            try editRecipient(c.toRecipients, in: c, text: "valid@example.test,broken")
            editCompose(c, subject: "Kept subject", body: "Kept body")
            #expect(!(await c.closeAndWait()))
            #expect(c.toRecipients.isPending && c.toRecipients.problem != nil)
            #expect(c.toRecipients.control.stringValue.contains("broken"))
            #expect(c.model.isDirty && c.textView.isEditable && c.textView.string == "Kept body")
            #expect(try await f.bridge.draft(id: c.model.draftId).revision == nil)
            #expect(await f.source.saves == 0)
            try editRecipient(c.toRecipients, in: c, text: "\"Fixed, Name\" <valid@example.test>")
            #expect(await c.closeAndWait())
            #expect(try await f.bridge.draft(id: c.model.draftId).revision?.to.first?.name == "Fixed, Name")
        }
    }

    @Test func lateAcknowledgmentDoesNotOverwriteNewRawRecipientInputOrClaimItSaved() async throws {
        try await withComposeFixture { f in
            let c = try await f.makeWindow()
            let gate = ComposeGate()
            await f.source.holdAnswer(gate)
            editCompose(c, subject: "Acknowledged", body: "Previous saved text")
            c.saveNow()
            try #require(await composeEventually { await f.source.acknowledged == 1 })
            try editRecipient(c.toRecipients, in: c, text: "valid@example.test,broken")
            await gate.open()
            try #require(await composeEventually { !c.model.isSaving })
            #expect(c.model.isDirty && c.toRecipients.isPending)
            #expect(c.statusLabel.stringValue != "Saved")
            #expect(c.toRecipients.control.stringValue.contains("broken"))
            #expect(!(await c.closeAndWait()))
            #expect(await c.closeWithoutSavingAndWait())
            let revision = try #require(try await f.bridge.draft(id: c.model.draftId).revision)
            #expect(revision.to.isEmpty && revision.bodySource == "Previous saved text")
            #expect(await f.source.saves == 1)
        }
    }

    @Test func staleParsingPreservesLaterRecipientsBodyAndSubject() async throws {
        try await withComposeFixture { f in
            let c = try await f.makeWindow()
            let gate = ComposeGate()
            let old = "Old <old@example.test>"
            await f.source.holdParse(old, gate: gate)
            try editRecipient(c.toRecipients, in: c, text: old)
            let saving = Task { await c.saveAndWait() }
            try #require(await composeEventually { await f.source.parsed.contains(old) })
            try editRecipient(c.toRecipients, in: c, text: "New <New@EXAMPLE.test>")
            editCompose(c, subject: "Later subject", body: "Later body")
            await gate.open()
            #expect(!(await saving.value))
            #expect(await c.closeAndWait())
            let revision = try #require(try await f.bridge.draft(id: c.model.draftId).revision)
            #expect(revision.to == [DraftRecipient(address: "New@EXAMPLE.test", name: "New")])
            #expect(revision.subject == "Later subject" && revision.bodySource == "Later body")
        }
    }

    @Test func abandonmentDrainsBegunParsingWithoutStartingANativeSave() async throws {
        try await withComposeFixture { f in
            let c = try await f.makeWindow()
            let gate = ComposeGate()
            let text = "Abandoned <abandoned@example.test>"
            await f.source.holdParse(text, gate: gate)
            try editRecipient(c.toRecipients, in: c, text: text)
            c.saveNow()
            try #require(await composeEventually { await f.source.parsed.contains(text) })
            let closing = Task { await c.closeWithoutSavingAndWait() }
            try #require(await composeEventually { c.isClosing && !c.toRecipients.control.isEditable })
            closing.cancel()
            #expect(await f.source.saves == 0)
            await gate.open()
            #expect(await closing.value)
            #expect(try await f.bridge.draft(id: c.model.draftId).revision == nil)
            #expect(await f.source.saves == 0)
        }
    }

    @Test func recipientTokenizationDoesNotDestroyNativeTypingUndo() async throws {
        try await withComposeFixture { f in
            let c = try await f.makeWindow()
            let editor = try editRecipient(c.toRecipients, in: c, text: "undo@example.test")
            try #require(await composeEventually { c.statusLabel.stringValue == "Saved" })
            let undo = try #require(editor.undoManager)
            #expect(undo.canUndo)
            if undo.canUndo { undo.undo() }
            #expect(await c.saveAndWait())
            #expect(try await f.bridge.draft(id: c.model.draftId).revision?.to.isEmpty == true)
            #expect(undo.canRedo)
            if undo.canRedo { undo.redo() }
            #expect(await c.saveAndWait())
            #expect(
                try await f.bridge.draft(id: c.model.draftId).revision?.to.first?.address
                    == "undo@example.test")
            #expect(undo.canUndo)
            if undo.canUndo { undo.undo() }
            #expect(await c.closeAndWait())
            #expect(try await f.bridge.draft(id: c.model.draftId).revision?.to.isEmpty == true)
        }
    }

    @Test func validatedRecipientEditsPreserveNativeWholeSessionUndoAndRedo() async throws {
        try await withComposeFixture { f in
            let c = try await f.makeWindow()
            let editor = try editRecipient(c.toRecipients, in: c, text: "first@example.test")
            try #require(await composeEventually { c.statusLabel.stringValue == "Saved" })
            editor.setSelectedRange(NSRange(location: 0, length: editor.string.utf16.count))
            editor.insertText("second@example.test", replacementRange: editor.selectedRange())
            #expect(await c.saveAndWait())
            #expect(
                try await f.bridge.draft(id: c.model.draftId).revision?.to.first?.address
                    == "second@example.test")
            let undo = try #require(editor.undoManager)
            // The independent unchanged-control characterization establishes
            // AppKit's whole-editing-session undo, not one step per autosave.
            #expect(undo.canUndo)
            if undo.canUndo { undo.undo() }
            #expect(await c.saveAndWait())
            #expect(try await f.bridge.draft(id: c.model.draftId).revision?.to.isEmpty == true)
            #expect(undo.canRedo)
            if undo.canRedo { undo.redo() }
            #expect(await c.closeAndWait())
            #expect(
                try await f.bridge.draft(id: c.model.draftId).revision?.to.first?.address
                    == "second@example.test")
        }
    }

    @Test func nativeRecipientClipboardFormattingRoundTripsNamesAndAddressBytes() async throws {
        try await withComposeFixture { f in
            let field = RecipientField(label: "To", source: f.bridge)
            let expected = [
                DraftRecipient(address: "User@EXAMPLE.test", name: "Doe, \"A\\B\" 東京"),
                DraftRecipient(address: "other@example.test", name: nil),
            ]
            field.load(expected)
            let objects = try #require(field.control.objectValue as? [Any])
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.clearContents() }
            #expect(field.tokenField(field.control, writeRepresentedObjects: objects, to: pasteboard))
            let text = try #require(pasteboard.string(forType: .string))
            #expect(RecipientField.sameBytes(try await f.bridge.parseDraftRecipients(text: text), expected))
            #expect(field.tokenField(field.control, readFrom: pasteboard)?.count == 1)
            await field.stopAndWait()
        }
    }

    @Test func normalizationOnlyEditsReachANewAcknowledgedRevision() async throws {
        try await withComposeFixture { f in
            let original = "Caf\u{e9}"
            let edited = "Cafe\u{301}"
            #expect(original == edited && !original.utf8.elementsEqual(edited.utf8))
            let controller = try await f.makeSavedWindow(subject: original, body: original)
            let base = controller.model.baseRevisionId
            editCompose(controller, subject: edited, body: edited)
            #expect(controller.textView.string.utf8.elementsEqual(edited.utf8))
            #expect(controller.model.isDirty, "canonically equivalent bytes are still an edit")
            #expect(controller.model.content?.subject.utf8.elementsEqual(edited.utf8) == true)
            #expect(controller.model.content?.bodySource.utf8.elementsEqual(edited.utf8) == true)
            #expect(await controller.closeAndWait())
            let revision = try #require(try await f.bridge.draft(id: controller.model.draftId).revision)
            #expect(revision.revisionId != base)
            #expect(revision.subject.utf8.elementsEqual(edited.utf8))
            #expect(revision.bodySource.utf8.elementsEqual(edited.utf8))
        }
    }

    @Test func cleanReloadPublishesExactCanonicallyEquivalentSourceBytes() async throws {
        try await withComposeFixture { f in
            let original = "Caf\u{e9}"
            let replacement = "Cafe\u{301}"
            let controller = try await f.makeSavedWindow(subject: original, body: original)
            var content = try #require(controller.model.content)
            content.subject = replacement
            content.bodySource = replacement
            let saved = try await f.bridge.saveDraft(
                idempotencyKey: UUID().uuidString,
                draftId: controller.model.draftId, baseRevisionId: controller.model.baseRevisionId,
                content: content)
            await controller.model.reload()
            try #require(controller.model.baseRevisionId == saved.revisionId && !controller.model.isDirty)
            try #require(
                await composeEventually {
                    controller.subjectField.stringValue.utf8.elementsEqual(replacement.utf8)
                        && controller.textView.string.utf8.elementsEqual(replacement.utf8)
                }, "a clean reload must publish the exact stored source, not its old equivalent")
        }
    }

    @Test func nativeFieldAndTextViewDelegatesReachTheRevisionModel() async throws {
        try await withComposeFixture { f in
            let controller = try await f.makeWindow()
            controller.showWindow(nil)
            let window = try #require(controller.window)
            try #require(window.makeFirstResponder(controller.subjectField))
            let fieldEditor = try #require(controller.subjectField.currentEditor() as? NSTextView)
            fieldEditor.insertText("Native subject", replacementRange: NSRange(location: 0, length: 0))
            #expect(controller.model.content?.subject == "Native subject")
            try #require(window.makeFirstResponder(controller.textView))
            controller.textView.insertText("Native body", replacementRange: NSRange(location: 0, length: 0))
            #expect(controller.model.content?.bodySource == "Native body" && controller.model.isDirty)
            #expect(controller.textView.isOnTextKit2)
            #expect(await controller.closeAndWait())
            let revision = try #require(try await f.bridge.draft(id: controller.model.draftId).revision)
            #expect(revision.subject == "Native subject" && revision.bodySource == "Native body")
        }
    }

    @Test func disabledEditorCannotFormatFrozenText() {
        let editor = ComposerTextView()
        editor.string = "Frozen"
        editor.mode = .markdown
        editor.setSelectedRange(NSRange(location: 0, length: 6))
        editor.isEditable = false
        let bold = NSMenuItem(
            title: "Bold", action: #selector(ComposerTextView.toggleBoldMarkdown(_:)), keyEquivalent: "b")
        #expect(!editor.validateMenuItem(bold))
        editor.toggleBoldMarkdown(nil)
        #expect(editor.string == "Frozen")
        #expect(editor.isOnTextKit2)
    }

    @Test func closeWaitsForNativeReceiptAndPreservesOtherFields() async throws {
        try await withComposeFixture { f in
            let created = try await f.bridge.createDraft(idempotencyKey: UUID().uuidString, source: .new)
            let object = try await f.bridge.publishDraftAttachment(bytes: Data("attachment".utf8))
            let content = DraftContent(
                identityId: nil, format: .plain, plainFlowed: false, subject: "Original",
                to: [DraftRecipient(address: "to@example.test", name: "Recipient")],
                cc: [DraftRecipient(address: "cc@example.test", name: nil)],
                bcc: [DraftRecipient(address: "bcc@example.test", name: "Hidden")], bodySource: "Old body",
                attachments: [.new(object: object, filename: "note.txt", mediaType: "text/plain")])
            _ = try await f.bridge.saveDraft(
                idempotencyKey: UUID().uuidString, draftId: created.draftId,
                baseRevisionId: nil, content: content)
            let controller = try await f.makeWindow(id: created.draftId)
            let gate = ComposeGate()
            await f.source.holdAnswer(gate)
            editCompose(controller, subject: "Edited subject", body: "# Café\nمرحبا\n")
            let completion = ComposeCompletion()
            let close = Task {
                completion.started = true
                let result = await controller.closeAndWait()
                completion.finished = true
                return result
            }
            try #require(await composeEventually { await f.source.acknowledged == 1 })
            #expect(
                controller.isClosing && !controller.textView.isEditable && !controller.subjectField.isEditable
            )
            #expect(controller.statusLabel.stringValue == "Saving…" && !completion.finished)
            let native = try #require(try await f.bridge.draft(id: created.draftId).revision)
            #expect(native.subject == "Edited subject" && native.bodySource == "# Café\nمرحبا\n")
            #expect(native.to == content.to && native.cc == content.cc && native.bcc == content.bcc)
            #expect(native.identityId == nil && native.accountId == nil && !native.plainFlowed)
            #expect(native.attachments.first?.objectSha256 == object.objectSha256)
            close.cancel()
            #expect(!completion.finished)
            await gate.open()
            #expect(await close.value)
            #expect(!controller.model.isDirty && controller.model.baseRevisionId == native.revisionId)
            #expect(controller.textView.isOnTextKit2)
        }
    }

    @Test func failedFlushRefusesCloseAndKeepsTextForExplicitRetry() async throws {
        try await withComposeFixture { f in
            let controller = try await f.makeWindow()
            await f.source.failSave(.unavailable(reason: "synthetic save refusal"))
            editCompose(controller, subject: "Keep me", body: "Unacknowledged text")
            #expect(!(await controller.closeAndWait()))
            #expect(!controller.isClosing && controller.textView.isEditable)
            #expect(controller.model.isDirty && controller.textView.string == "Unacknowledged text")
            #expect(controller.statusLabel.stringValue.contains("synthetic save refusal"))
            #expect(try await f.bridge.draft(id: controller.model.draftId).revision == nil)
            await f.source.failSave(nil)
            #expect(await controller.closeAndWait())
            #expect(
                try await f.bridge.draft(id: controller.model.draftId).revision?.bodySource
                    == "Unacknowledged text")
        }
    }

    @Test func conflictRefusesCloseWithoutRetryingOrReplacingEitherContent() async throws {
        try await withComposeFixture { f in
            let controller = try await f.makeWindow()
            editCompose(controller, subject: "Losing window", body: "Keep this unsaved text")
            let winner = DraftContent(
                identityId: nil, format: .plain, plainFlowed: true, subject: "Winner",
                to: [], cc: [], bcc: [], bodySource: "Other window's revision", attachments: [])
            _ = try await f.bridge.saveDraft(
                idempotencyKey: UUID().uuidString, draftId: controller.model.draftId,
                baseRevisionId: nil, content: winner)
            #expect(!(await controller.closeAndWait()))
            #expect(!(await controller.closeAndWait()))
            #expect(controller.model.conflict != nil && controller.model.isDirty)
            #expect(controller.textView.string == "Keep this unsaved text")
            #expect(
                try await f.bridge.draft(id: controller.model.draftId).revision?.bodySource
                    == winner.bodySource)
            #expect(await f.source.saves == 1)
        }
    }

    @Test func pendingCreateBlocksRestoreAndCancelledQuitStillDrainsIt() async throws {
        try await withComposeFixture { f in
            let gate = ComposeGate()
            await f.source.holdCreate(gate)
            let owner = f.makeOwner()
            // A message with nothing in it would leave no draft to look for.
            owner.newMessage(link: MailtoLink(subject: "Drained"))
            try #require(await composeEventually { await f.source.creates == 1 })
            #expect(owner.windows.isEmpty && f.backups.restoreBlockedReason?.contains("compose") == true)
            let completion = ComposeCompletion()
            let quit = Task {
                completion.started = true
                let result = await owner.closeForQuit()
                completion.finished = true
                return result
            }
            try #require(await composeEventually { completion.started })
            quit.cancel()
            #expect(!completion.finished)
            await gate.open()
            #expect(await quit.value)
            #expect(owner.windows.isEmpty && f.backups.restoreBlockedReason == nil && f.errors.isEmpty)
            let drafts = try await f.bridge.drafts()
            let row = try #require(drafts.first)
            #expect(drafts.count == 1)
            #expect(try await f.bridge.draft(id: row.draftId).revision?.subject == "Drained")
        }
    }

    @Test func failedQuitKeepsAdmissionUntilAnExplicitSuccessfulRetry() async throws {
        try await withComposeFixture { f in
            let owner = f.makeOwner()
            owner.newMessage()
            try #require(await composeEventually { owner.windows.values.first?.model.content != nil })
            let controller = try #require(owner.windows.values.first)
            editCompose(controller, subject: "Quit refusal", body: "Still here")
            await f.source.failSave(.unavailable(reason: "synthetic quit refusal"))
            #expect(!(await owner.closeForQuit()))
            #expect(owner.windows.count == 1 && f.backups.restoreBlockedReason != nil)
            #expect(controller.model.isDirty && controller.textView.isEditable)
            await f.source.failSave(nil)
            #expect(await owner.closeForQuit())
            #expect(owner.windows.isEmpty && f.backups.restoreBlockedReason == nil)
            #expect(
                try await f.bridge.draft(id: controller.model.draftId).revision?.bodySource == "Still here")
        }
    }

    @Test func aClosedNativeEditorReopensItsSavedRevisionWithoutASendingAccount() async throws {
        var draftId: String?
        var revisionId: String?
        try await withComposeFixture(
            reopened: { bridge in
                let id = try #require(draftId)
                let revision = try #require(try await bridge.draft(id: id).revision)
                #expect(revision.revisionId == revisionId && revision.subject == "Reopen me")
                #expect(
                    revision.bodySource == "**Saved source**" && revision.identityId == nil
                        && revision.accountId == nil)
                #expect(revision.format == .markdown)
                #expect(try await bridge.accounts().allSatisfy { $0.kind == .local })
            },
            body: { f in
                let controller = try await f.makeWindow()
                editCompose(controller, subject: "Reopen me", body: "**Saved source**")
                let content = try #require(controller.window?.contentView)
                let format = try #require(firstComposeView(NSSegmentedControl.self, in: content))
                format.selectedSegment = 1
                let action = try #require(format.action)
                #expect(NSApp.sendAction(action, to: format.target, from: format))
                #expect(controller.textView.mode == .markdown && controller.textView.isOnTextKit2)
                #expect(await controller.closeAndWait())
                draftId = controller.model.draftId
                revisionId = controller.model.baseRevisionId
                #expect(revisionId != nil)
            })
    }

    @Test func aSendInFlightFreezesTheFromPopupAndAttach() async throws {
        let gate = ComposeGate()
        let sendSource = HoldingSendSource()
        await sendSource.hold(gate)
        try await withComposeFixture { f in
            let controller = try await f.makeWindow(
                sendSource: sendSource, settingsSource: StaticSendSettings())
            // The identity catalog may still be loading when the draft
            // first appears.
            try #require(await composeEventually { controller.identityControls.popup.isEnabled })
            #expect(controller.attachmentControls.attachButton.isEnabled)

            let sending = Task { await controller.sendModel?.send() }
            try #require(await composeEventually {
                controller.sendModel?.isBusy == true
                    && !controller.identityControls.popup.isEnabled
                    && !controller.attachmentControls.attachButton.isEnabled
            })
            // The send freezes the editor, recipients and subject; the
            // From popup and Attach… belong to the same fence. The window
            // follows the send in a task of its own.
            #expect(await composeEventually { !controller.identityControls.popup.isEnabled })
            #expect(!controller.attachmentControls.attachButton.isEnabled)

            await gate.open()
            try #require(await composeEventually {
                if case .held = controller.sendModel?.state { return true } else { return false }
            })
            #expect(await controller.sendModel?.undo() == true)
            _ = await sending.value
            try #require(await composeEventually { controller.sendModel?.isBusy == false })
            try #require(await composeEventually { controller.identityControls.popup.isEnabled })
            #expect(controller.attachmentControls.attachButton.isEnabled)
        }
    }

    @Test func aReminderFailureAfterSchedulingFreezesTheComposerAndOffersOutBox() async throws {
        let sendSource = HoldingSendSource()
        await sendSource.refuseReminder(CoreFailure.unavailable(reason: "not now"))
        try await withComposeFixture { f in
            let controller = try await f.makeWindow(
                sendSource: sendSource, settingsSource: StaticSendSettings())
            try #require(await composeEventually { controller.identityControls.popup.isEnabled })
            editCompose(controller, subject: "Later", body: "Body")
            let openedOutBox = ComposeCompletion()
            controller.onOpenOutBox = { openedOutBox.started = true }
            controller.sendModel?.reminder = .oneDay

            #expect(
                await controller.sendModel?.schedule(
                    at: Date(timeIntervalSince1970: 1_900_000_000)) == true)
            try #require(await composeEventually {
                controller.sendModel?.isBusy == true && !controller.subjectField.isEditable
            })
            #expect(!controller.textView.isEditable)
            #expect(!controller.identityControls.popup.isEnabled)
            #expect(!controller.attachmentControls.attachButton.isEnabled)
            #expect(!controller.sendButton.isEnabled)
            #expect(!controller.sendLaterButton.isEnabled)
            #expect(await controller.sendModel?.send() == false)
            #expect(await sendSource.queuedRevisions.count == 1)

            let content = try #require(controller.window?.contentView)
            let status = try #require(
                firstComposeView(NSTextField.self, in: content) {
                    $0.accessibilityIdentifier() == "composeSendStatus"
                })
            #expect(status.stringValue.hasPrefix("The message is scheduled."))
            let openOutBox = try #require(
                firstComposeView(NSButton.self, in: content) {
                    $0.accessibilityIdentifier() == "composeOpenOutBox"
                })
            #expect(!openOutBox.isHiddenOrHasHiddenAncestor)
            openOutBox.performClick(nil)
            #expect(openedOutBox.started)
        }
    }

    @Test func markedBodyTextDefersAutosaveSaveAndSendUntilCommit() async throws {
        let sendSource = HoldingSendSource()
        try await withComposeFixture { f in
            let controller = try await f.makeWindow(
                sendSource: sendSource, settingsSource: StaticSendSettings())
            controller.window?.makeFirstResponder(controller.textView)
            controller.textView.string = "Committed"
            controller.textDidChange(
                Notification(name: NSText.didChangeNotification, object: controller.textView))
            controller.textView.setMarkedText(
                "編集中", selectedRange: .init(location: 3, length: 0),
                replacementRange: .init(location: 9, length: 0))
            controller.textDidChange(
                Notification(name: NSText.didChangeNotification, object: controller.textView))
            #expect(controller.textView.hasMarkedText())
            let markedRange = controller.textView.markedRange()

            try await Task.sleep(for: .milliseconds(1_800))
            #expect(await f.source.saves == 0)
            #expect(controller.model.content?.bodySource == "Committed")
            #expect(await controller.saveAndWait() == false)
            #expect(await controller.sendModel?.send() == false)
            #expect(await sendSource.queuedRevisions.isEmpty)
            #expect(controller.textView.hasMarkedText() && controller.textView.markedRange() == markedRange)
            #expect(controller.window?.firstResponder === controller.textView)

            controller.textView.unmarkText()
            controller.textDidChange(
                Notification(name: NSText.didChangeNotification, object: controller.textView))
            #expect(!controller.textView.hasMarkedText())
            #expect(controller.model.content?.bodySource == "Committed編集中")

            try await Task.sleep(for: .milliseconds(1_800))
            #expect(await f.source.saves == 1)
            let draft = try await f.bridge.draft(id: controller.model.draftId)
            #expect(draft.revision?.bodySource == "Committed編集中")

            #expect(await controller.sendModel?.send() == true)
            try #require(await composeEventually {
                if case .held = controller.sendModel?.state { return true } else { return false }
            })
            #expect(await sendSource.queuedRevisions.count == 1)
            #expect(await controller.sendModel?.undo() == true)
        }
    }

    @Test func markedSubjectTextIsNotSavedUntilCommit() async throws {
        try await withComposeFixture { f in
            let controller = try await f.makeWindow()
            controller.showWindow(nil)
            controller.window?.makeKeyAndOrderFront(nil)
            controller.window?.makeFirstResponder(controller.subjectField)
            let editor = try #require(controller.subjectField.currentEditor() as? NSTextView)
            controller.subjectField.stringValue = "Committed subject"
            editor.string = "Committed subject"
            controller.controlTextDidChange(
                Notification(name: NSControl.textDidChangeNotification, object: controller.subjectField))
            editor.setMarkedText(
                "編集中", selectedRange: .init(location: 3, length: 0),
                replacementRange: .init(location: 17, length: 0))
            controller.controlTextDidChange(
                Notification(name: NSControl.textDidChangeNotification, object: controller.subjectField))
            #expect(editor.hasMarkedText())
            #expect(controller.model.content?.subject == "Committed subject")
            #expect(await controller.saveAndWait() == false)
            #expect(await f.source.saves == 0)

            editor.unmarkText()
            controller.subjectField.stringValue = editor.string
            controller.controlTextDidChange(
                Notification(name: NSControl.textDidChangeNotification, object: controller.subjectField))
            #expect(!editor.hasMarkedText())
            #expect(controller.model.content?.subject == "Committed subject編集中")
            #expect(await controller.saveAndWait() == true)
            #expect(await f.source.saves == 1)
        }
    }

    /// Send freezes the editor before it settles publications (spec/05:
    /// the revision sent is the one saved). An image admitted before
    /// Send goes with the message whether its bytes arrive before or
    /// during the freeze, never by timing.
    @Test func anInlineImageStillPublishingGoesWithTheSend() async throws {
        let sendSource = HoldingSendSource()
        try await withComposeFixture { f in
            let controller = try await f.makeWindow(
                sendSource: sendSource, settingsSource: StaticSendSettings())
            try #require(await composeEventually { controller.identityControls.popup.isEnabled })
            try useMarkdown(controller)
            editCompose(controller, subject: "Picture", body: "Look: ")
            let gate = ComposeGate()
            try await beginHeldInlineImage(f, controller, gate: gate)

            let sending = Task { await controller.sendModel?.send() }
            try #require(await composeEventually { controller.sendModel?.isBusy == true })
            #expect(!controller.textView.isEditable)
            await gate.open()
            try #require(await composeEventually {
                if case .held = controller.sendModel?.state { return true } else { return false }
            })
            let revision = try await f.bridge.draft(id: controller.model.draftId).revision
            #expect(carriesTheInlineImage(revision), "\(String(describing: revision))")
            #expect(await sendSource.queuedRevisions == [revision?.revisionId].compactMap { $0 })
            #expect(await controller.sendModel?.undo() == true)
            _ = await sending.value
        }
    }

    /// Closing the window while a send settles freezes nothing more: the
    /// image's reference still joins the revision the send queues.
    @Test func anImageArrivingAfterCloseDuringASendStillGoesWithIt() async throws {
        let sendSource = HoldingSendSource()
        try await withComposeFixture { f in
            let controller = try await f.makeWindow(
                sendSource: sendSource, settingsSource: StaticSendSettings())
            try #require(await composeEventually { controller.identityControls.popup.isEnabled })
            try useMarkdown(controller)
            editCompose(controller, subject: "Picture", body: "Look: ")
            let gate = ComposeGate()
            try await beginHeldInlineImage(f, controller, gate: gate)

            let sending = Task { await controller.sendModel?.send() }
            try #require(await composeEventually { controller.sendModel?.isBusy == true })
            let close = Task { await controller.closeAndWait() }
            try #require(await composeEventually { controller.isClosing })
            await gate.open()
            try #require(await composeEventually { await sendSource.queuedRevisions.count == 1 })
            #expect(await close.value)
            let revision = try await f.bridge.draft(id: controller.model.draftId).revision
            #expect(carriesTheInlineImage(revision), "\(String(describing: revision))")
            #expect(await sendSource.queuedRevisions == [revision?.revisionId].compactMap { $0 })
            if case .held = controller.sendModel?.state { _ = await controller.sendModel?.undo() }
            _ = await sending.value
        }
    }

    /// A close that begins while the send's own save is in flight waits
    /// on that save after the send does, and Swift wakes the later
    /// waiter first. The close's fences must still not stop the autosave
    /// before the send reads its save's acknowledgement: the send queues.
    @Test func aCloseWaitingOnTheSendsSaveStillLetsTheSendQueue() async throws {
        let sendSource = HoldingSendSource()
        try await withComposeFixture { f in
            let controller = try await f.makeWindow(
                sendSource: sendSource, settingsSource: StaticSendSettings())
            try #require(await composeEventually { controller.identityControls.popup.isEnabled })
            try useMarkdown(controller)
            editCompose(controller, subject: "Picture", body: "Look: ")
            let publish = ComposeGate()
            try await beginHeldInlineImage(f, controller, gate: publish)
            let answer = ComposeGate()
            await f.source.holdAnswer(answer)
            let savesBefore = await f.source.saves

            let sending = Task { await controller.sendModel?.send() }
            try #require(await composeEventually { controller.sendModel?.isBusy == true })
            await publish.open()
            // The send's save has committed and its answer is held.
            try #require(await composeEventually { await f.source.saves == savesBefore + 1 })
            let close = Task { await controller.closeAndWait() }
            try #require(await composeEventually { controller.isClosing })
            // Let the close reach its flush and wait on the same save.
            try await Task.sleep(for: .milliseconds(200))
            await answer.open()

            try #require(await composeEventually { await sendSource.queuedRevisions.count == 1 })
            #expect(await close.value)
            let revision = try await f.bridge.draft(id: controller.model.draftId).revision
            #expect(carriesTheInlineImage(revision), "\(String(describing: revision))")
            #expect(await sendSource.queuedRevisions == [revision?.revisionId].compactMap { $0 })
            if case .held = controller.sendModel?.state { _ = await controller.sendModel?.undo() }
            _ = await sending.value
        }
    }

    /// A send that has left the editor but not reached the Out Box: the
    /// close and a quit both wait for it, and neither for the undo window.
    @Test func aCloseWaitsUntilTheSendIsQueued() async throws {
        let sendSource = HoldingSendSource()
        try await withComposeFixture { f in
            let controller = try await f.makeWindow(
                sendSource: sendSource, settingsSource: StaticSendSettings())
            editCompose(controller, subject: "Lunch", body: "At noon?")
            let gate = ComposeGate()
            await sendSource.hold(gate)
            let sending = Task { await controller.sendModel?.send() }
            try #require(await composeEventually { await sendSource.queuedRevisions.count == 1 })

            var queued = false
            let quit = Task {
                await controller.finishQueueing()
                queued = true
            }
            let close = Task { await controller.closeAndWait() }
            try #require(await composeEventually { controller.isClosing })
            try await Task.sleep(for: .milliseconds(200))
            #expect(!queued)
            #expect(controller.sendModel?.state == .sending)

            await gate.open()
            await quit.value
            #expect(await close.value)
            #expect(await sending.value == true)
            if case .held = controller.sendModel?.state { _ = await controller.sendModel?.undo() }
        }
    }

    /// The frozen body stays selectable, for copying: a selection made
    /// after the image was chosen is kept, its reference going in after.
    @Test func aLateImageReferenceNeverReplacesTextSelectedMeanwhile() async throws {
        let sendSource = HoldingSendSource()
        try await withComposeFixture { f in
            let controller = try await f.makeWindow(
                sendSource: sendSource, settingsSource: StaticSendSettings())
            try #require(await composeEventually { controller.identityControls.popup.isEnabled })
            try useMarkdown(controller)
            editCompose(controller, subject: "Picture", body: "Look: keep this")
            let gate = ComposeGate()
            try await beginHeldInlineImage(f, controller, gate: gate)

            let sending = Task { await controller.sendModel?.send() }
            try #require(await composeEventually { controller.sendModel?.isBusy == true })
            controller.textView.setSelectedRange(NSRange(location: 6, length: 4))
            await gate.open()
            try #require(await composeEventually {
                if case .held = controller.sendModel?.state { return true } else { return false }
            })
            let revision = try await f.bridge.draft(id: controller.model.draftId).revision
            #expect(carriesTheInlineImage(revision), "\(String(describing: revision))")
            let body = revision?.bodySource ?? ""
            #expect(body.hasPrefix("Look: keep") && body.hasSuffix(" this"), "\(body)")
            #expect(await controller.sendModel?.undo() == true)
            _ = await sending.value
        }
    }

    /// A body out in an external editor would be overwritten by its
    /// read-back, so an image whose bytes arrive then fails its row
    /// rather than joining with no reference.
    @Test func anImageArrivingDuringAnExternalEditFailsItsRow() async throws {
        try await withComposeFixture { f in
            let opener = RecordingEditorOpener()
            let controller = try await f.makeWindow(
                externalEditor: ExternalEditor(root: f.bridge.externalEditRoot, opener: opener))
            try useMarkdown(controller)
            editCompose(controller, subject: "Picture", body: "Look: ")
            let gate = ComposeGate()
            try await beginHeldInlineImage(f, controller, gate: gate)

            controller.editInExternalEditor(nil)
            try #require(await composeEventually { controller.externalEdit != nil && opener.opened.count == 1 })
            await gate.open()
            try #require(await composeEventually {
                controller.publications.publications.contains { $0.isInline && $0.failure != nil }
            })
            #expect(controller.model.content?.attachments.isEmpty == true)
            #expect(!controller.textView.string.contains("cid:"))
        }
    }

    @Test func restoreRefusesAnOpenComposerAndSucceedsAfterItsReceiptAwareClose() async throws {
        try await withComposeFixture { f in
            let model = try #require(f.backups.model(source: f.bridge))
            model.backUpNow()
            try #require(await composeEventually { !model.isBusy })
            guard case .backup(let generation, .complete) = model.lastResult else {
                throw CoreFailure.internalError(detail: "synthetic backup did not complete")
            }
            let owner = f.makeOwner()
            owner.newMessage()
            try #require(await composeEventually { owner.windows.values.first?.model.content != nil })
            let controller = try #require(owner.windows.values.first)
            editCompose(controller, subject: "After backup", body: "Acknowledge before closing")
            model.selectedGenerationId = generation
            model.requestRestore()
            #expect(model.confirmation != nil && !f.backups.confirmRestore())
            #expect(!model.isBusy && model.archiveRevision == 0)
            #expect(await controller.closeAndWait())
            #expect(
                try await f.bridge.draft(id: controller.model.draftId).revision?.bodySource
                    == "Acknowledge before closing")
            #expect(f.backups.confirmRestore())
            try #require(await composeEventually { !model.isBusy && model.archiveRevision == 1 })
            #expect(
                try await f.bridge.drafts().isEmpty, "The explicit restore replaced the post-backup draft")
            #expect(await f.source.saves == 1, "No closed editor saved into the replacement archive")
        }
    }

    @Test func explicitAbandonReleasesRecoveryWithoutChangingTheSavedRevision() async throws {
        try await withComposeFixture { f in
            let owner = f.makeOwner()
            owner.newMessage()
            try #require(await composeEventually { owner.windows.values.first?.model.content != nil })
            let controller = try #require(owner.windows.values.first)
            editCompose(controller, subject: "Saved", body: "Last saved revision")
            controller.saveNow()
            try #require(
                await composeEventually {
                    controller.model.baseRevisionId != nil && !controller.model.isSaving
                })
            let saved = controller.model.baseRevisionId
            editCompose(controller, subject: "Unsaved", body: "Explicitly abandon only this edit")
            await f.source.failSave(.unavailable(reason: "synthetic read-only refusal"))
            #expect(!(await owner.closeForQuit()))
            #expect(f.backups.restoreBlockedReason != nil)
            #expect(await controller.closeWithoutSavingAndWait())
            #expect(owner.windows.isEmpty && f.backups.restoreBlockedReason == nil)
            let native = try #require(try await f.bridge.draft(id: controller.model.draftId).revision)
            #expect(native.revisionId == saved && native.bodySource == "Last saved revision")
            #expect(await f.source.saves == 2, "Explicit abandonment must not submit another write")
        }
    }

    @Test func explicitAbandonAwaitsABegunSaveAndDoesNotSaveLaterTyping() async throws {
        try await withComposeFixture { f in
            let owner = f.makeOwner()
            owner.newMessage()
            try #require(await composeEventually { owner.windows.values.first?.model.content != nil })
            let controller = try #require(owner.windows.values.first)
            let gate = ComposeGate()
            await f.source.holdAnswer(gate)
            editCompose(controller, subject: "Begun", body: "Already committed")
            controller.saveNow()
            try #require(await composeEventually { await f.source.acknowledged == 1 })
            editCompose(controller, subject: "Later", body: "Unacknowledged typing")
            let completion = ComposeCompletion()
            let close = Task {
                completion.started = true
                let result = await controller.closeWithoutSavingAndWait()
                completion.finished = true
                return result
            }
            try #require(await composeEventually { controller.isClosing })
            close.cancel()
            #expect(!completion.finished && f.backups.restoreBlockedReason != nil)
            await gate.open()
            #expect(await close.value)
            #expect(owner.windows.isEmpty && f.backups.restoreBlockedReason == nil)
            #expect(
                try await f.bridge.draft(id: controller.model.draftId).revision?.bodySource
                    == "Already committed")
            #expect(await f.source.saves == 1)
        }
    }

    @Test func currentWriteRefusalStillAllowsQueriesAndExplicitAbandonment() async throws {
        try await withComposeFixture { f in
            let controller = try await f.makeWindow(canWrite: { false })
            editCompose(controller, subject: "Unavailable", body: "Keep locally until an explicit decision")
            #expect(!(await controller.closeAndWait()))
            #expect(controller.model.isDirty && controller.textView.isEditable)
            #expect(controller.statusLabel.stringValue.contains("Archive writes are unavailable"))
            #expect(
                await f.source.saves == 0, "The UI guard refuses an unbegun write before reaching the service"
            )
            #expect(try await f.bridge.draft(id: controller.model.draftId).revision == nil)
            #expect(await controller.closeWithoutSavingAndWait())
        }
    }

    @Test func nativeAbandonPromptKeepsEditingByDefaultAndRequiresDestructiveConfirmation() async throws {
        try await withComposeFixture { f in
            let owner = f.makeOwner()
            owner.newMessage()
            try #require(await composeEventually { owner.windows.values.first?.model.content != nil })
            let controller = try #require(owner.windows.values.first)
            editCompose(controller, subject: "Decision", body: "Unsaved decision text")
            let parent = try #require(controller.window)
            let content = try #require(parent.contentView)
            let action = try #require(
                firstComposeView(
                    NSButton.self, in: content,
                    matching: {
                        $0.title == "Close Without Saving…"
                    }))
            action.performClick(nil)
            try #require(await composeEventually { parent.attachedSheet != nil })
            let firstSheet = try #require(parent.attachedSheet?.contentView)
            let keep = try #require(
                firstComposeView(
                    NSButton.self, in: firstSheet,
                    matching: {
                        $0.title == "Keep Editing"
                    }))
            #expect(!keep.hasDestructiveAction)
            #expect(parent.attachedSheet?.defaultButtonCell === keep.cell)
            controller.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
            keep.performClick(nil)
            try #require(await composeEventually { parent.attachedSheet == nil })
            #expect(owner.windows.count == 1 && controller.model.isDirty)
            #expect(controller.textView.string == "Unsaved decision text")
            action.performClick(nil)
            try #require(await composeEventually { parent.attachedSheet != nil })
            let secondSheet = try #require(parent.attachedSheet?.contentView)
            let abandon = try #require(
                firstComposeView(
                    NSButton.self, in: secondSheet,
                    matching: {
                        $0.title == "Close Without Saving"
                    }))
            #expect(abandon.hasDestructiveAction)
            abandon.performClick(nil)
            try #require(await composeEventually { owner.windows.isEmpty })
            #expect(f.backups.restoreBlockedReason == nil && parent.attachedSheet == nil)
            #expect(await f.source.saves == 0)
            #expect(try await f.bridge.draft(id: controller.model.draftId).revision == nil)
        }
    }

    @Test func normalCloseCancelsItsOwnAbandonPromptAndFlushesInstead() async throws {
        try await withComposeFixture { f in
            let controller = try await f.makeWindow()
            controller.showWindow(nil)
            editCompose(controller, subject: "Normal close", body: "Do not abandon this text")
            let parent = try #require(controller.window)
            let content = try #require(parent.contentView)
            let action = try #require(
                firstComposeView(
                    NSButton.self, in: content,
                    matching: {
                        $0.title == "Close Without Saving…"
                    }))
            action.performClick(nil)
            try #require(await composeEventually { parent.attachedSheet != nil })
            #expect(await controller.closeAndWait())
            #expect(parent.attachedSheet == nil)
            #expect(
                try await f.bridge.draft(id: controller.model.draftId).revision?.bodySource
                    == "Do not abandon this text")
            #expect(await f.source.saves == 1)
        }
    }

    @Test func explicitAbandonDoesNotSaveAnUnbegunEdit() async throws {
        try await withComposeFixture { f in
            let controller = try await f.makeWindow()
            editCompose(controller, subject: "Never saved", body: "Abandon this edit")
            #expect(await controller.closeWithoutSavingAndWait())
            #expect(await f.source.saves == 0)
            #expect(try await f.bridge.draft(id: controller.model.draftId).revision == nil)
        }
    }

    @Test func failedQuitShowsAWindowWhoseCreateFinishedDuringQuit() async throws {
        try await withComposeFixture { f in
            let gate = ComposeGate()
            await f.source.holdCreate(gate)
            await f.source.failSave(.unavailable(reason: "synthetic late-window refusal"))
            let owner = f.makeOwner()
            owner.newMessage()
            try #require(await composeEventually { await f.source.creates == 1 })
            let completion = ComposeCompletion()
            let quit = Task {
                completion.started = true
                return await owner.closeForQuit()
            }
            try #require(await composeEventually { completion.started })
            await gate.open()
            #expect(!(await quit.value))
            let controller = try #require(owner.windows.values.first)
            #expect(controller.window?.isVisible == true && controller.textView.isEditable)
            #expect(controller.statusLabel.stringValue.contains("synthetic late-window refusal"))
            #expect(f.backups.restoreBlockedReason != nil)
        }
    }

    @Test func blurFlushesTheDisplayedTextThroughTheNativeCore() async throws {
        try await withComposeFixture { f in
            let controller = try await f.makeWindow()
            editCompose(controller, subject: "Blur", body: "Saved on blur")
            controller.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
            try #require(
                await composeEventually {
                    !controller.model.isDirty && !controller.model.isSaving
                        && controller.model.baseRevisionId != nil
                        && controller.statusLabel.stringValue == "Saved"
                })
            #expect(controller.statusLabel.stringValue == "Saved")
            #expect(
                try await f.bridge.draft(id: controller.model.draftId).revision?.bodySource == "Saved on blur"
            )
        }
    }
}

@MainActor
private func attachmentFile(_ name: String, _ text: String) throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        "sb-attach-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let file = directory.appendingPathComponent(name)
    try Data(text.utf8).write(to: file)
    return file
}

@MainActor
private func storedAttachmentNames(_ f: ComposeFixture, _ draftId: String) async throws -> [String] {
    try await f.bridge.draft(id: draftId).revision?.attachments.map(\.filename) ?? []
}

/// Switch the window's body to Markdown through its format control,
/// as a click would, so it takes inline images.
@MainActor
private func useMarkdown(_ controller: ComposeWindowController) throws {
    let content = try #require(controller.window?.contentView)
    let format = try #require(firstComposeView(NSSegmentedControl.self, in: content))
    format.selectedSegment = 1
    let action = try #require(format.action)
    try #require(NSApp.sendAction(action, to: format.target, from: format))
    try #require(controller.textView.mode == .markdown && controller.textView.isEditable)
}

/// Insert an image whose native publication is held at `gate` after
/// its object is durable; returns once that command has begun.
@MainActor
private func beginHeldInlineImage(
    _ f: ComposeFixture, _ controller: ComposeWindowController, gate: ComposeGate
) async throws {
    await f.source.holdPublish(gate)
    try #require(controller.attachmentControls.insertImages([try attachmentFile("late.png", "png")]))
    try #require(await composeEventually { await f.source.publishes == 1 })
}

/// Records the files an external edit asks to open; nothing edits them.
@MainActor
private final class RecordingEditorOpener: ExternalEditorOpening {
    var opened: [URL] = []
    func applicationName(for file: URL) -> String? { "Test Editor" }
    func open(_ file: URL) async throws { opened.append(file) }
}

/// A revision carries the one inline image and the body its reference.
private func carriesTheInlineImage(_ revision: DraftRevision?) -> Bool {
    guard let revision, revision.attachments.count == 1,
        let contentId = revision.attachments[0].contentId
    else { return false }
    return revision.bodySource.contains("](cid:\(contentId))")
}

@MainActor
private final class WritesSwitch { var allowed = true }

/// The native attachment controls (spec/08 "Attachments", M1.9c2cc).
@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor
struct ComposeAttachmentWindowTests {
    @Test func anAttachedFileGetsARowAndItsSaveStoresIt() async throws {
        try await withComposeFixture { f in
            let controller = try await f.makeWindow()
            #expect(controller.attachmentControls.attachButton.isEnabled)
            #expect(controller.attachmentControls.attach([try attachmentFile("notes.txt", "hello")]))
            try #require(await composeEventually { controller.model.content?.attachments.count == 1 })
            #expect(controller.attachmentControls.list.views.count == 1)
            #expect(controller.attachmentControls.list.isHidden == false)
            #expect(await controller.saveAndWait())
            #expect(try await storedAttachmentNames(f, controller.model.draftId) == ["notes.txt"])
        }
    }

    @Test func removalAndAttachUndoAndRedoOnTheWindowStack() async throws {
        try await withComposeFixture { f in
            let controller = try await f.makeWindow()
            let undo = try #require(controller.window?.undoManager)
            controller.attachmentControls.attach([try attachmentFile("a.txt", "a")])
            try #require(await composeEventually { controller.model.content?.attachments.count == 1 })
            #expect(undo.undoActionName == "Attach File")
            undo.undo()
            #expect(controller.model.content?.attachments.isEmpty == true)
            undo.redo()
            #expect(controller.model.content?.attachments.count == 1)
            #expect(await controller.saveAndWait())

            controller.attachmentControls.remove(at: 0)
            #expect(controller.model.content?.attachments.isEmpty == true)
            #expect(undo.undoActionName == "Remove Attachment")
            undo.undo()
            let restored = try #require(controller.model.content?.attachments.first)
            // The save spent the handle; it comes back as its stored reference.
            guard case .retained(let reference) = restored else {
                Issue.record("expected the stored reference, got \(restored)")
                return
            }
            #expect(reference.filename == "a.txt")
            undo.redo()
            #expect(controller.model.content?.attachments.isEmpty == true)
            undo.undo()
            #expect(await controller.saveAndWait())
            #expect(try await storedAttachmentNames(f, controller.model.draftId) == ["a.txt"])
        }
    }

    @Test func undoAndRedoAnAttachmentAfterSave() async throws {
        try await withComposeFixture { f in
            let controller = try await f.makeWindow()
            let undo = try #require(controller.window?.undoManager)
            controller.attachmentControls.attach([try attachmentFile("saved.txt", "saved")])
            try #require(await composeEventually { controller.model.content?.attachments.count == 1 })
            try #require(await controller.saveAndWait())
            undo.undo()
            #expect(controller.model.content?.attachments.isEmpty == true)
            undo.redo()
            #expect(controller.model.content?.attachments.count == 1)
            undo.undo()
            try #require(await controller.saveAndWait())
            #expect(try await storedAttachmentNames(f, controller.model.draftId).isEmpty)
        }
    }

    @Test func anUndoWhoseAttachmentMovedDoesNothing() async throws {
        try await withComposeFixture { f in
            let controller = try await f.makeWindow()
            let undo = try #require(controller.window?.undoManager)
            controller.attachmentControls.attach([try attachmentFile("first.txt", "1")])
            try #require(await composeEventually { controller.model.content?.attachments.count == 1 })
            undo.removeAllActions()
            controller.attachmentControls.attach([try attachmentFile("second.txt", "2")])
            try #require(await composeEventually { controller.model.content?.attachments.count == 2 })
            // Removing the first attachment outside the undo stack moves the second.
            _ = controller.model.removeAttachment(at: 0)
            undo.undo()
            let names = controller.model.content?.attachments.map(ComposeAttachmentControls.filename(of:))
            #expect(names == ["second.txt"])
        }
    }

    @Test func aDroppedFileAttachesInsteadOfInsertingItsPath() async throws {
        try await withComposeFixture { f in
            let controller = try await f.makeWindow()
            editCompose(controller, subject: "S", body: "Body")
            let file = try attachmentFile("dropped.txt", "dropped")
            let handler = try #require(controller.textView.fileDropHandler)
            #expect(handler([file]))
            try #require(await composeEventually { controller.model.content?.attachments.count == 1 })
            #expect(controller.textView.string == "Body")

            let pasteboard = NSPasteboard(name: NSPasteboard.Name("sb-test-\(UUID().uuidString)"))
            defer { pasteboard.releaseGlobally() }
            pasteboard.clearContents()
            pasteboard.writeObjects([file as NSURL])
            #expect(ComposeAttachmentControls.fileURLs(on: pasteboard) == [file])
            pasteboard.clearContents()
            pasteboard.setString("/not/a/file/url", forType: .string)
            #expect(ComposeAttachmentControls.fileURLs(on: pasteboard).isEmpty)
        }
    }

    @Test func aFailedPublicationStaysUntilDismissed() async throws {
        try await withComposeFixture { f in
            let controller = try await f.makeWindow()
            let folder = try attachmentFile("x.txt", "x").deletingLastPathComponent()
            #expect(controller.attachmentControls.attach([folder]))
            try #require(
                await composeEventually { controller.publications.publications.first?.failure != nil })
            // The window re-renders on a later main-actor turn.
            let failureLabel = {
                firstComposeView(NSTextField.self, in: controller.attachmentControls.list) {
                    $0.stringValue.hasPrefix("Couldn't attach")
                }
            }
            try #require(await composeEventually { failureLabel() != nil })
            let label = try #require(failureLabel())
            #expect(label.stringValue.contains(folder.lastPathComponent))
            let dismiss = try #require(
                firstComposeView(NSButton.self, in: controller.attachmentControls.list) {
                    $0.title == "Dismiss"
                })
            dismiss.performClick(nil)
            #expect(controller.publications.publications.isEmpty)
            #expect(controller.attachmentControls.list.isHidden)
            #expect(controller.model.content?.attachments.isEmpty == true)
        }
    }

    @Test func attachingIsRefusedWhileWritesAreUnavailable() async throws {
        try await withComposeFixture { f in
            let writes = WritesSwitch()
            let controller = try await f.makeWindow(canWrite: { writes.allowed })
            writes.allowed = false
            controller.attachmentControls.render()
            #expect(!controller.attachmentControls.attachButton.isEnabled)
            #expect(!controller.attachmentControls.attach([try attachmentFile("no.txt", "no")]))
            #expect(await f.source.publishes == 0)
            writes.allowed = true
        }
    }

    @Test func cancellingTheAttachSheetEnablesAttachAgain() async throws {
        try await withComposeFixture { f in
            let controller = try await f.makeSavedWindow(subject: "S", body: "B")
            let window = try #require(controller.window)
            controller.attachmentControls.chooseFiles()
            try #require(await composeEventually { window.attachedSheet != nil })
            // A render while the sheet is open (a publication landing)
            // disables Attach…; cancelling must enable it again.
            controller.attachmentControls.render()
            #expect(!controller.attachmentControls.attachButton.isEnabled)
            let sheet = try #require(window.attachedSheet)
            window.endSheet(sheet, returnCode: .cancel)
            let enabled = await composeEventually {
                window.attachedSheet == nil && controller.attachmentControls.attachButton.isEnabled
            }
            #expect(enabled)
        }
    }

    @Test func closeSavesAFileWhosePublicationHadBegun() async throws {
        try await withComposeFixture { f in
            let controller = try await f.makeSavedWindow(subject: "S", body: "B")
            let gate = ComposeGate()
            await f.source.holdPublish(gate)
            controller.attachmentControls.attach([try attachmentFile("late.txt", "late")])
            try #require(await composeEventually { await f.source.publishes == 1 })
            let close = Task { await controller.closeAndWait() }
            try #require(await composeEventually { controller.isClosing })
            #expect(!controller.attachmentControls.attachButton.isEnabled)
            await gate.open()
            #expect(await close.value)
            #expect(try await storedAttachmentNames(f, controller.model.draftId) == ["late.txt"])
        }
    }

    /// Close freezes the editor before it settles publications; an
    /// image admitted while the body was editable still joins the
    /// final save with its reference, whenever its bytes arrive.
    @Test func closeSavesAnInlineImageThatFinishesWhileClosing() async throws {
        try await withComposeFixture { f in
            let controller = try await f.makeWindow()
            try useMarkdown(controller)
            editCompose(controller, subject: "Picture", body: "Look: ")
            let gate = ComposeGate()
            try await beginHeldInlineImage(f, controller, gate: gate)
            let close = Task { await controller.closeAndWait() }
            try #require(await composeEventually { controller.isClosing })
            #expect(!controller.textView.isEditable)
            await gate.open()
            #expect(await close.value)
            let revision = try await f.bridge.draft(id: controller.model.draftId).revision
            #expect(carriesTheInlineImage(revision), "\(String(describing: revision))")
        }
    }

    @Test func closeWithoutSavingDropsABegunPublicationUnreferenced() async throws {
        try await withComposeFixture { f in
            let controller = try await f.makeSavedWindow(subject: "S", body: "B")
            let gate = ComposeGate()
            await f.source.holdPublish(gate)
            controller.attachmentControls.attach([try attachmentFile("unwanted.txt", "u")])
            try #require(await composeEventually { await f.source.publishes == 1 })
            let close = Task { await controller.closeWithoutSavingAndWait() }
            try #require(await composeEventually { controller.isClosing })
            await gate.open()
            #expect(await close.value)
            #expect(controller.model.content?.attachments.isEmpty != false)
            #expect(try await storedAttachmentNames(f, controller.model.draftId).isEmpty)
        }
    }
}

/// Keep Both (spec/08 "Saving", M1.9c2cd).
@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor
struct ComposeKeepBothTests {
    private static let winner = DraftContent(
        identityId: nil, format: .plain, plainFlowed: true, subject: "Winner",
        to: [], cc: [], bcc: [], bodySource: "Other window's revision", attachments: [])

    /// A window whose save met another window's newer revision.
    private func conflicted(
        _ f: ComposeFixture, owner: ComposeWindows, canWrite: @escaping @MainActor () -> Bool = { true },
        attach: String? = nil
    ) async throws -> ComposeWindowController {
        let created = try await f.bridge.createDraft(idempotencyKey: UUID().uuidString, source: .new)
        let controller = try await f.makeWindow(
            id: created.draftId, canWrite: canWrite,
            openCopy: { try await owner.openCopy(source: $0, content: $1, createKey: $2, saveKey: $3) })
        if let attach {
            controller.attachmentControls.attach([try attachmentFile(attach, "bytes")])
            try #require(await composeEventually { controller.model.content?.attachments.count == 1 })
            #expect(await controller.saveAndWait())
        }
        let base = controller.model.baseRevisionId
        _ = try await f.bridge.saveDraft(
            idempotencyKey: UUID().uuidString, draftId: created.draftId, baseRevisionId: base,
            content: Self.winner)
        editCompose(controller, subject: "Mine", body: "Keep this text")
        #expect(!(await controller.saveAndWait()))
        try #require(controller.model.conflict != nil)
        return controller
    }

    @Test func keepBothSavesTheTextAsANewDraftAndClosesThisWindow() async throws {
        try await withComposeFixture { f in
            let owner = f.makeOwner()
            let controller = try await conflicted(f, owner: owner)
            #expect(!controller.keepBothButton.isHidden && controller.keepBothButton.isEnabled)
            controller.keepBoth()
            try #require(await composeEventually { owner.windows.count == 1 })
            #expect(await controller.closeAndWait())
            let copyId = try #require(owner.windows.keys.first)
            #expect(copyId != controller.model.draftId)
            let copy = try #require(try await f.bridge.draft(id: copyId).revision)
            #expect(copy.subject == "Mine" && copy.bodySource == "Keep this text")
            let original = try await f.bridge.draft(id: controller.model.draftId).revision
            #expect(original?.bodySource == Self.winner.bodySource)
        }
    }

    @Test func keepBothCopiesAStoredAttachmentFromTheOriginalDraft() async throws {
        try await withComposeFixture { f in
            let owner = f.makeOwner()
            let controller = try await conflicted(f, owner: owner, attach: "kept.txt")
            controller.keepBoth()
            try #require(await composeEventually { owner.windows.count == 1 })
            let copyId = try #require(owner.windows.keys.first)
            #expect(try await storedAttachmentNames(f, copyId) == ["kept.txt"])
            #expect(try await storedAttachmentNames(f, controller.model.draftId).isEmpty)
        }
    }

    /// An address typed in the quiet period, not yet a token, is part
    /// of the window's content: the copy takes it as Save would.
    @Test func keepBothCopiesAnAddressNotYetCommittedAsAToken() async throws {
        try await withComposeFixture { f in
            let owner = f.makeOwner()
            let controller = try await conflicted(f, owner: owner)
            try editRecipient(controller.toRecipients, in: controller, text: "late@example.test")
            controller.keepBoth()
            try #require(await composeEventually { owner.windows.count == 1 })
            let copyId = try #require(owner.windows.keys.first)
            let copy = try #require(try await f.bridge.draft(id: copyId).revision)
            #expect(copy.to.map(\.address) == ["late@example.test"])
            #expect(copy.bodySource == "Keep this text")
        }
    }

    /// An address that doesn't parse refuses Keep Both rather than
    /// leaving it out of the copy; the text stays for correction.
    @Test func keepBothRefusesAnInvalidAddressAndKeepsTheWindow() async throws {
        try await withComposeFixture { f in
            let owner = f.makeOwner()
            let controller = try await conflicted(f, owner: owner)
            try editRecipient(controller.toRecipients, in: controller, text: "valid@example.test,broken")
            controller.keepBoth()
            try #require(await composeEventually { controller.keepBothFailure != nil })
            try #require(await composeEventually { controller.keepingBoth == nil })
            #expect(owner.windows.isEmpty)
            #expect(await f.source.createdIds.isEmpty)
            #expect(controller.toRecipients.problem != nil)
            #expect(controller.textView.isEditable && controller.textView.string == "Keep this text")
        }
    }

    /// Keep Both freezes the editor before it settles publications; an
    /// image admitted earlier joins the copy with its reference.
    @Test func keepBothCopiesAnInlineImageThatFinishesWhileItSettles() async throws {
        try await withComposeFixture { f in
            let owner = f.makeOwner()
            let controller = try await conflicted(f, owner: owner)
            try useMarkdown(controller)
            let gate = ComposeGate()
            try await beginHeldInlineImage(f, controller, gate: gate)
            controller.keepBoth()
            try #require(await composeEventually { controller.keepingBoth != nil })
            #expect(!controller.textView.isEditable)
            await gate.open()
            try #require(await composeEventually { owner.windows.count == 1 })
            let copyId = try #require(owner.windows.keys.first)
            let copy = try await f.bridge.draft(id: copyId).revision
            #expect(carriesTheInlineImage(copy), "\(String(describing: copy))")
        }
    }

    /// A close asked for while Keep Both settles doesn't keep the image's
    /// reference out of the copy.
    @Test func keepBothCopiesTheInlineImageWhenCloseComesMeanwhile() async throws {
        try await withComposeFixture { f in
            let owner = f.makeOwner()
            let controller = try await conflicted(f, owner: owner)
            try useMarkdown(controller)
            let gate = ComposeGate()
            try await beginHeldInlineImage(f, controller, gate: gate)
            controller.keepBoth()
            try #require(await composeEventually { controller.keepingBoth != nil })
            let close = Task { await controller.closeAndWait() }
            try #require(await composeEventually { controller.isClosing })
            await gate.open()
            try #require(await composeEventually { owner.windows.count == 1 })
            let copyId = try #require(owner.windows.keys.first)
            let copy = try await f.bridge.draft(id: copyId).revision
            #expect(carriesTheInlineImage(copy), "\(String(describing: copy))")
            _ = await close.value
        }
    }

    @Test func anInterruptedKeepBothRetriesOnlyItsOwnCopy() async throws {
        try await withComposeFixture { f in
            let owner = f.makeOwner()
            let controller = try await conflicted(f, owner: owner)
            await f.source.failSave(.unavailable(reason: "The answer was lost."))
            controller.keepBoth()
            try #require(await composeEventually { controller.keepBothFailure != nil })
            try #require(await composeEventually { controller.keepingBoth == nil })
            #expect(owner.windows.isEmpty)
            #expect(!controller.textView.isEditable)
            #expect(controller.statusLabel.stringValue.contains("didn't finish"))
            await f.source.failSave(nil)
            controller.keepBoth()
            try #require(await composeEventually { owner.windows.count == 1 })
            let ids = await f.source.createdIds
            #expect(ids.count == 2 && Set(ids).count == 1)
        }
    }

    @Test func keepBothIsRefusedWhileWritesAreUnavailable() async throws {
        try await withComposeFixture { f in
            let owner = f.makeOwner()
            let writes = WritesSwitch()
            let controller = try await conflicted(f, owner: owner, canWrite: { writes.allowed })
            writes.allowed = false
            controller.keepBoth()
            #expect(controller.keepingBoth == nil)
            #expect(await f.source.createdIds.isEmpty)
            writes.allowed = true
        }
    }
}

@MainActor
private final class ChangeCount { var value = 0 }

@MainActor
private final class RestoredWindows { var results: [(window: NSWindow?, refused: Bool)] = [] }

private actor ListedDrafts: DraftListSource {
    private var rows: [DraftSummary]
    private var failure: CoreFailure?
    init(_ ids: [String]) { rows = Self.rows(ids) }
    func list(_ ids: [String]) { rows = Self.rows(ids) }
    private static func rows(_ ids: [String]) -> [DraftSummary] {
        ids.map {
            DraftSummary(
                draftId: $0, state: .editing, accountId: nil, identityId: nil, subject: "Subject \($0)",
                to: [], cc: [], bcc: [], updatedAtMs: 0, attempt: nil)
        }
    }
    func fail(_ failure: CoreFailure?) { self.failure = failure }
    func drafts() async throws -> [DraftSummary] {
        if let failure { throw failure }
        return rows
    }
}

/// Opening stored drafts and restoring compose windows (spec/08
/// "Drafts (local)" and "Windows", M1.9c2d).
@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor
struct ComposeDraftsNavigationTests {
    @Test func openingADraftTwiceKeepsOneWindowAndReportsEachChange() async throws {
        try await withComposeFixture { f in
            let owner = f.makeOwner()
            let changes = ChangeCount()
            owner.onWindowsChanged = { changes.value += 1 }
            let id = try await f.bridge.createDraft(idempotencyKey: UUID().uuidString, source: .new).draftId
            owner.open(draftId: id)
            owner.open(draftId: id)
            try #require(await composeEventually { owner.windows[id]?.model.content != nil })
            owner.open(draftId: id)
            #expect(owner.windows.count == 1)
            #expect(changes.value == 1)
            #expect(f.errors.isEmpty)

            let controller = try #require(owner.windows[id])
            #expect(await controller.closeAndWait())
            #expect(owner.windows.isEmpty)
            #expect(changes.value == 2)
            #expect(f.backups.restoreBlockedReason == nil)
        }
    }

    @Test func openingADiscardedDraftOpensNothingReportsItAndReloadsTheList() async throws {
        try await withComposeFixture { f in
            let owner = f.makeOwner()
            let changes = ChangeCount()
            owner.onWindowsChanged = { changes.value += 1 }
            let id = try await f.bridge.createDraft(idempotencyKey: UUID().uuidString, source: .new).draftId
            _ = try await f.bridge.discardDraft(idempotencyKey: UUID().uuidString, draftId: id)
            owner.open(draftId: id)
            try #require(await composeEventually { changes.value == 1 })
            #expect(owner.windows.isEmpty)
            #expect(f.errors.count == 1)
            #expect(f.backups.restoreBlockedReason == nil)
        }
    }

    @Test func restoringReturnsTheDraftsOneWindowAndAGoneDraftQuietlyNothing() async throws {
        try await withComposeFixture { f in
            let owner = f.makeOwner()
            let id = try await f.bridge.createDraft(idempotencyKey: UUID().uuidString, source: .new).draftId
            let window = try #require(await owner.restore(draftId: id))
            #expect(window === owner.windows[id]?.window)
            #expect(await owner.restore(draftId: id) === window)
            #expect(owner.windows.count == 1)
            #expect(await owner.restore(draftId: "missing-draft") == nil)
            #expect(owner.windows.count == 1)
            #expect(f.errors.isEmpty)
        }
    }

    @Test func restorationWaitsForTheComposeOwnerAndRefusesAMissingId() async throws {
        try await withComposeFixture { f in
            let owner = f.makeOwner()
            let id = try await f.bridge.createDraft(idempotencyKey: UUID().uuidString, source: .new).draftId
            let restorer = ComposeRestorer()
            let restored = RestoredWindows()
            restorer.restore(draftId: nil) { restored.results.append(($0, $1 != nil)) }
            #expect(restored.results.count == 1 && restored.results[0].refused)
            restorer.restore(draftId: id) { restored.results.append(($0, $1 != nil)) }
            #expect(restored.results.count == 1)
            restorer.attach(owner)
            try #require(await composeEventually { restored.results.count == 2 })
            #expect(!restored.results[1].refused)
            #expect(restored.results[1].window === owner.windows[id]?.window)
        }
    }

    @Test func aComposeWindowEncodesOnlyItsDraftIdForRestoration() async throws {
        try await withComposeFixture { f in
            let controller = try await f.makeWindow()
            let window = try #require(controller.window)
            #expect(window.identifier == ComposeRestoration.windowIdentifier)
            #expect(window.isRestorable)
            let restoration = window.restorationClass.map(ObjectIdentifier.init)
            #expect(restoration == ObjectIdentifier(ComposeRestoration.self))
            let coder = NSKeyedArchiver(requiringSecureCoding: true)
            controller.window(window, willEncodeRestorableState: coder)
            coder.finishEncoding()
            let decoder = try NSKeyedUnarchiver(forReadingFrom: coder.encodedData)
            decoder.requiresSecureCoding = true
            #expect(ComposeRestoration.draftId(from: decoder) == controller.model.draftId)
        }
    }

    @Test func noStoredDraftOpensOnceQuitHasBegun() async throws {
        try await withComposeFixture { f in
            let owner = f.makeOwner()
            let id = try await f.bridge.createDraft(idempotencyKey: UUID().uuidString, source: .new).draftId
            #expect(await owner.closeForQuit())
            owner.open(draftId: id)
            #expect(await owner.restore(draftId: id) == nil)
            #expect(owner.windows.isEmpty)
            #expect(f.errors.isEmpty)
        }
    }

    @Test func theDraftsListOpensTheChosenRowOnReturnAndNothingOnceRetired() async throws {
        let list = DraftsListViewController(model: DraftListModel(source: ListedDrafts(["d1", "d2"])))
        _ = list.view
        let opened = OpenedRows()
        list.onOpen = { opened.ids.append($0) }
        list.reload()
        try #require(await composeEventually { list.tableView.numberOfRows == 2 })
        list.tableView.selectRowIndexes([1], byExtendingSelection: false)
        list.openChosen()
        let enter = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false,
                keyCode: 36))
        list.tableView.keyDown(with: enter)
        #expect(opened.ids == ["d2", "d2"])

        list.retire()
        #expect(list.tableView.numberOfRows == 0)
        list.openChosen()
        list.reload()
        await list.waitForRetirement()
        #expect(list.tableView.numberOfRows == 0)
        #expect(opened.ids == ["d2", "d2"])
    }

    /// A save moves a draft to the top; Return must still open the draft
    /// that was chosen, not the one now in its row.
    @Test func theChosenDraftStaysChosenWhenTheOrderChanges() async throws {
        let source = ListedDrafts(["d1", "d2", "d3"])
        let list = DraftsListViewController(model: DraftListModel(source: source))
        _ = list.view
        let opened = OpenedRows()
        list.onOpen = { opened.ids.append($0) }
        list.reload()
        try #require(await composeEventually { list.tableView.numberOfRows == 3 })
        list.tableView.selectRowIndexes([1], byExtendingSelection: false)

        await source.list(["d3", "d1", "d2"])
        list.reload()
        try #require(await composeEventually { list.model.rows.first?.id == "d3" })
        try #require(await composeEventually { list.tableView.selectedRow == 2 })
        list.openChosen()
        #expect(opened.ids == ["d2"])

        await source.list(["d3", "d1"])
        list.reload()
        try #require(await composeEventually { list.tableView.numberOfRows == 2 })
        #expect(list.tableView.selectedRow == -1)
        list.openChosen()
        #expect(opened.ids == ["d2"])
    }

    @Test func deleteAsksAndChoosesTheNextDraft() async throws {
        let source = ListedDrafts(["d1", "d2", "d3"])
        let list = DraftsListViewController(model: DraftListModel(source: source))
        _ = list.view
        let deleted = OpenedRows()
        list.onDelete = { deleted.ids.append($0) }
        let question = DeleteQuestion()
        list.confirmDelete = {
            question.asked.append($0.id)
            return question.answer
        }
        list.reload()
        try #require(await composeEventually { list.tableView.numberOfRows == 3 })
        list.tableView.selectRowIndexes([1], byExtendingSelection: false)
        let key = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                context: nil, characters: "\u{7F}", charactersIgnoringModifiers: "\u{7F}",
                isARepeat: false, keyCode: 51))
        list.tableView.keyDown(with: key)
        try #require(await composeEventually { question.asked == ["d2"] })
        try await Task.sleep(for: .milliseconds(50))
        #expect(deleted.ids.isEmpty)

        question.answer = true
        list.tableView.keyDown(with: key)
        try #require(await composeEventually { deleted.ids == ["d2"] })
        await source.list(["d1", "d3"])
        list.reload()
        try #require(await composeEventually { list.tableView.numberOfRows == 2 })
        #expect(list.tableView.selectedRow == 1, "d3 is chosen next")
    }

    /// The window's content reaches under the toolbar, which must not
    /// cover the error and its Retry button.
    @Test func theErrorSitsBelowTheToolbar() async throws {
        let source = ListedDrafts(["d1"])
        await source.fail(.unavailable(reason: "offline"))
        let list = DraftsListViewController(model: DraftListModel(source: source))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 400),
            styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.toolbar = NSToolbar(identifier: "test")
        window.contentViewController = list
        window.setContentSize(NSSize(width: 400, height: 400))
        list.reload()
        try #require(await composeEventually { !list.errorLabel.isHiddenOrHasHiddenAncestor })
        list.view.layoutSubtreeIfNeeded()
        let error = list.errorLabel.convert(list.errorLabel.bounds, to: nil)
        #expect(window.contentLayoutRect.height < 400, "a toolbar covers the top")
        #expect(error.maxY <= window.contentLayoutRect.maxY)

        await source.fail(nil)
        list.reload()
        try #require(await composeEventually { list.errorLabel.isHiddenOrHasHiddenAncestor })
        window.close()
    }

    /// ⌘N and ⌘W leave nothing behind; a word does.
    @Test func aNewMessageWithNothingInItLeavesNoDraft() async throws {
        try await withComposeFixture { f in
            let owner = f.makeOwner()
            owner.newMessage()
            try #require(await composeEventually { owner.windows.values.first?.textView.isEditable == true })
            let empty = try #require(owner.windows.values.first)
            #expect(await empty.closeAndWait())
            #expect(try await f.bridge.drafts().isEmpty)

            owner.newMessage()
            try #require(await composeEventually { owner.windows.values.first?.textView.isEditable == true })
            let written = try #require(owner.windows.values.first)
            editCompose(written, subject: "", body: "x")
            #expect(await written.closeAndWait())
            #expect(try await f.bridge.drafts().map(\.draftId) == [written.model.draftId])

            owner.open(draftId: written.model.draftId)
            try #require(await composeEventually { !owner.windows.isEmpty })
            owner.delete(draftId: written.model.draftId)
            try #require(await composeEventually { owner.windows.isEmpty })
            // A double-click on the row that is going away opens nothing.
            owner.open(draftId: written.model.draftId)
            try #require(await composeEventually { (try? await f.bridge.drafts().isEmpty) == true })
            #expect(owner.windows.isEmpty)

            // One that was never saved is deleted once, not twice.
            owner.newMessage()
            try #require(await composeEventually { owner.windows.values.first?.textView.isEditable == true })
            owner.delete(draftId: try #require(owner.windows.keys.first))
            try #require(await composeEventually { owner.windows.isEmpty })
            try #require(await composeEventually { (try? await f.bridge.drafts().isEmpty) == true })
            #expect(f.errors.isEmpty)
        }
    }

    @Test func aDoubleClickOnNoRowOpensNothing() async throws {
        let list = DraftsListViewController(model: DraftListModel(source: ListedDrafts(["d1", "d2"])))
        _ = list.view
        let opened = OpenedRows()
        list.onOpen = { opened.ids.append($0) }
        list.reload()
        try #require(await composeEventually { list.tableView.numberOfRows == 2 })
        list.tableView.selectRowIndexes([1], byExtendingSelection: false)

        // No click event: `clickedRow` is -1, as for a double-click
        // below the last row.
        #expect(list.tableView.clickedRow == -1)
        list.tableView.sendAction(list.tableView.doubleAction, to: list.tableView.target)
        #expect(opened.ids.isEmpty)
    }

    @Test func aFailedDraftsLoadShowsTheErrorAndRetryReloads() async throws {
        let source = ListedDrafts(["d1"])
        await source.fail(.unavailable(reason: "offline"))
        let list = DraftsListViewController(model: DraftListModel(source: source))
        _ = list.view
        list.reload()
        try #require(await composeEventually { !list.errorLabel.isHiddenOrHasHiddenAncestor })
        #expect(list.errorLabel.stringValue.hasPrefix("Couldn't load drafts"))
        #expect(list.tableView.numberOfRows == 0)

        await source.fail(nil)
        list.retryButton.performClick(nil)
        try #require(await composeEventually { list.tableView.numberOfRows == 1 })
        #expect(list.errorLabel.isHiddenOrHasHiddenAncestor)
    }
}

@MainActor
private final class OpenedRows { var ids: [String] = [] }

@MainActor
private final class DeleteQuestion {
    var answer = false
    var asked: [String] = []
}
