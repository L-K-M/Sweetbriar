import AppKit
import Testing
import WebKit
import SweetbriarBridge
@testable import Sweetbriar

final class PresentationSource: ReaderSource, @unchecked Sendable {
    let directory: URL
    var message: ReaderMessage
    let plainOnly: Bool
    var remoteContentBlocked: UInt32 = 3
    var failedSender: String?
    var openAttachmentHandler: (@MainActor () async -> Void)?
    /// Test hooks for the metadata writes; a handler may update `message`.
    var addTagHandler: (@MainActor (String) async throws -> Void)?
    var setNoteHandler: (@MainActor (String) async throws -> Void)?

    init(plainOnly: Bool = false) throws {
        self.plainOnly = plainOnly
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("<p>Sender body</p>".utf8).write(to: directory.appendingPathComponent("body.html"))
        try Data("Plain fallback body".utf8).write(to: directory.appendingPathComponent("body.txt"))
        try Data("Raw source bytes".utf8).write(to: directory.appendingPathComponent("source.txt"))
        try Data("attachment".utf8).write(to: directory.appendingPathComponent("attachment.txt"))
        try Data(#"{"v":1,"resources":[],"links":[{"href":"https://example.test/safe","warnings":[]},{"href":"https://user@127.0.0.1/warn","warnings":["text_domain","raw_ip","user_info"]}],"attachments":[{"part_id":"1.2","display_name":"hello.txt","media_type":"text/plain","bytes":10},{"part_id":"1.3","display_name":"broken.pdf","media_type":"application/pdf","bytes":null}]}"#.utf8).write(to: directory.appendingPathComponent("manifest.json"))
        message = ReaderMessage(
            messageId: 7,
            headers: .init(from: [.init(name: "Sender", address: "sender@example.test")],
                           to: [.init(name: nil, address: "to@example.test")], cc: [], date: 1_792_238_400_000,
                           subject: "Reader", messageId: nil),
            accountId: "selected-account", accountDisplayName: "Selected Archive", occurrences: [],
            threadId: nil, tags: [.init(tagId: "tag", name: "Keep", colorSrgb: nil)],
            note: "A read-only note", bodyAvailability: .acquired
        )
    }

    func messageForOccurrence(occurrenceId: Int64) async throws -> Int64 { 7 }
    func getMessage(messageId: Int64) async throws -> ReaderMessage { message }
    func openBody(messageID: Int64, preferred: BodyKind) async throws -> BodyLease {
        let kind: BodyKind = plainOnly && preferred == .sanitizedHtml ? .plainText : preferred
        let file = kind == .source ? "source.txt" : (kind == .plainText ? "body.txt" : "body.html")
        return BodyLease(leaseId: "presentation", kind: kind, filePath: directory.appendingPathComponent(file).path,
                         byteLength: 0, remoteContentBlocked: remoteContentBlocked,
                         failedSender: failedSender, warnings: [],
                         manifestPath: kind == .source ? nil : directory.appendingPathComponent("manifest.json").path)
    }
    func openAttachment(messageID: Int64, partID: String) async throws -> AttachmentLease {
        await openAttachmentHandler?()
        return AttachmentLease(leaseId: "attachment", filePath: directory.appendingPathComponent("attachment.txt").path,
                        byteLength: 10, partId: partID, displayName: "hello.txt", mediaType: "text/plain")
    }
    func releaseLease(_ leaseID: String) {}

    func addTag(idempotencyKey: String, selection: MessageSelection, tag: String) async throws -> Receipt {
        try await addTagHandler?(tag)
        return Receipt(command: "add_tag", resultJson: "{}", createdAtMs: 0)
    }

    func removeTag(idempotencyKey: String, selection: MessageSelection, tag: String) async throws -> Receipt {
        Receipt(command: "remove_tag", resultJson: "{}", createdAtMs: 0)
    }

    func setNote(idempotencyKey: String, messageId: Int64, text: String) async throws -> Receipt {
        try await setNoteHandler?(text)
        return Receipt(command: "set_note", resultJson: "{}", createdAtMs: 0)
    }
}

/// The reader's blocked-content line names one item correctly.
@Test @MainActor
func readerCopyUsesSingularForOneBlockedItem() async throws {
    let source = try PresentationSource()
    source.remoteContentBlocked = 1
    defer { try? FileManager.default.removeItem(at: source.directory) }
    let controller = ReaderViewController(
        model: ReaderModel(source: source, preferred: .sanitizedHtml))
    await controller.show(selection: [42])
    #expect(!controller.remoteContent.isHidden)
    #expect(controller.remoteContent.stringValue == "1 remote content item blocked")
    controller.close()
}

/// The warning names the domain, and the next message doesn't inherit it
/// (spec/10 "Trust display").
@Test @MainActor
func aFailedSenderCheckWarnsAboveTheBody() async throws {
    let source = try PresentationSource()
    source.failedSender = "bank.test"
    defer { try? FileManager.default.removeItem(at: source.directory) }
    let controller = ReaderViewController(
        model: ReaderModel(source: source, preferred: .sanitizedHtml))
    await controller.show(selection: [42])
    #expect(controller.senderWarning.stringValue.contains("may not be from bank.test"))
    #expect(!controller.senderWarning.isHiddenOrHasHiddenAncestor)

    source.failedSender = nil
    await controller.show(selection: [43])
    #expect(controller.senderWarning.isHiddenOrHasHiddenAncestor)
    controller.close()
}

/// A body Proton hasn't fetched yet: the open waits, so it isn't a
/// cached open.
private struct UnfetchedSource: ReaderSource {
    let inner: PresentationSource
    func messageForOccurrence(occurrenceId: Int64) async throws -> Int64 { 7 }
    func getMessage(messageId: Int64) async throws -> ReaderMessage { inner.message }
    func openBody(messageID: Int64, preferred: BodyKind) async throws -> BodyLease {
        throw CoreFailure.unavailable(reason: "not acquired")
    }
    func openAttachment(messageID: Int64, partID: String) async throws -> AttachmentLease {
        try await inner.openAttachment(messageID: messageID, partID: partID)
    }
    func releaseLease(_ leaseID: String) {}
}

/// A body Proton fetches during the open (online): the open waited for
/// it, so it isn't a cached open either.
private struct FetchingSource: ReaderSource {
    let inner: PresentationSource
    func messageForOccurrence(occurrenceId: Int64) async throws -> Int64 { 7 }
    func getMessage(messageId: Int64) async throws -> ReaderMessage {
        var message = inner.message
        message.bodyAvailability = .notAcquired
        return message
    }
    func openBody(messageID: Int64, preferred: BodyKind) async throws -> BodyLease {
        try await inner.openBody(messageID: messageID, preferred: preferred)
    }
    func openAttachment(messageID: Int64, partID: String) async throws -> AttachmentLease {
        try await inner.openAttachment(messageID: messageID, partID: partID)
    }
    func releaseLease(_ leaseID: String) {}
}

/// A source whose occurrence 43 is a second message (id 8).
private struct TwoMessageSource: ReaderSource {
    let inner: PresentationSource
    let other: ReaderMessage
    func messageForOccurrence(occurrenceId: Int64) async throws -> Int64 { occurrenceId == 43 ? 8 : 7 }
    func getMessage(messageId: Int64) async throws -> ReaderMessage { messageId == 8 ? other : inner.message }
    func openBody(messageID: Int64, preferred: BodyKind) async throws -> BodyLease {
        try await inner.openBody(messageID: messageID, preferred: preferred)
    }
    func openAttachment(messageID: Int64, partID: String) async throws -> AttachmentLease {
        try await inner.openAttachment(messageID: messageID, partID: partID)
    }
    func releaseLease(_ leaseID: String) {}
}

/// An unsubmitted tag name stays with its message: a re-render of the
/// same message keeps the draft, another message clears it.
@Test @MainActor
func tagPickerDraftStaysWithItsMessage() async throws {
    let source = try PresentationSource()
    defer { try? FileManager.default.removeItem(at: source.directory) }
    var other = source.message
    other.messageId = 8
    let controller = ReaderViewController(
        model: ReaderModel(source: TwoMessageSource(inner: source, other: other), preferred: .sanitizedHtml))
    await controller.show(selection: [42])
    controller.tagPicker.text = "draft"
    // The same message shown again keeps the draft.
    await controller.show(selection: [42])
    #expect(controller.tagPicker.text == "draft")
    // A different occurrence of the same message (44 also maps to
    // message 7) drops the draft: the selection changed, and
    // resetSelection clears eagerly before the message resolves.
    await controller.show(selection: [44])
    #expect(controller.tagPicker.text == "")
    // Another message takes the draft with it.
    await controller.show(selection: [43])
    #expect(controller.tagPicker.text == "")
    #expect(controller.tagPicker.tagNames == ["Keep"])
    controller.close()
}

/// spec/08 "Latency log": a body fetched for the open is shown but not
/// recorded; the next, cached open is.
@Test @MainActor
func aBodyFetchedForTheOpenRecordsNoSpan() async throws {
    let source = try PresentationSource(plainOnly: true)
    defer { try? FileManager.default.removeItem(at: source.directory) }
    let fixture = try LatencyFixture()
    defer { fixture.cleanUp() }
    let fetching = ReaderViewController(
        model: ReaderModel(source: FetchingSource(inner: source), preferred: .sanitizedHtml),
        latency: fixture.recorder)
    await fetching.show(selection: [42])
    #expect(fetching.plainText.text == "Plain fallback body")
    fetching.close()
    let controller = ReaderViewController(
        model: ReaderModel(source: source, preferred: .sanitizedHtml), latency: fixture.recorder)
    await controller.show(selection: [42])
    #expect(try await fixture.interactions(count: 1) == [.openMessage])
    try await Task.sleep(for: .milliseconds(50))
    #expect(try #require(fixture.recorder.log).read().entries.count == 1)
    controller.close()
}

/// spec/08 "Latency log": a single selection's body on screen ends its
/// `open_message` span; a body still to fetch, or several selected
/// messages, record nothing.
@Test @MainActor
func aSelectionsShownBodyEndsItsOpenSpan() async throws {
    let source = try PresentationSource(plainOnly: true)
    defer { try? FileManager.default.removeItem(at: source.directory) }
    let fixture = try LatencyFixture()
    defer { fixture.cleanUp() }
    let unfetched = ReaderViewController(
        model: ReaderModel(source: UnfetchedSource(inner: source), preferred: .sanitizedHtml),
        latency: fixture.recorder)
    await unfetched.show(selection: [42])
    unfetched.close()
    let controller = ReaderViewController(
        model: ReaderModel(source: source, preferred: .sanitizedHtml), latency: fixture.recorder)
    await controller.show(selection: [1, 2])
    await controller.show(selection: [42])
    #expect(controller.plainText.text == "Plain fallback body")
    #expect(try await fixture.interactions(count: 1) == [.openMessage])
    try await Task.sleep(for: .milliseconds(50))
    #expect(try #require(fixture.recorder.log).read().entries.count == 1)
    controller.close()
}

@Test @MainActor
func readerHeaderChipAttachmentsAndSourceToggle() async throws {
    let source = try PresentationSource()
    defer { try? FileManager.default.removeItem(at: source.directory) }
    var opened: [URL] = []
    let controller = ReaderViewController(model: ReaderModel(source: source, preferred: .sanitizedHtml), opener: { opened.append($0); return true })
    await controller.show(selection: [42])
    #expect(!controller.html.isHidden)
    #expect(controller.header.stringValue.contains("From: Sender <sender@example.test>"))
    #expect(controller.header.stringValue.contains("To: to@example.test"))
    #expect(controller.header.stringValue.contains(Date(timeIntervalSince1970: 1_792_238_400).formatted(date: .abbreviated, time: .shortened)))
    #expect(controller.noteEditor.text == "A read-only note")
    #expect(controller.tagPicker.tagNames == ["Keep"])
    #expect(!controller.header.isEditable)
    #expect(controller.accountChip.rootView.label == "Received in Selected Archive")
    // No appearance reached this reader, so its chip is neutral.
    #expect(controller.accountChip.rootView.appearance == nil)
    #expect(!controller.remoteContent.isHidden)
    #expect(controller.remoteContent.stringValue == "3 remote content items blocked")
    let rows = controller.attachments.arrangedSubviews.compactMap { $0 as? AttachmentRowView }
    #expect(rows.count == 2)
    #expect(rows[0].labelText == "hello.txt, " + ByteCountFormatter.string(fromByteCount: 10, countStyle: .file))
    #expect(rows[1].labelText == "broken.pdf, damaged")
    #expect(rows[0].attachmentPartID == "1.2")
    // The pane's width reaches each row; a row with no intrinsic width
    // must not collapse inside the leading-aligned stack.
    controller.view.frame = NSRect(x: 0, y: 0, width: 480, height: 600)
    controller.view.layoutSubtreeIfNeeded()
    let stackWidth = try #require(rows.first?.superview?.frame.width)
    #expect(stackWidth > 100)
    #expect(rows.allSatisfy { abs($0.frame.width - stackWidth) < 1 })
    #expect(rows[0].acceptsFirstResponder)
    #expect(opened.isEmpty)
    #expect(rows[0].accessibilityPerformPress())
    let deadline = ContinuousClock.now + .seconds(5)
    while opened.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(opened == [source.directory.appendingPathComponent("attachment.txt")])
    #expect(controller.sourceButton.title == "View Source")
    await controller.setSource(true)
    #expect(controller.sourceButton.title == "Sender Layout")
    #expect(controller.plainText.mode == .source)
    #expect(controller.plainText.text == "Raw source bytes")
    #expect(controller.html.isHidden)
    await controller.setSource(false)
    #expect(controller.sourceButton.title == "View Source")
    #expect(!controller.html.isHidden)
    await controller.show(selection: [1, 2])
    #expect(controller.placeholder.stringValue == "2 messages selected" && !controller.placeholder.isHidden)
    #expect(controller.model.currentLease == nil)
    #expect(controller.html.isHidden)
    await controller.show(selection: [])
    #expect(controller.placeholder.stringValue == "No message selected" && !controller.placeholder.isHidden)
    #expect(controller.status.isHidden)
    controller.close()
}

/// A press that leaves the row opens nothing, as with any button.
@Test @MainActor
func anAttachmentOpensWhenTheButtonIsLetGoInsideItsRow() throws {
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.titled],
        backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let row = AttachmentRowView()
    row.frame = NSRect(x: 0, y: 40, width: 300, height: 30)
    window.contentView?.addSubview(row)
    var opens = 0
    row.onOpen = { opens += 1 }
    func mouse(_ type: NSEvent.EventType, _ y: CGFloat) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(
            with: type, location: NSPoint(x: 20, y: y), modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }
    row.mouseDown(with: try mouse(.leftMouseDown, 50))
    #expect(opens == 0)
    row.mouseUp(with: try mouse(.leftMouseUp, 5))
    #expect(opens == 0)
    row.mouseDown(with: try mouse(.leftMouseDown, 50))
    row.mouseUp(with: try mouse(.leftMouseUp, 50))
    #expect(opens == 1)
    row.mouseUp(with: try mouse(.leftMouseUp, 50))
    #expect(opens == 1, "a release without a press does not open the attachment")
    #expect(row.accessibilityPerformPress())
    #expect(opens == 2)
    window.close()
}

