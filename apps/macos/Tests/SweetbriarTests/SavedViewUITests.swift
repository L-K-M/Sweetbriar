// The saved-view and reader-metadata surfaces (spec/08): the sidebar's
// views, the tag picker and the note editor.

import AppKit
import Testing

@testable import SweetbriarBridge

#if canImport(Sweetbriar)
    @testable import Sweetbriar
#endif

/// A scripted `SidebarSource` with saved views.
private actor ViewSidebarSource: SidebarSource {
    var views: [SavedView] = []

    func setViews(_ views: [SavedView]) { self.views = views }

    func accounts() async throws -> [Account] { [] }

    func mailboxes(accountId: String) async throws -> Mailboxes { Mailboxes(generation: 0, mailboxes: []) }

    func savedViews() async throws -> [SavedView] { views }

    func upsertSavedView(idempotencyKey: String, params: SavedViewParams) async throws -> Receipt {
        let id = params.viewId ?? "00000000-0000-4000-8000-000000000001"
        let view = SavedView(
            viewId: id, name: params.name, queryJson: params.queryJson, sort: params.sort, revision: 1
        )
        views.removeAll { $0.viewId == id }
        views.append(view)
        return Receipt(command: "upsert_saved_view", resultJson: "{\"view_id\":\"\(id)\"}", createdAtMs: 0)
    }

    func deleteSavedView(idempotencyKey: String, viewId: String) async throws -> Receipt {
        views.removeAll { $0.viewId == viewId }
        return Receipt(command: "delete_saved_view", resultJson: "{\"view_id\":\"\(viewId)\"}", createdAtMs: 0)
    }
}

private let savedView = SavedView(
    viewId: "00000000-0000-4000-8000-000000000001", name: "Saved search",
    queryJson: #"{"v":1,"q":{"text":"hello"}}"#, sort: .relevance, revision: 1
)

/// A parser stub that always answers the same query.
private actor StubSearchParser: SearchParsing {
    func parseSearch(text: String, context: ParseContext) async throws -> String { savedView.queryJson }

    func formatSearch(queryJSON: String) async throws -> String { #""hello""# }
}

/// A `ReaderSource` with mutable metadata and recorded commands.
/// A class, not an actor: `releaseLease` is synchronous.
private final class MutableReaderSource: ReaderSource, @unchecked Sendable {
    private let lock = NSLock()
    private var message: ReaderMessage
    private let path: String
    private var added: [String] = []
    private var removed: [String] = []
    private var notes: [String] = []
    private var targets: [Int64] = []
    private var selections: [MessageSelection] = []
    var addError: (any Error)?
    var noteError: (any Error)?
    /// A delay before `setNote` answers, so a test can change the
    /// selection while a save is in flight.
    var noteDelay: Duration?

    var addedCommands: [String] { lock.withLock { added } }
    var removedCommands: [String] { lock.withLock { removed } }
    var noteCommands: [String] { lock.withLock { notes } }
    var noteTargets: [Int64] { lock.withLock { targets } }
    var recordedSelections: [MessageSelection] { lock.withLock { selections } }

    init(path: String) {
        self.path = path
        message = ReaderMessage(
            messageId: 7,
            headers: .init(from: [], to: [], cc: [], date: nil, subject: "Message", messageId: nil),
            accountId: "a1", accountDisplayName: "Local Archive", occurrences: [],
            threadId: nil, tags: [], note: nil, bodyAvailability: .acquired
        )
    }

    func messageForOccurrence(occurrenceId: Int64) async throws -> Int64 { occurrenceId == 43 ? 8 : 7 }

    func getMessage(messageId: Int64) async throws -> ReaderMessage {
        var other = lock.withLock { message }
        if messageId != other.messageId { (other.messageId, other.tags, other.note) = (messageId, [], nil) }
        return other
    }

    func openBody(messageID: Int64, preferred: BodyKind) async throws -> BodyLease {
        BodyLease(
            leaseId: "body", kind: .plainText, filePath: path, byteLength: 0,
            remoteContentBlocked: 0, warnings: [], manifestPath: nil
        )
    }

    func openAttachment(messageID: Int64, partID: String) async throws -> AttachmentLease {
        AttachmentLease(
            leaseId: "attachment", filePath: path, byteLength: 0, partId: partID,
            displayName: "File", mediaType: "text/plain"
        )
    }

    func releaseLease(_ leaseID: String) {}

    func addTag(idempotencyKey: String, selection: MessageSelection, tag: String) async throws -> Receipt {
        let outcome: Result<Receipt, any Error> = lock.withLock {
            if let error = addError { return .failure(error) }
            added.append(tag)
            selections.append(selection)
            message.tags.append(ReaderTag(tagId: "tag-\(tag)", name: tag, colorSrgb: nil))
            return .success(Receipt(command: "add_tag", resultJson: "{}", createdAtMs: 0))
        }
        return try outcome.get()
    }

    func removeTag(idempotencyKey: String, selection: MessageSelection, tag: String) async throws -> Receipt {
        let outcome: Result<Receipt, any Error> = lock.withLock {
            removed.append(tag)
            selections.append(selection)
            message.tags.removeAll { $0.name == tag }
            return .success(Receipt(command: "remove_tag", resultJson: "{}", createdAtMs: 0))
        }
        return try outcome.get()
    }

    func setNote(idempotencyKey: String, messageId: Int64, text: String) async throws -> Receipt {
        if let noteDelay { try? await Task.sleep(for: noteDelay) }
        let outcome: Result<Receipt, any Error> = lock.withLock {
            if let error = noteError { return .failure(error) }
            notes.append(text)
            targets.append(messageId)
            if messageId == message.messageId { message.note = text.isEmpty ? nil : text }
            return .success(Receipt(command: "set_note", resultJson: "{}", createdAtMs: 0))
        }
        return try outcome.get()
    }
}

private func readerFile() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data("Body".utf8).write(to: url)
    return url
}