@Test @MainActor
func saveAsCopiesTheAttachmentToTheChosenPlace() async throws {
    let source = try PresentationSource()
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer {
        try? FileManager.default.removeItem(at: source.directory)
        try? FileManager.default.removeItem(at: folder)
    }
    let controller = ReaderViewController(model: ReaderModel(source: source, preferred: .sanitizedHtml))
    await controller.show(selection: [42])
    let original = source.directory.appendingPathComponent("attachment.txt")
    let destination = folder.appendingPathComponent("saved.txt")
    var offered: [String] = []
    controller.chooseDestination = {
        offered.append($0)
        return nil
    }
    await controller.saveAttachment("1.2", named: "a/b.txt")
    #expect(offered == ["a-b.txt"])
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty, "cancelled")

    controller.chooseDestination = { _ in destination }
    try Data("older".utf8).write(to: destination)
    await controller.saveAttachment("1.2", named: "saved.txt")
    #expect(controller.status.isHidden, "\(controller.status.stringValue)")
    #expect(try Data(contentsOf: destination) == Data(contentsOf: original))
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["saved.txt"])

    controller.chooseDestination = { _ in folder.appendingPathComponent("missing/saved.txt") }
    await controller.saveAttachment("1.2", named: "saved.txt")
    #expect(!controller.status.isHidden, "a refused place is said")
    controller.close()
}

/// Holds what waits for it until it opens.
@MainActor
private final class SaveGate {
    private(set) var isWaiting = false
    var isOpen = false
    func wait() async {
        isWaiting = true
        while !isOpen { try? await Task.sleep(for: .milliseconds(5)) }
    }
    func reached() async throws {
        for _ in 0..<1_000 where !isWaiting { try await Task.sleep(for: .milliseconds(5)) }
        try #require(isWaiting)
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor
func anOpenSavePanelHoldsNoQuitBack() async throws {
    let source = try PresentationSource()
    defer { try? FileManager.default.removeItem(at: source.directory) }
    let controller = ReaderViewController(model: ReaderModel(source: source, preferred: .sanitizedHtml))
    await controller.show(selection: [42])
    let panel = SaveGate()
    let destination = source.directory.appendingPathComponent("late.txt")
    controller.chooseDestination = { _ in
        await panel.wait()
        return destination
    }
    let save = Task { await controller.saveAttachment("1.2", named: "late.txt") }
    try await panel.reached()
    await controller.closeAndWait()
    panel.isOpen = true
    await save.value
    #expect(!FileManager.default.fileExists(atPath: destination.path))
}

@Test(.timeLimit(.minutes(1))) @MainActor
func aClosedMessageWindowFinishesItsSave() async throws {
    let source = try PresentationSource()
    defer { try? FileManager.default.removeItem(at: source.directory) }
    let copy = SaveGate()
    source.openAttachmentHandler = { await copy.wait() }
    let destination = source.directory.appendingPathComponent("saved.txt")
    let reader = ReaderViewController(model: ReaderModel(source: source, preferred: .sanitizedHtml))
    reader.chooseDestination = { _ in destination }
    let windows = MessageWindows()
    windows.open(42) {
        MessageWindowController(occurrenceId: 42, reader: reader, markRead: nil, target: nil)
    }
    for _ in 0..<1_000 where reader.model.manifest == nil {
        try await Task.sleep(for: .milliseconds(5))
    }
    let save = Task { await reader.saveAttachment("1.2", named: "saved.txt") }
    try await copy.reached()

    windows.closeAll(.save)
    var finished = false
    let closing = Task {
        await windows.waitUntilClosed()
        finished = true
    }
    try await Task.sleep(for: .milliseconds(50))
    #expect(!finished)
    copy.isOpen = true
    await closing.value
    await save.value
    #expect(FileManager.default.fileExists(atPath: destination.path))
}

@Test @MainActor
func aSenderCantHideOrMoveASavedFile() {
    #expect(ReaderViewController.fileName("Report.pdf") == "Report.pdf")
    #expect(ReaderViewController.fileName("../../.profile") == "-..-.profile")
    #expect(ReaderViewController.fileName(" .hidden") == "hidden")
    #expect(ReaderViewController.fileName("...") == "Attachment")
}

@Test(arguments: [false, true]) @MainActor
func readerUsesPlainPaneForPlainBodyOrUnavailableRules(plainOnly: Bool) async throws {
    let source = try PresentationSource(plainOnly: plainOnly)
    defer { try? FileManager.default.removeItem(at: source.directory) }
    let controller = ReaderViewController(
        model: ReaderModel(source: source, preferred: .sanitizedHtml),
        compileRules: { throw URLError(.cannotLoadFromNetwork) }
    )
    await controller.show(selection: [42])
    let deadline = ContinuousClock.now + .seconds(5)
    while controller.plainText.text != "Plain fallback body", ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(controller.plainText.text == "Plain fallback body")
    #expect(controller.plainText.mode == .text)
    #expect(controller.html.isHidden)
    #expect(controller.attachments.arrangedSubviews.compactMap { $0 as? AttachmentRowView }.count == 2)
    controller.close()
}

@Test @MainActor
func attachmentRowsPickATypeSymbolAndFormatTheirSize() {
    #expect(AttachmentRowViewModel.symbolName(for: "image/png") == "photo")
    #expect(AttachmentRowViewModel.symbolName(for: "audio/mpeg") == "music.note")
    #expect(AttachmentRowViewModel.symbolName(for: "video/mp4") == "film")
    #expect(AttachmentRowViewModel.symbolName(for: "application/pdf") == "doc.richtext")
    #expect(AttachmentRowViewModel.symbolName(for: "text/plain") == "doc.text")
    #expect(AttachmentRowViewModel.symbolName(for: "text/csv") == "tablecells")
    #expect(AttachmentRowViewModel.symbolName(for: "application/zip") == "doc.fill")
    #expect(AttachmentRowViewModel.symbolName(for: "not-a-media-type") == "doc.fill")
    #expect(AttachmentRowViewModel.sizeText(nil) == "damaged")
    #expect(AttachmentRowViewModel.sizeText(2_500) == ByteCountFormatter.string(fromByteCount: 2_500, countStyle: .file))
}

@Test(arguments: [false, true]) @MainActor
func readerInterceptsLinksAndRequiresConfirmation(accept: Bool) async throws {
    let source = try PresentationSource()
    defer { try? FileManager.default.removeItem(at: source.directory) }
    var opened: [URL] = []
    var confirmations: [(URL, [String])] = []
    let controller = ReaderViewController(
        model: ReaderModel(source: source, preferred: .sanitizedHtml),
        opener: { opened.append($0); return true },
        confirmer: { url, reasons in confirmations.append((url, reasons)); return accept }
    )
    await controller.show(selection: [42])
    let ticket = controller.model.navigationTicket
    let safe = try #require(URL(string: "https://example.test/safe"))
    let warned = try #require(URL(string: "https://user@127.0.0.1/warn"))
    let body = try #require(URL(string: "sweetbriar-cid://presentation/__body_\(ticket)"))
    #expect(controller.html.policy(url: safe, sourceURL: body, sourceIsMainFrame: true,
                                   targetIsMainFrame: nil, type: .linkActivated, shouldPerformDownload: false) == .cancel)
    let deadline = ContinuousClock.now + .seconds(5)
    while opened.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(opened == [safe])
    #expect(confirmations.isEmpty)
    await controller.activateLink(warned, ticket: ticket)
    #expect(confirmations.count == 1)
    #expect(confirmations.first?.0 == warned)
    #expect(confirmations.first?.1.count == 3)
    #expect(opened == (accept ? [safe, warned] : [safe]))
    await controller.activateLink(try #require(URL(string: "https://unlisted.test")), ticket: ticket)
    await controller.show(selection: [])
    await controller.activateLink(safe, ticket: ticket)
    #expect(opened == (accept ? [safe, warned] : [safe]))
    controller.close()
}

@Test @MainActor
func readerRejectsConfirmationAfterSelectionChanges() async throws {
    let source = try PresentationSource()
    defer { try? FileManager.default.removeItem(at: source.directory) }
    var confirm: CheckedContinuation<Bool, Never>?
    var opened: [URL] = []
    let controller = ReaderViewController(
        model: ReaderModel(source: source, preferred: .sanitizedHtml),
        opener: { opened.append($0); return true },
        confirmer: { _, _ in await withCheckedContinuation { confirm = $0 } }
    )
    await controller.show(selection: [42])
    let ticket = controller.model.navigationTicket
    let warned = try #require(URL(string: "https://user@127.0.0.1/warn"))
    let pending = Task { await controller.activateLink(warned, ticket: ticket) }
    let deadline = ContinuousClock.now + .seconds(5)
    while confirm == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    let continuation = try #require(confirm)
    await controller.show(selection: [43])
    continuation.resume(returning: true)
    await pending.value
    #expect(opened.isEmpty)
    controller.close()
}

@Test @MainActor
func readerSelectionRevokesLinksSynchronouslyAndDropsQueuedSelection() async throws {
    let source = try PresentationSource()
    defer { try? FileManager.default.removeItem(at: source.directory) }
    let controller = ReaderViewController(model: ReaderModel(source: source, preferred: .sanitizedHtml))
    await controller.show(selection: [42])
    let ticket = controller.model.navigationTicket
    let queued = controller.select([43])
    #expect(controller.model.navigationTicket > ticket)
    #expect(controller.model.currentLease == nil)
    #expect(controller.html.isHidden)
    controller.select([1, 2])
    // Let the old selection's queued task run; it must not open its body.
    await queued.value
    #expect(controller.model.occurrenceID == nil)
    #expect(controller.placeholder.stringValue == "2 messages selected" && !controller.placeholder.isHidden)
    controller.close()
}

@Test @MainActor
func readerCanReadAgainAfterWindowClearsItsLeases() async throws {
    let source = try PresentationSource(plainOnly: true)
    defer { try? FileManager.default.removeItem(at: source.directory) }
    let controller = ReaderViewController(model: ReaderModel(source: source, preferred: .sanitizedHtml))
    await controller.select([42]).value
    #expect(controller.plainText.text == "Plain fallback body")
    await controller.select([]).value
    #expect(controller.model.currentLease == nil)
    #expect(controller.model.manifest == nil)
    await controller.select([42]).value
    #expect(controller.model.currentMessage?.messageId == 7)
    #expect(controller.plainText.text == "Plain fallback body")
    controller.close()
}

/// A source whose occurrence 43 is a second message and whose note save
/// fails only after a delay, so a test can navigate away mid-write.
private struct DelayedNoteSource: ReaderSource {
    let inner: PresentationSource
    let other: ReaderMessage
    func messageForOccurrence(occurrenceId: Int64) async throws -> Int64 { occurrenceId == 43 ? 8 : 7 }
    func getMessage(messageId: Int64) async throws -> ReaderMessage { messageId == 8 ? other : inner.message }
    func openBody(messageID: Int64, preferred: BodyKind) async throws -> BodyLease {
        try await inner.openBody(messageID: messageID, preferred: preferred)
    }
    func openAttachment(messageID: Int64, partID: String) async throws -> AttachmentLease {
        try await inner.openAttachment(messageID: messageID, partID: partID)
    }
    func releaseLease(_ leaseID: String) {}
    func setNote(idempotencyKey: String, messageId: Int64, text: String) async throws -> Receipt {
        try await Task.sleep(for: .milliseconds(200))
        throw CoreFailure.unavailable(reason: "offline")
    }
}

/// A note save that fails after the user moved to another message must not
/// put its error over the new message.
@Test @MainActor
func aFailedNoteSaveDoesNotShowItsErrorOverTheNextMessage() async throws {
    let source = try PresentationSource()
    defer { try? FileManager.default.removeItem(at: source.directory) }
    var other = source.message
    other.messageId = 8
    let controller = ReaderViewController(
        model: ReaderModel(source: DelayedNoteSource(inner: source, other: other), preferred: .sanitizedHtml))
    await controller.show(selection: [42])
    controller.noteEditor.text = "an edit"
    controller.noteEditor.onEndEditing?("an edit")
    await controller.show(selection: [43])
    try? await Task.sleep(for: .milliseconds(500))
    #expect(controller.status.isHidden)
    controller.close()
}

/// A note still being edited when a message window closes is saved:
/// `windowWillClose` calls the synchronous `close()`, which closes the
/// model before the commit's task gets to run, so the write must not
/// depend on the model staying open.
@Test @MainActor
func aNoteStillBeingEditedIsSavedWhenTheReaderCloses() async throws {
    let source = try PresentationSource()
    defer { try? FileManager.default.removeItem(at: source.directory) }
    var saved: [String] = []
    source.setNoteHandler = { saved.append($0) }
    let controller = ReaderViewController(model: ReaderModel(source: source, preferred: .sanitizedHtml))
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
        styleMask: [.titled], backing: .buffered, defer: false
    )
    window.isReleasedWhenClosed = false
    window.contentViewController = controller
    defer { window.close() }
    await controller.show(selection: [42])
    #expect(window.makeFirstResponder(controller.noteEditor.textView))
    #expect(controller.noteEditor.isEditing)
    controller.noteEditor.text = "Typed and never committed"
    controller.close()
    let deadline = ContinuousClock.now + .seconds(5)
    while saved.isEmpty, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(saved == ["Typed and never committed"])
}