/// A view that reliably takes first responder, ending the note's
/// editing session.
private final class FocusSink: NSView {
    override var acceptsFirstResponder: Bool { true }
}

@MainActor
private func makeSidebar(_ model: SidebarModel) -> SidebarViewController {
    let sidebar = SidebarViewController(model: model, appearance: AppearanceModel(source: SidebarAppearanceSource()))
    _ = sidebar.view
    return sidebar
}

@MainActor
private func find(in view: NSView, id: String) -> NSView? {
    if view.accessibilityIdentifier() == id { return view }
    for subview in view.subviews {
        if let found = find(in: subview, id: id) { return found }
    }
    return nil
}

@MainActor
private func waitUntil(_ limit: Duration = .seconds(5), _ condition: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + limit
    while true {
        if await condition() { return true }
        if ContinuousClock.now >= deadline { return false }
        try? await Task.sleep(for: .milliseconds(10))
    }
}

@Suite("Saved views and reader metadata")
@MainActor
struct SavedViewUITests {
    @Test func savedViewNameSheetRequiresANonblankName() async throws {
        let model = SearchFieldModel(parser: StubSearchParser())
        let controller = SearchFieldController(model: model, scopes: { [] })
        var savedName: String?
        controller.onSaveAsView = { savedName = $0 }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 200),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        #expect(!window.isReleasedWhenClosed)
        defer { window.close() }
        window.contentView = controller.view
        model.updateText("hello")
        #expect(await waitUntil { model.queryJSON != nil })
        let save = try #require(find(in: controller.view, id: "search.saveView") as? NSButton)
        #expect(await waitUntil { save.isEnabled })
        save.performClick(nil)
        let sheet = try #require(window.attachedSheet)
        defer {
            if window.attachedSheet === sheet {
                window.endSheet(sheet, returnCode: .alertSecondButtonReturn)
            }
        }

        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(descendants)
        }
        let views = descendants(try #require(sheet.contentView))
        let name = try #require(views.compactMap { $0 as? NSTextField }.first { $0.placeholderString == "Name" })
        let confirm = try #require(views.compactMap { $0 as? NSButton }.first { $0.title == "Save" })
        #expect(!confirm.isEnabled)
        name.stringValue = "  \n"
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: name)
        #expect(!confirm.isEnabled)
        name.stringValue = "A view"
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: name)
        #expect(confirm.isEnabled)
        name.stringValue = ""
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: name)
        #expect(!confirm.isEnabled)
        name.stringValue = "A view"
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: name)
        #expect(sheet.makeFirstResponder(name))
        let editor = try #require(name.currentEditor() as? NSTextView)
        editor.insertText("   ", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        #expect(!confirm.isEnabled)
        editor.insertText("Typed view", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        #expect(confirm.isEnabled)
        confirm.performClick(nil)
        #expect(await waitUntil { savedName == "Typed view" })
    }

    @Test func aSaveInFlightRefusesASecondName() async throws {
        let model = SearchFieldModel(parser: StubSearchParser())
        let controller = SearchFieldController(model: model, scopes: { [] })
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 200),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        #expect(!window.isReleasedWhenClosed)
        defer { window.close() }
        window.contentView = controller.view
        model.updateText("hello")
        #expect(await waitUntil { model.queryJSON != nil })
        let save = try #require(find(in: controller.view, id: "search.saveView") as? NSButton)
        #expect(await waitUntil { save.isEnabled })

        let (release, continuation) = AsyncStream<Void>.makeStream()
        var saves = 0
        controller.promptForName = { confirm in confirm("Saved search") }
        controller.onSaveAsView = { _ in
            saves += 1
            for await _ in release { break }
        }

        save.performClick(nil)
        #expect(!save.isEnabled)
        #expect(await waitUntil { saves == 1 })
        let action = try #require(save.action)
        #expect(NSApp.sendAction(action, to: save.target, from: save))
        #expect(saves == 1)

        continuation.yield()
        #expect(await waitUntil { save.isEnabled })
        #expect(saves == 1)
    }

    @Test func aFailedSaveStaysUntilTheQueryOrSortChanges() async throws {
        let model = SearchFieldModel(parser: StubSearchParser())
        let controller = SearchFieldController(model: model, scopes: { [] })
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 200),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        #expect(!window.isReleasedWhenClosed)
        defer { window.close() }
        window.contentView = controller.view
        model.updateText("hello")
        #expect(await waitUntil { model.queryJSON != nil })
        let save = try #require(find(in: controller.view, id: "search.saveView") as? NSButton)
        let status = try #require(find(in: controller.view, id: "search.status") as? NSTextField)
        controller.promptForName = { confirm in confirm("Saved search") }
        controller.onSaveAsView = { _ in
            throw CoreFailure.unavailable(reason: "saved views unavailable")
        }

        #expect(await waitUntil { save.isEnabled })
        save.performClick(nil)
        #expect(await waitUntil { !status.isHidden && status.stringValue.contains("unavailable") })

        controller.applyModel()
        #expect(status.stringValue.contains("unavailable"))

        model.chooseSort(.date)
        #expect(await waitUntil { status.isHidden })
    }

    /// The search strip's command saves through the sidebar model and
    /// selects the new view, which opens its window.
    @Test func savingASearchListsAViewAndSelectingItOpensItsWindow() async throws {
        let source = ViewSidebarSource()
        let sidebarModel = SidebarModel(source: source)
        await sidebarModel.reload()
        let sidebar = makeSidebar(sidebarModel)
        var chosen: WindowSpec?
        sidebar.onChoose = { chosen = $0 }

        let searchModel = SearchFieldModel(parser: StubSearchParser())
        let search = SearchFieldController(model: searchModel, scopes: { [] })
        _ = search.view
        search.promptForName = { confirm in confirm("Saved search") }
        search.onSaveAsView = { name in
            let view = try await sidebarModel.saveView(
                name: name, queryJSON: searchModel.queryJSON ?? "", sort: searchModel.sort.savedViewSort
            )
            sidebar.reloadSections()
            sidebar.choose(entryID: SidebarModel.savedViewEntryID(view.viewId))
        }

        let save = try #require(find(in: search.view, id: "search.saveView") as? NSButton)
        searchModel.updateText(#""hello""#)
        #expect(await waitUntil { searchModel.queryJSON != nil })
        // The field enables the button on its next main-actor turn
        // after the query changes, not with it.
        #expect(await waitUntil { save.isEnabled })
        save.performClick(nil)

        #expect(await waitUntil { chosen != nil })
        let viewId = try #require(await source.views.first?.viewId)
        #expect(chosen == .view(viewId))
        let entry = sidebarModel.entry(id: SidebarModel.savedViewEntryID(viewId))
        #expect(entry?.target == .window(.view(viewId)))
        #expect(sidebarModel.savedView(id: viewId)?.name == "Saved search")
    }

    /// Rename and Delete are the saved view's context-menu commands;
    /// delete removes the row and rename keeps the query and sort.
    @Test func renameAndDeleteGoThroughTheSavedViewContextMenu() async throws {
        let source = ViewSidebarSource()
        await source.setViews([savedView])
        let sidebarModel = SidebarModel(source: source)
        await sidebarModel.reload()
        let sidebar = makeSidebar(sidebarModel)
        sidebar.reloadSections()
        sidebar.promptName = { confirm in confirm("Renamed") }
        sidebar.confirmDelete = { _, confirm in confirm(true) }
        var renamed = false
        var nameWhenNotified: String?
        sidebar.onChoiceRenamed = {
            renamed = true
            nameWhenNotified = sidebarModel.savedViews.first?.name
        }
        #expect(sidebar.contextMenu.items.map(\.title) == ["Rename…", "Delete", "Sign In Again…"])
        #expect(sidebar.contextMenu.items.allSatisfy { $0.target === sidebar } && !sidebar.contextMenu.autoenablesItems)

        sidebar.renameSavedView(id: savedView.viewId)
        #expect(await waitUntil { await source.views.first?.name == "Renamed" })
        #expect(sidebarModel.savedViews.first?.name == "Renamed")
        #expect(sidebarModel.savedViews.first?.queryJson == savedView.queryJson)
        // The window's title follows the rename; the sidebar's own
        // selection is unchanged.
        #expect(await waitUntil { renamed })
        #expect(nameWhenNotified == "Renamed")

        sidebar.deleteSavedView(id: savedView.viewId)
        #expect(await waitUntil { await source.views.isEmpty })
        #expect(sidebarModel.savedViews.isEmpty)
        #expect(sidebarModel.entry(id: SidebarModel.savedViewEntryID(savedView.viewId)) == nil)
    }

    /// The tag picker applies a typed name and removes a chip.
    @Test func theTagPickerAppliesAndRemovesATag() async throws {
        let file = try readerFile()
        defer { try? FileManager.default.removeItem(at: file) }
        let source = MutableReaderSource(path: file.path)
        let controller = ReaderViewController(model: ReaderModel(source: source))
        await controller.show(selection: [42])
        #expect(controller.tagPicker.tagNames.isEmpty)
        #expect((find(in: controller.tagPicker, id: "readerTag.field") as? NSTextField)?.isEditable == true)

        controller.tagPicker.text = "work"
        let add = try #require(find(in: controller.tagPicker, id: "readerTag.add") as? NSButton)
        add.performClick(nil)
        #expect(await waitUntil { !source.addedCommands.isEmpty })
        #expect(source.addedCommands == ["work"])
        #expect(source.recordedSelections == [.occurrenceIds([42])])
        #expect(controller.tagPicker.tagNames == ["work"])

        let chip = try #require(find(in: controller.tagPicker, id: "readerTag.remove.tag-work") as? NSButton)
        chip.performClick(nil)
        #expect(await waitUntil { !source.removedCommands.isEmpty })
        #expect(source.removedCommands == ["work"])
        #expect(controller.tagPicker.tagNames.isEmpty)

        // A failed write shows its error and keeps the shown tags.
        source.addError = CoreFailure.invalidInput(field: "tag", message: "too long")
        controller.tagPicker.text = "again"
        try #require(find(in: controller.tagPicker, id: "readerTag.add") as? NSButton).performClick(nil)
        #expect(await waitUntil { !controller.status.isHidden })
        #expect(controller.status.stringValue.contains("too long"))
        #expect(controller.tagPicker.tagNames.isEmpty)
    }

    /// A narrow reader keeps every tag reachable instead of clipping the
    /// trailing chips outside the picker.
    @Test func theTagPickerScrollsLongTagListsInANarrowReader() throws {
        let picker = TagPickerView(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        picker.configure(tags: (0 ..< 8).map {
            ReaderTag(tagId: "tag-\($0)", name: "Long tag name \($0)", colorSrgb: nil)
        })
        picker.layoutSubtreeIfNeeded()

        let scroll = try #require(find(in: picker, id: "readerTag.chips") as? NSScrollView)
        let documentWidth = scroll.documentView?.frame.width ?? 0
        #expect(documentWidth > scroll.contentView.bounds.width)

        scroll.contentView.scroll(to: NSPoint(
            x: documentWidth - scroll.contentView.bounds.width, y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        let last = try #require(find(in: picker, id: "readerTag.remove.tag-7") as? NSButton)
        #expect(scroll.contentView.bounds.intersects(last.convert(last.bounds, to: scroll.contentView)))
    }

    /// The field starts the row of a message without tags, and follows
    /// the last tag of one that has a few.
    @Test func theTagFieldFollowsTheTags() throws {
        let picker = TagPickerView(frame: NSRect(x: 0, y: 0, width: 900, height: 24))
        let field = try #require(find(in: picker, id: "readerTag.field"))
        func place(_ view: NSView) -> NSRect { view.convert(view.bounds, to: picker) }

        picker.configure(tags: [])
        picker.layoutSubtreeIfNeeded()
        #expect(place(field).minX <= 4)

        picker.configure(tags: ["Work", "Travel"].map {
            ReaderTag(tagId: $0, name: $0, colorSrgb: nil)
        })
        picker.layoutSubtreeIfNeeded()
        let last = try #require(find(in: picker, id: "readerTag.remove.Travel"))
        #expect(place(field).minX >= place(last).maxX)
        #expect(place(field).minX - place(last).maxX <= 10)

        picker.configure(tags: [])
        picker.layoutSubtreeIfNeeded()
        #expect(place(field).minX <= 4)
    }

    /// The note editor saves on end-editing and clears an empty note.
    @Test func theNoteEditorSavesAndClearsOnEndEditing() async throws {
        let file = try readerFile()
        defer { try? FileManager.default.removeItem(at: file) }
        let source = MutableReaderSource(path: file.path)
        let controller = ReaderViewController(model: ReaderModel(source: source))
        await controller.show(selection: [42])
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = controller.view
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        let editor = controller.noteEditor
        let sink = FocusSink()
        sink.translatesAutoresizingMaskIntoConstraints = false
        window.contentView?.addSubview(sink)

        #expect(window.makeFirstResponder(editor.textView))
        #expect(await waitUntil { editor.isEditing })
        editor.textView.string = "a note"
        #expect(window.makeFirstResponder(sink))
        #expect(await waitUntil { !source.noteCommands.isEmpty })
        #expect(source.noteCommands.first == "a note")
        #expect(controller.noteEditor.text == "a note")

        #expect(window.makeFirstResponder(editor.textView))
        #expect(await waitUntil { editor.isEditing })
        editor.textView.string = ""
        #expect(window.makeFirstResponder(sink))
        #expect(await waitUntil { source.noteCommands.count >= 2 })
        #expect(source.noteCommands.last == "")
        // The first save's refresh may still render "a note" after the
        // second command; the second's refresh then clears it.
        #expect(await waitUntil {
            controller.model.currentMessage?.note == nil && controller.noteEditor.text.isEmpty
        })

        // Clicking another message ends the editing, then selects it in
        // the same turn: the note still saves to the edited message.
        #expect(window.makeFirstResponder(editor.textView))
        editor.textView.string = "b note"
        #expect(window.makeFirstResponder(sink))
        controller.select([43])
        #expect(await waitUntil { source.noteCommands.count >= 3 })
        #expect(source.noteCommands.last == "b note")

        // Navigation mid-edit saves the edit to its message, then shows
        // the next one's note.
        await controller.show(selection: [42])
        #expect(window.makeFirstResponder(editor.textView))
        #expect(await waitUntil { editor.isEditing })
        editor.textView.string = "c note"
        controller.select([43])
        #expect(await waitUntil { controller.model.currentMessage?.messageId == 8 })
        #expect(await waitUntil { source.noteCommands.count >= 4 })
        #expect(source.noteCommands.last == "c note" && editor.text.isEmpty)
        #expect(window.makeFirstResponder(sink))
        #expect(source.noteTargets == [7, 7, 7, 7])
    }

    /// A failed note save for a message the reader has left does not
    /// show its error over the new selection.
    @Test func aFailedNoteSaveDoesNotShowOverTheNextMessage() async throws {
        let file = try readerFile()
        defer { try? FileManager.default.removeItem(at: file) }
        let source = MutableReaderSource(path: file.path)
        source.noteDelay = .milliseconds(200)
        source.noteError = CoreFailure.unavailable(reason: "offline")
        let controller = ReaderViewController(model: ReaderModel(source: source))
        await controller.show(selection: [42])
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = controller.view
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        let editor = controller.noteEditor
        let sink = FocusSink()
        sink.translatesAutoresizingMaskIntoConstraints = false
        window.contentView?.addSubview(sink)

        #expect(window.makeFirstResponder(editor.textView))
        #expect(await waitUntil { editor.isEditing })
        editor.textView.string = "a note"
        #expect(window.makeFirstResponder(sink))
        // The save is in flight; leave the message before it fails.
        await controller.show(selection: [1, 2])
        try await Task.sleep(for: .milliseconds(400))
        #expect(controller.status.isHidden)
        #expect(controller.placeholder.stringValue == "2 messages selected")
    }
}