@Test @MainActor
func closingWithoutANoteEditWritesNothing() async throws {
    let source = try PresentationSource()
    defer { try? FileManager.default.removeItem(at: source.directory) }
    var saved: [String] = []
    source.setNoteHandler = { saved.append($0) }
    let controller = ReaderViewController(
        model: ReaderModel(source: source, preferred: .sanitizedHtml))
    let window = NSWindow(contentViewController: controller)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    await controller.show(selection: [42])
    try #require(window.makeFirstResponder(controller.noteEditor.textView))
    try #require(controller.noteEditor.isEditing)
    controller.close()
    await controller.closeAndWait()
    #expect(saved.isEmpty)
}

/// Holds a note save until the test opens it.
private actor NoteSaveGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        opened = true
        let pending = waiters
        waiters = []
        for waiter in pending { waiter.resume() }
    }
}

/// Closing every message window, as a restore or a quit does, starts
/// the save of a note still being edited there and hands back the
/// windows' readers. The main window's retirement awaits each one's
/// `closeAndWait`, which must not return before that save lands:
/// otherwise the archive can close under it.
@Test @MainActor
func closingEveryMessageWindowHandsBackReadersThatAwaitTheirNoteSave() async throws {
    let source = try PresentationSource()
    defer { try? FileManager.default.removeItem(at: source.directory) }
    let gate = NoteSaveGate()
    var saved: [String] = []
    source.setNoteHandler = { text in
        await gate.wait()
        saved.append(text)
    }
    let reader = ReaderViewController(model: ReaderModel(source: source, preferred: .sanitizedHtml))
    let windows = MessageWindows()
    let controller = windows.open(42) {
        MessageWindowController(occurrenceId: 42, reader: reader, markRead: nil, target: nil)
    }
    defer { windows.closeAll(.drop) }
    let deadline = ContinuousClock.now + .seconds(5)
    while reader.shownSubject == nil, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    try #require(reader.shownSubject != nil)
    #expect(controller.window?.makeFirstResponder(reader.noteEditor.textView) == true)
    #expect(reader.noteEditor.isEditing)
    reader.noteEditor.text = "Typed in a message window"

    let readers = windows.closeAll(.save)
    #expect(readers.count == 1 && readers.first === reader)
    var retired = false
    let retirement = Task { @MainActor in
        for closed in readers { await closed.closeAndWait() }
        retired = true
    }
    try await Task.sleep(for: .milliseconds(100))
    #expect(!retired, "the retirement finished while the note save was still held")
    #expect(saved.isEmpty)

    await gate.open()
    await retirement.value
    #expect(saved == ["Typed in a message window"])
}

/// A close-time note save that fails is not started again once
/// `closeAndWait` has awaited it: the failure puts the confirmed note
/// back, and another commit would start a write nothing awaits, which
/// the archive could close under.
@Test @MainActor
func aFailedClosingNoteSaveIsNotStartedAgainAfterTheAwait() async throws {
    let source = try PresentationSource()
    defer { try? FileManager.default.removeItem(at: source.directory) }
    var attempts = 0
    source.setNoteHandler = { _ in
        attempts += 1
        throw CoreFailure.internalError(detail: "writes are refused")
    }
    var failures: [String] = []
    let reader = ReaderViewController(
        model: ReaderModel(source: source, preferred: .sanitizedHtml),
        reportClosingNoteError: { failures.append($0.localizedDescription) })
    let windows = MessageWindows()
    let controller = windows.open(9_044) {
        MessageWindowController(occurrenceId: 9_044, reader: reader, markRead: nil, target: nil)
    }
    defer { windows.closeAll(.drop) }
    let deadline = ContinuousClock.now + .seconds(5)
    while reader.shownSubject == nil, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    try #require(reader.shownSubject != nil)
    #expect(controller.window?.makeFirstResponder(reader.noteEditor.textView) == true)
    reader.noteEditor.text = "Never stored"

    await reader.closeAndWait()
    try await Task.sleep(for: .milliseconds(300))
    #expect(attempts == 1, "the failed save was started again after the await")
    #expect(failures.count == 1)
}

/// The tag field's Add button sits beside the field it commits, in a
/// wide reader too: the field used to take the whole pane and strand
/// the button at its far edge.
@Test @MainActor
func theTagAddButtonSitsBesideItsField() async throws {
    let source = try PresentationSource()
    defer { try? FileManager.default.removeItem(at: source.directory) }
    let controller = ReaderViewController(
        model: ReaderModel(source: source, preferred: .sanitizedHtml))
    await controller.show(selection: [42])
    controller.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
    controller.view.layoutSubtreeIfNeeded()
    let row = try #require(controller.tagPicker.subviews.first as? NSStackView)
    let field = try #require(row.arrangedSubviews.dropFirst().first)
    let add = try #require(row.arrangedSubviews.dropFirst(2).first)
    #expect(row.arrangedSubviews.count == 4, "chips, field, button, trailing space")
    #expect(field.frame.width <= 200)
    #expect(add.frame.minX - field.frame.maxX <= 8, "the button follows the field")
    #expect(add.frame.maxX < controller.tagPicker.bounds.width / 2)
    controller.close()
}

/// A tag or note write re-renders the same message over the same
/// rendition; the body pane must not be torn down and reloaded.
@Test @MainActor
func aMetadataRefreshKeepsTheShownBody() async throws {
    let source = try PresentationSource()
    defer { try? FileManager.default.removeItem(at: source.directory) }
    let controller = ReaderViewController(model: ReaderModel(source: source, preferred: .sanitizedHtml))
    await controller.show(selection: [42])
    let shown = controller.html.showCount
    #expect(shown == 1)
    // The reuse rule requires the body to be on screen, so wait for the
    // navigation to finish before the refresh.
    let deadline = ContinuousClock.now + .seconds(5)
    while controller.html.webView.isHidden, ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(20))
    }
    #expect(!controller.html.webView.isHidden)
    await controller.render()
    #expect(controller.html.showCount == shown)
    #expect(!controller.html.isHidden)
    controller.close()
}

/// A body whose load failed must not be mistaken for a rendered one: a
/// metadata refresh keeps the error visible and retries the load.
@Test @MainActor
func aFailedBodyLoadIsNotHiddenByAMetadataRefresh() async throws {
    let source = try PresentationSource()
    defer { try? FileManager.default.removeItem(at: source.directory) }
    try FileManager.default.removeItem(at: source.directory.appendingPathComponent("body.html"))
    let controller = ReaderViewController(model: ReaderModel(source: source, preferred: .sanitizedHtml))
    await controller.show(selection: [42])
    #expect(!controller.status.isHidden)
    await controller.render()
    #expect(!controller.status.isHidden)

    }

/// A tag write refreshes the header and chips without re-showing an
/// unchanged body rendition.
@Test @MainActor
func aTagWriteDoesNotReshowTheBody() async throws {
    let source = try PresentationSource()
    defer { try? FileManager.default.removeItem(at: source.directory) }
    source.addTagHandler = { tag in
        source.message.tags.append(ReaderTag(tagId: "tag-\(tag)", name: tag, colorSrgb: nil))
    }
    let controller = ReaderViewController(
        model: ReaderModel(source: source, preferred: .sanitizedHtml))
    await controller.show(selection: [42])
    let shows = controller.html.showCount
    #expect(shows > 0)

    controller.tagPicker.onAdd?("work")
    // Wait for the metadata refresh to land, not just the source write.
    let deadline = ContinuousClock.now + .seconds(5)
    while controller.tagPicker.tagNames != ["Keep", "work"], ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(10))
    }
    #expect(controller.tagPicker.tagNames == ["Keep", "work"])
    // The rendition is unchanged, so it is not cleared and re-shown.
    #expect(controller.html.showCount == shows)
}


/// Space and Shift-Space page the reader from its backdrop, and the
/// reader wires that up; a modified Space is left to the menus
/// (spec/08 "Message window").
@Test @MainActor
func spacePagesTheReaderFromTheReaderBackdrop() throws {
    let backdrop = ReaderBackdropView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
    var pages: [ReaderPage] = []
    backdrop.onPage = { pages.append($0) }

    func space(shift: Bool) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero,
            modifierFlags: shift ? [.shift] : [], timestamp: 0,
            windowNumber: 0, context: nil, characters: " ",
            charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 0x31
        )!
    }
    backdrop.keyDown(with: space(shift: false))
    backdrop.keyDown(with: space(shift: true))
    #expect(pages == [.down, .up])

    pages.removeAll()
    let commanded = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [.command],
        timestamp: 0, windowNumber: 0, context: nil, characters: " ",
        charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 0x31
    )!
    backdrop.keyDown(with: commanded)
    #expect(pages.isEmpty)

    let controller = ReaderViewController(
        model: ReaderModel(source: try PresentationSource(), preferred: .sanitizedHtml))
    _ = controller.view
    #expect(controller.backdrop.onPage != nil)
    controller.close()
}

private actor ReaderReadFlags: MessageFlagsSource {
    private(set) var readMarks = 0

    func setFlags(
        idempotencyKey: String, selection: MessageSelection, add: [String], remove: [String]
    ) async throws -> String? {
        readMarks += 1
        return nil
    }

    func selectionFlags(selection: MessageSelection) async throws -> SelectionFlags {
        SelectionFlags(count: 1, unread: 1, flagged: 0)
    }

    func settings() async throws -> [Setting] {
        [Setting(key: "reader.mark_read", value: "immediately", isDefault: false)]
    }
}

@Test(arguments: [false, true]) @MainActor
func messageWindowMarksReadOnlyWhenItDisplaysABody(bodyAvailable: Bool) async throws {
    let fixture = try PresentationSource(plainOnly: true)
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let source: any ReaderSource = bodyAvailable ? fixture : UnfetchedSource(inner: fixture)
    let reader = ReaderViewController(model: ReaderModel(source: source, preferred: .sanitizedHtml))
    let flags = ReaderReadFlags()
    let timer = MarkReadTimer(source: flags)
    let controller = MessageWindowController(
        occurrenceId: 42, reader: reader, markRead: timer,
        target: FlagTarget(occurrenceId: 42, accountId: fixture.message.accountId, unread: true, flagged: false)
    )
    let window = try #require(controller.window)
    window.title = "Loading fixture"
    defer { controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window)) }
    controller.load()
    let deadline = ContinuousClock.now + .seconds(5)
    while window.title == "Loading fixture", ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    try #require(window.title != "Loading fixture")
    await timer.pendingTask?.value
    #expect(await flags.readMarks == (bodyAvailable ? 1 : 0))
}

@Test(.timeLimit(.minutes(1))) @MainActor
func htmlReaderReportsPresentationOnceAndAfterNavigation() async throws {
    let fixture = try PresentationSource()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let reader = ReaderViewController(model: ReaderModel(source: fixture, preferred: .sanitizedHtml))
    defer { reader.close() }
    var bodyWasVisible: [Bool] = []
    await reader.show(selection: [42]) {
        bodyWasVisible.append(!reader.html.webView.isHiddenOrHasHiddenAncestor)
    }
    let deadline = ContinuousClock.now + .seconds(5)
    while bodyWasVisible.isEmpty, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(bodyWasVisible == [true])
    await reader.setSource(true)
    #expect(bodyWasVisible == [true])
}

@Test @MainActor
func anExplicitReadChangeDisarmsThePendingBodyAction() async throws {
    let fixture = try PresentationSource(plainOnly: true)
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let reader = ReaderViewController(model: ReaderModel(source: fixture, preferred: .sanitizedHtml))
    defer { reader.close() }
    var presentations = 0
    let loading = reader.select([42]) { presentations += 1 }
    reader.cancelBodyPresentationAction()
    await loading.value
    #expect(reader.plainText.text == "Plain fallback body")
    #expect(presentations == 0)
}

@Test @MainActor
func reopeningASelectionStartsAFreshBodyPresentation() async throws {
    let fixture = try PresentationSource(plainOnly: true)
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let reader = ReaderViewController(model: ReaderModel(source: fixture, preferred: .sanitizedHtml))
    defer { reader.close() }
    var presentations = 0
    let first = reader.select([42]) { presentations += 1 }
    await reader.select([]).value
    await first.value
    #expect(presentations == 0)

    await reader.select([42]) { presentations += 1 }.value
    #expect(presentations == 1)
}

/// A listed `mailto:` link opens Sweetbriar's own composer (spec/08
/// "mailto links"): the system's default app is never asked, and the
/// reader's rules still decide whether the link opens at all.
@Test @MainActor
func readerOpensMailtoLinksInSweetbriarsComposer() async throws {
    let source = try PresentationSource()
    defer { try? FileManager.default.removeItem(at: source.directory) }
    try JSONSerialization.data(withJSONObject: [
        "v": 1, "resources": [], "attachments": [],
        "links": [
            ["href": "https://example.test/safe", "warnings": []],
            ["href": "mailto:reader@example.test", "warnings": []],
            ["href": "mailto:warned@example.test", "warnings": ["text_domain"]],
        ],
    ]).write(to: source.directory.appendingPathComponent("manifest.json"))
    var opened: [URL] = []
    var composed: [URL] = []
    var confirmations: [(URL, [String])] = []
    let controller = ReaderViewController(
        model: ReaderModel(source: source, preferred: .sanitizedHtml),
        opener: { opened.append($0); return true },
        confirmer: { url, reasons in confirmations.append((url, reasons)); return true },
        mailComposer: { composed.append($0); return true })
    await controller.show(selection: [42])
    let ticket = controller.model.navigationTicket
    let plain = try #require(URL(string: "mailto:reader@example.test"))
    let warned = try #require(URL(string: "mailto:warned@example.test"))
    let unlisted = try #require(URL(string: "mailto:other@example.test"))
    let safe = try #require(URL(string: "https://example.test/safe"))

    await controller.activateLink(plain, ticket: ticket)
    #expect(composed == [plain])
    #expect(opened.isEmpty, "the system is never asked to open an email link")

    await controller.activateLink(warned, ticket: ticket)
    #expect(confirmations.count == 1, "a warned email link still asks")
    #expect(confirmations.first?.0 == warned)
    #expect(composed == [plain, warned])

    await controller.activateLink(unlisted, ticket: ticket)
    #expect(composed == [plain, warned], "a destination the message doesn't list opens nothing")

    await controller.activateLink(safe, ticket: ticket)
    #expect(opened == [safe], "every other link still goes to the system")
    #expect(composed == [plain, warned])
    controller.close()
}

/// Without a composer to hand the link to, the reader says so instead
/// of falling back to the system's default mail app.
@Test @MainActor
func readerWithoutAComposerNeverAsksTheSystemToOpenAnEmailLink() async throws {
    let source = try PresentationSource()
    defer { try? FileManager.default.removeItem(at: source.directory) }
    try JSONSerialization.data(withJSONObject: [
        "v": 1, "resources": [], "attachments": [],
        "links": [["href": "mailto:reader@example.test", "warnings": []]],
    ]).write(to: source.directory.appendingPathComponent("manifest.json"))
    var opened: [URL] = []
    let controller = ReaderViewController(
        model: ReaderModel(source: source, preferred: .sanitizedHtml),
        opener: { opened.append($0); return true })
    await controller.show(selection: [42])
    let ticket = controller.model.navigationTicket

    let link = try #require(URL(string: "mailto:reader@example.test"))
    await controller.activateLink(link, ticket: ticket)
    #expect(opened.isEmpty)
    #expect(!controller.status.isHidden)
    controller.close()
}
