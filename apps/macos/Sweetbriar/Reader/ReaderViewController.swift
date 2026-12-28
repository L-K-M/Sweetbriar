import AppKit
import SwiftUI
import SweetbriarBridge
import WebKit

/// Which way Space pages the reader (spec/08 "Message window").
enum ReaderPage: Equatable {
    case down
    case up
}

/// What closing a reader does with a note still being edited.
enum PendingNotes {
    /// Saved, and awaited where the close awaits: the archive the note
    /// was typed against stays, as on a quit.
    case save
    /// Dropped: a restore was admitted or swapped the archive the note
    /// was typed against, or the core closed, and no replaced-store
    /// content may be saved back (spec/08 "Backups and restore").
    case drop
}

@MainActor
final class ReaderViewController: NSViewController {
    let model: ReaderModel
    let header = NSTextField(wrappingLabelWithString: "")
    /// Shows every recipient, or the first few again (spec/08 "Header
    /// area"); hidden while the header hides none.
    let recipientsButton = NSButton(title: "", target: nil, action: nil)
    /// How many recipients a header line names before the rest wait
    /// behind the button.
    static let collapsedRecipientLimit = 3
    private var showsAllRecipients = false
    /// "Received in <account>" (spec/08 "Account chips").
    let accountChip = NSHostingView(rootView: AccountChip(label: "", accountId: "", appearance: nil))
    private let appearance: AppearanceModel?
    let tagPicker = TagPickerView(frame: .zero)
    let noteEditor = NoteEditorView(frame: .zero)
    /// The note last sent: the shown note may lag a write in flight.
    private var noteSent: (messageID: Int64, text: String)?
    /// The notification that carries the reader's text size to this
    /// reader; removed when the reader closes.
    private var textSizeObserver: (any NSObjectProtocol)?

    /// A note save `close` started, awaited by `closeAndWait`.
    private var closingNote: Task<Void, Never>?
    /// Whether a restore is under way, from its admission to its
    /// outcome. A close then saves no note: the save could wait out the
    /// swap on the core's lock and land in the restored archive (spec/08
    /// "Backups and restore"). Not `canWrite`, which a quit also clears
    /// before its retirement saves the notes still being edited.
    private let isRestoring: @MainActor () -> Bool
    private let reportClosingNoteError: @MainActor (any Error) -> Void
    /// Which commit owns `closingNote`: a commit made while one is in
    /// flight must not be cleared by the older task finishing.
    private var closingGeneration: UInt = 0
    /// The message the note editor was filled for, and its note then.
    private var noteDraft: (messageId: Int64, note: String?)?
    /// The message and rendition token the HTML body pane currently
    /// shows. A tag or note write re-renders the same message over the
    /// same rendition; keeping the pane avoids a flicker, a scroll reset
    /// and an inline-image re-decode.
    // A reader selection can present its body many times as the rendition changes.
    private var onFirstBodyPresented: (() -> Void)?
    /// The message to prepare once one is shown, given it and the one
    /// shown before it (spec/08 "Preparing the next message").
    var neighbour: ((_ shown: Int64, _ previous: Int64?) -> Int64?)?
    /// The message whose body was shown last.
    private var lastPresentedID: Int64?
    private var shownMessageID: Int64?
    private var shownRenditionToken: String?
    /// Loading and error notes, above the body.
    let status = NSTextField(wrappingLabelWithString: "")
    /// The pane without a message, centered as Mail's: none or several
    /// selected.
    let placeholder = NSTextField(wrappingLabelWithString: "No message selected")
    /// The account's own server says the message isn't from its sender.
    let senderWarning = NSTextField(wrappingLabelWithString: "")
    private lazy var senderWarningRow: NSStackView = {
        let icon = NSImageView(
            image: NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Warning")
                ?? NSImage())
        icon.contentTintColor = .systemOrange
        icon.setContentHuggingPriority(.required, for: .horizontal)
        let row = NSStackView(views: [icon, senderWarning])
        row.alignment = .firstBaseline
        row.spacing = 6
        row.isHidden = true
        return row
    }()
    let remoteContent = NSTextField(labelWithString: "")
    let sourceButton = NSButton(title: "View Source", target: nil, action: nil)
    let readingViewToggle = NSButton(checkboxWithTitle: "Reading View", target: nil, action: nil)
    let readingNote = NSTextField(wrappingLabelWithString: "")
    let readingView = ReadingView()
    let attachments = NSStackView()
    let plainText = PlainTextReaderView()
    let textScroll = NSScrollView()
    let readingScroll = NSScrollView()
    private let body = NSView()
    private let details = NSStackView()
    /// Draws a message window's header tint (spec/08 Message window
    /// "Tint"); neutral, it draws nothing.
    let backdrop = ReaderBackdropView()
    /// The tint the header shows, if any.
    private(set) var headerTint: MessageWindowTint?
    private let reads = ArchiveViewTasks()
    /// Asks where Save As… puts a file; tests answer for the user.
    lazy var chooseDestination: @MainActor (String) async -> URL? = { [weak self] in
        await self?.askForDestination($0)
    }
    private let memory: ReadingViewMemory
    private let opener: @MainActor (URL) -> Bool
    /// Tests answer a warned link themselves; nil asks the user with a
    /// sheet on this reader's window (`LinkWarningAlert`).
    private let confirmer: (@MainActor (URL, [String]) async -> Bool)?
    /// Where a `mailto:` destination goes: Sweetbriar's own composer,
    /// never the system's default mail app (spec/08 "mailto links").
    private let mailComposer: (@MainActor (URL) -> Bool)?
    /// spec/08's `open_message` span, from a single selection to its body.
    private let latency: LatencyRecorder
    private(set) var html: HTMLReaderView!

    init(
        model: ReaderModel,
        opener: @escaping @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) },
        confirmer: (@MainActor (URL, [String]) async -> Bool)? = nil,
        readResource: @escaping @Sendable (URL) async throws -> Data = { try Data(contentsOf: $0) },
        compileRules: @escaping @MainActor () async throws -> WKContentRuleList = { try await ReaderContentRules.compiled() },
        memory: ReadingViewMemory = ReadingViewMemory(
            source: UnavailableReadingViewMemorySource()
        ),
        appearance: AppearanceModel? = nil,
        latency: LatencyRecorder = .shared,
        mailComposer: (@MainActor (URL) -> Bool)? = nil,
        isRestoring: @escaping @MainActor () -> Bool = { false },
        reportClosingNoteError: @escaping @MainActor (any Error) -> Void = { _ in }
    ) {
        self.model = model
        self.isRestoring = isRestoring
        self.reportClosingNoteError = reportClosingNoteError
        self.appearance = appearance
        self.latency = latency
        self.mailComposer = mailComposer
        self.opener = opener
        self.confirmer = confirmer
        self.memory = memory
        model.prefersReadingView = { address in memory.opensReadingView(from: address) }
        super.init(nibName: nil, bundle: nil)
        html = HTMLReaderView(
            currentTicket: { [weak model] in model?.navigationTicket ?? 0 },
            readResource: readResource, compileRules: compileRules
        )
        html.linkActivated = { [weak self] url in
            guard let self else { return }
            let ticket = model.navigationTicket
            reads.run { await self.activateLink(url, ticket: ticket) }
        }
        html.ruleListUnavailable = { [weak self] ticket in
            self?.reads.run { [weak self] in
                guard let self, !model.showsReadingView,
                      await model.ruleListUnavailable(ticket: ticket) else { return }
                await render()
            }
        }
        html.didShowBody = { [weak self] ticket in
            guard let self, ticket == model.navigationTicket, let id = model.occurrenceID else { return }
            bodyPresented()
            latency.end(.openMessage, key: id, shownIn: html)
        }
        // Every reader takes the size, whichever window changed it:
        // the reader in the main window and the readers in the open
        // message windows show the same text.
        textSizeObserver = NotificationCenter.default.addObserver(
            forName: ReaderTextSize.didChange, object: nil, queue: .main
        ) { [weak self] notification in
            guard let self, let size = notification.object as? CGFloat else { return }
            Task { @MainActor in self.applyTextSize(size) }
        }
        html.loadFailed = { [weak self] ticket, error in
            guard let self, ticket == model.navigationTicket else { return }
            status.stringValue = "Couldn't display the message: \(error.localizedDescription)"
            status.isHidden = false
        }
        readingView.linkActivated = { [weak self] url in
            guard let self else { return }
            let ticket = model.navigationTicket
            reads.run { await self.activateLink(url, ticket: ticket) }
        }
        plainText.linkActivated = { [weak self] url in
            guard let self else { return }
            let ticket = model.navigationTicket
            reads.run { await self.activateWrittenLink(url, ticket: ticket) }
        }
        if appearance != nil { observeAppearance() }
    }

    required init?(coder: NSCoder) { fatalError("ReaderViewController is built in code") }

    /// Recolor the chip when an account's appearance changes.
    private func observeAppearance() {
        withObservationTracking {
            _ = appearance?.appearance
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let message = self.model.currentMessage { self.renderAccountChip(message) }
                self.observeAppearance()
            }
        }
    }

    private func renderAccountChip(_ message: ReaderMessage) {
        accountChip.rootView = AccountChip(
            label: "Received in \(message.accountDisplayName)", accountId: message.accountId,
            appearance: appearance?.appearance, identifier: "readerAccount")
    }

    override func loadView() {
        view = backdrop
        backdrop.headerEnd = details
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        details.orientation = .vertical
        details.alignment = .leading
        details.spacing = 6
        header.isSelectable = true
        // Keeps the header's fonts and colors while text is selected.
        header.allowsEditingTextAttributes = true
        details.addArrangedSubview(header)
        recipientsButton.isBordered = false
        recipientsButton.controlSize = .small
        recipientsButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        recipientsButton.target = self
        recipientsButton.action = #selector(toggleRecipients(_:))
        recipientsButton.setAccessibilityIdentifier("readerRecipients")
        details.addArrangedSubview(recipientsButton)
        senderWarning.setAccessibilityIdentifier("readerSenderWarning")
        details.addArrangedSubview(senderWarningRow)
        details.addArrangedSubview(accountChip)
        details.addArrangedSubview(tagPicker)
        details.addArrangedSubview(noteEditor)
        sourceButton.target = self
        sourceButton.action = #selector(toggleSource)
        readingViewToggle.setAccessibilityIdentifier("readingViewToggle")
        readingViewToggle.target = self
        readingViewToggle.action = #selector(toggleReadingView(_:))
        // The renditions side by side, each one click away (spec/08).
        let renditions = NSStackView(views: [sourceButton, readingViewToggle])
        renditions.orientation = .horizontal
        renditions.spacing = 12
        details.addArrangedSubview(renditions)
        remoteContent.textColor = .secondaryLabelColor
        remoteContent.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        details.addArrangedSubview(remoteContent)
        attachments.orientation = .vertical
        attachments.alignment = .leading
        attachments.spacing = 2
        details.addArrangedSubview(attachments)
        // The leading alignment keeps arranged children at their
        // intrinsic width, and the rows report none: pin the stack to the
        // pane so every row spans its click target.
        attachments.widthAnchor.constraint(equalTo: details.widthAnchor).isActive = true
        readingNote.textColor = .secondaryLabelColor
        readingNote.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        readingNote.isHidden = true
        details.addArrangedSubview(readingNote)
        stack.addArrangedSubview(details)
        stack.addArrangedSubview(status)
        stack.addArrangedSubview(body)
        placeholder.font = .preferredFont(forTextStyle: .title2)
        placeholder.textColor = .secondaryLabelColor
        placeholder.alignment = .center
        placeholder.isSelectable = false
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(placeholder)
        NSLayoutConstraint.activate([
            placeholder.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            placeholder.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
            placeholder.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 20),
            placeholder.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -20),
        ])
        textScroll.hasVerticalScroller = true
        plainText.setAccessibilityIdentifier("readerBody")
        textScroll.documentView = plainText
        plainText.frame = NSRect(x: 0, y: 0, width: 400, height: 0)
        readingScroll.hasVerticalScroller = true
        readingView.setAccessibilityIdentifier("readerReadingView")
        readingScroll.documentView = readingView
        readingView.frame = NSRect(x: 0, y: 0, width: 400, height: 0)
        let panes: [NSView] = [textScroll, html!, readingScroll]
        for pane in panes {
            pane.translatesAutoresizingMaskIntoConstraints = false
            body.addSubview(pane)
            NSLayoutConstraint.activate([
                pane.leadingAnchor.constraint(equalTo: body.leadingAnchor),
                pane.trailingAnchor.constraint(equalTo: body.trailingAnchor),
                pane.topAnchor.constraint(equalTo: body.topAnchor),
                pane.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            ])
        }
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -12),
            body.widthAnchor.constraint(equalTo: stack.widthAnchor),
            header.widthAnchor.constraint(equalTo: stack.widthAnchor),
            details.widthAnchor.constraint(equalTo: stack.widthAnchor),
            tagPicker.widthAnchor.constraint(equalTo: details.widthAnchor),
            noteEditor.widthAnchor.constraint(equalTo: details.widthAnchor),
            noteEditor.heightAnchor.constraint(equalToConstant: 40),
        ])
        body.setContentHuggingPriority(.defaultLow, for: .vertical)
        details.isHidden = true
        status.isHidden = true
        textScroll.isHidden = true
        readingScroll.isHidden = true
        html.isHidden = true
        // The reader's text size, before any message shows.
        applyTextSize(ReaderTextSize.shared.size)
        tagPicker.onAdd = { [weak self] name in self?.setTag(name, applied: true) }
        tagPicker.onRemove = { [weak self] tag in self?.setTag(tag.name, applied: false) }
        noteEditor.onEndEditing = { [weak self] text in self?.saveNote(text) }
        // Space pages the reader in a message window (spec/08); the
        // backdrop is the responder when the body's text or web view
        // does not consume it.
        backdrop.onPage = { [weak self] in self?.page($0) }
    }

    /// Tint the header area for a message window, or return it to
    /// neutral: the backdrop draws the fill and the header's labels take
    /// its foreground (spec/08 Message window "Tint").
    func applyHeaderTint(_ tint: MessageWindowTint?) {
        loadViewIfNeeded()
        guard tint != headerTint else { return }
        headerTint = tint
        backdrop.tint = tint
        header.textColor = tint?.foreground ?? .labelColor
        senderWarning.textColor = tint?.foreground ?? .labelColor
        if let message = model.currentMessage { renderHeader(message) }
        for label in [remoteContent, readingNote] {
            label.textColor = tint?.foreground ?? .secondaryLabelColor
        }
        recipientsButton.contentTintColor = tint?.foreground ?? .secondaryLabelColor
        let title = readingViewToggle.title
        if let tint {
            readingViewToggle.attributedTitle = NSAttributedString(
                string: title,
                attributes: [.foregroundColor: tint.foreground, .font: readingViewToggle.font ?? .systemFont(ofSize: 0)])
        } else {
            readingViewToggle.title = title
        }
    }

    @discardableResult
    func select(_ selection: Set<Int64>, onBodyPresented: (() -> Void)? = nil) -> Task<Void, Never> {
        resetSelection(selection, onBodyPresented: onBodyPresented)
        let ticket = model.navigationTicket
        return reads.run { [self] in
            guard ticket == model.navigationTicket else { return }
            await loadSelection(selection)
        }
    }

    func show(selection: Set<Int64>, onBodyPresented: (() -> Void)? = nil) async {
        resetSelection(selection, onBodyPresented: onBodyPresented)
        await loadSelection(selection)
    }

    private func resetSelection(_ selection: Set<Int64>, onBodyPresented: (() -> Void)?) {
        self.onFirstBodyPresented = selection.count == 1 ? onBodyPresented : nil
        _ = view
        // A different selection drops an unsubmitted tag draft with it.
        if selection.count != 1 || selection.first != model.occurrenceID {
            tagDraftMessageId = nil
            tagPicker.text = ""
        }
        model.clear()
        html.clear(ticket: model.navigationTicket)
        plainText.text = ""
        readingView.clear()
        updateReadingToggle()
        clearReadingNote()
        showsAllRecipients = false
        recipientsButton.isHidden = true
        details.isHidden = true
        textScroll.isHidden = true
        readingScroll.isHidden = true
        html.isHidden = true
        status.isHidden = false
        placeholder.isHidden = true
        guard selection.count == 1, let id = selection.first else {
            latency.cancel(.openMessage)
            status.isHidden = true
            placeholder.stringValue = selection.isEmpty ? "No message selected" : "\(selection.count) messages selected"
            placeholder.isHidden = false
            return
        }
        latency.begin(.openMessage, replacing: id)
        status.stringValue = "Loading message…"
    }

    /// An explicit flag change can arrive before a selection's body loads.
    func cancelBodyPresentationAction() {
        onFirstBodyPresented = nil
    }

    private func bodyPresented() {
        let action = onFirstBodyPresented
        onFirstBodyPresented = nil
        action?()
        // Not for another rendition of the message already shown.
        guard let shown = model.occurrenceID, shown != lastPresentedID else { return }
        model.prepare(occurrenceID: neighbour?(shown, lastPresentedID))
        lastPresentedID = shown
    }

    private func loadSelection(_ selection: Set<Int64>) async {
        guard selection.count == 1, let id = selection.first else {
            model.prepare(occurrenceID: nil)
            return
        }
        guard await model.show(occurrenceID: id) else { return }
        updateReadingToggle()
        clearReadingNote()
        await render()
    }

    /// Scroll the shown body a page, as Space does in the list
    /// (spec/08 "Message window"); nothing when no body is shown.
    func page(_ direction: ReaderPage) {
        if !html.isHidden {
            switch direction {
            case .down: html.webView.scrollPageDown(nil)
            case .up: html.webView.scrollPageUp(nil)
            }
            return
        }
        guard let scroll = [textScroll, readingScroll].first(where: { !$0.isHidden }) else { return }
        Self.page(scroll, direction)
    }

    /// Move `scroll` a visible height less AppKit's page overlap,
    /// within its document, by moving its clip view.
    static func page(_ scroll: NSScrollView, _ direction: ReaderPage) {
        let clip = scroll.contentView
        let visible = clip.bounds
        let step = max(visible.height - scroll.verticalPageScroll, visible.height / 2)
        let bottom = max((scroll.documentView?.frame.height ?? 0) - visible.height, 0)
        let wanted = visible.origin.y + (direction == .down ? step : -step)
        clip.scroll(to: NSPoint(x: visible.origin.x, y: min(max(wanted, 0), bottom)))
        scroll.reflectScrolledClipView(clip)
    }

    /// The subject of the message shown, for a message window's title.
    var shownSubject: String? {
        switch model.state {
        case .plainText(let message, _), .source(let message, _), .html(let message, _):
            message.headers.subject
        default:
            nil
        }
    }

    /// The notes about the open body: whether it is from its sender, and
    /// what was kept from loading.
    private func renderNotes() {
        let failed = model.currentLease?.failedSender
        senderWarning.stringValue = failed.map(Self.senderWarningText) ?? ""
        senderWarningRow.isHidden = failed == nil
        let blocked = model.currentLease?.remoteContentBlocked ?? 0
        remoteContent.stringValue = Self.remoteContentText(blocked)
        remoteContent.isHidden = blocked == 0
    }

    private static func senderWarningText(_ domain: String) -> String {
        "This message may not be from \(domain). Your mail server says it failed that domain's sender check."
    }

    /// "1 remote content item blocked", "3 remote content items blocked".
    private static func remoteContentText(_ blocked: UInt32) -> String {
        "\(blocked) remote content \(blocked == 1 ? "item" : "items") blocked"
    }

    /// View → Bigger Text (⌘+) and Smaller Text (⌘-): the reader's
    /// text size, in points. The size is the user's, not the archive's:
    /// it is kept in the app's defaults and every reader takes it.
    @objc func biggerText(_ sender: Any?) {
        applyTextSize(ReaderTextSize.shared.bigger())
    }

    /// View → Smaller Text (⌘-).
    @objc func smallerText(_ sender: Any?) {
        applyTextSize(ReaderTextSize.shared.smaller())
    }

    /// View → Actual Size (⌃0): the system's own text size again.
    @objc func actualTextSize(_ sender: Any?) {
        applyTextSize(ReaderTextSize.shared.reset())
    }

    /// Show the body at `size`: the plain-text view and the Reading
    /// view take it as their font, the HTML rendition as its zoom.
    func applyTextSize(_ size: CGFloat) {
        plainText.applyTextSize(size)
        readingView.applyTextSize(size)
        html.applyTextSize(size)
    }

    /// View → Message Source answers while a message is shown.
    var canToggleSource: Bool { model.currentMessage != nil }
    var isShowingSource: Bool { model.isShowingSource }
    /// View → Reading View answers when the message has a reading
    /// document, as the toggle does.
    var canToggleReadingView: Bool { model.readingDocument != nil }
    var isShowingReadingView: Bool { model.showsReadingView }

    /// View → Message Source: the View Source button's switch.
    func toggleSourceFromMenu() {
        guard canToggleSource else { return }
        toggleSource()
    }

    /// View → Reading View: the toggle's switch, for this message and,
    /// as the toggle does, its sender.
    func toggleReadingViewFromMenu() {
        guard canToggleReadingView else { return }
        let enabled = !model.showsReadingView
        reads.run { await self.setReadingView(enabled) }
    }

    @objc private func toggleSource() {
        reads.run { await self.setSource(!self.model.isShowingSource) }
    }

    @objc private func toggleReadingView(_ sender: NSButton) {
        // The state at the click: a render may reset the box before the
        // task runs.
        let enabled = sender.state == .on
        reads.run { await self.setReadingView(enabled) }
    }

    func setSource(_ enabled: Bool) async {
        // Revoke WebKit's frame before requesting another rendition.
        html.isHidden = true
        guard await model.showSource(enabled) else { return }
        await render()
    }

    /// Switch the open message between sender layout and the Reading view,
    /// recording the sender when the list accepts it (spec/08). The toggle
    /// applies to this message even when the write fails.
    func setReadingView(_ enabled: Bool) async {
        guard model.readingDocument != nil else { return }
        // The sender of the message the toggle applies to: reader tasks
        // interleave, so another selection may be current after the render.
        let address = ReaderModel.senderAddress(model.currentMessage)
        let ticket = model.navigationTicket
        model.setReadingView(enabled)
        updateReadingToggle()
        clearReadingNote()
        await render()
        guard let address else { return }
        // The sender is remembered either way; a note about it is only
        // shown while its message is still the one on screen.
        var note: String?
        do {
            if enabled {
                if try await memory.addSender(address) == .listFull {
                    note =
                        "The Reading view sender list is full (\(ReadingViewMemory.limit) senders), "
                        + "so this sender was not remembered. The toggle still applies to this message."
                }
            } else {
                try await memory.removeSender(address)
            }
        } catch {
            note = error.localizedDescription
        }
        if let note, ticket == model.navigationTicket { showReadingNote(note) }
    }

    private func updateReadingToggle() {
        readingViewToggle.state = model.showsReadingView ? .on : .off
        readingViewToggle.isEnabled = model.readingDocument != nil
    }

    private func clearReadingNote() {
        readingNote.stringValue = ""
        readingNote.isHidden = true
    }

    private func showReadingNote(_ text: String) {
        readingNote.stringValue = text
        readingNote.isHidden = false
    }

    private var closeRequested = false

    func close() {
        guard !closeRequested else { return }
        cancelBodyPresentationAction()
        prepareNoteForClose()
        closeRequested = true
        tearDown()
    }

    /// Drop a note still being edited, so neither a close nor the
    /// editor's end of editing saves it (`PendingNotes.drop`).
    func dropNoteDraft() {
        noteDraft = nil
    }

    private func tearDown() {
        if let textSizeObserver {
            NotificationCenter.default.removeObserver(textSizeObserver)
            self.textSizeObserver = nil
        }
        reads.retire()
        model.close()
        if isViewLoaded {
            html.clear(ticket: model.navigationTicket)
            plainText.text = ""
            readingView.clear()
        }
    }

    /// Save a note the user typed but has not finished editing. The
    /// only save trigger is `resignFirstResponder`, and AppKit does not
    /// promise to resign the first responder when a pane or a message
    /// window goes away — so without this a note typed into the reader
    /// and then closed is lost. The compose window commits the same way
    /// in `closeAndWait`.
    ///
    /// The save runs outside `reads`: that collection is retired as
    /// this close proceeds, and a cancelled task would drop it.
    /// `closeAndWait` commits and awaits the save before the teardown,
    /// because a task created inside `close` does not start until
    /// `close` has already closed the model.
    func prepareNoteForClose() {
        guard !closeRequested, let noteDraft, noteEditor.isEditing, !isRestoring() else { return }
        let messageID = noteDraft.messageId
        let text = noteEditor.text
        let confirmed = noteDraft.note ?? ""
        guard text != confirmed else { return }
        // Made before the task: `close` closes the model before the task
        // runs, and a write through the closed model would be skipped.
        let write = model.closingNoteWrite(text, messageID: messageID)
        noteSent = (messageID, text)
        // The editor's own end-editing saves through `saveNote`; this
        // covers a first responder that does not resign at all, and is
        // idempotent so a second call — the retirement's `close`, then
        // its `closeAndWait` — writes nothing.
        self.noteDraft?.note = text
        closingGeneration &+= 1
        let generation = closingGeneration
        let reportClosingNoteError = reportClosingNoteError
        closingNote = Task { @MainActor [weak self] in
            do {
                try await write()
            } catch {
                if !Task.isCancelled { reportClosingNoteError(error) }
                // The pane is on its way out; put the last note the
                // store confirmed back, so a later open does not show
                // text the store never took. Only for the message this
                // task was about: a newer commit owns the state now.
                guard let self, self.noteDraft?.messageId == messageID else { return }
                self.noteSent = (messageID, confirmed)
                self.noteDraft?.note = confirmed
            }
            // A commit made while this one was in flight owns the slot.
            if let self, self.closingGeneration == generation {
                self.closingNote = nil
            }
        }
    }

    /// The note save a close started, while it runs: a message window
    /// goes away at once, and `MessageWindows` keeps its save for the
    /// retirement to await or restore admission to cancel.
    var noteSaveInFlight: Task<Void, Never>? { closingNote }

    func closeAndWait() async {
        cancelBodyPresentationAction()
        // Commit and await the save before the teardown below: a task
        // created in `close` does not start until this returns, by
        // which time `model.close()` has already run. The teardown
        // doesn't commit again: a save that failed has put the
        // confirmed note back, and another commit would start a write
        // nothing awaits.
        prepareNoteForClose()
        closeRequested = true
        await closingNote?.value
        tearDown()
        await reads.waitForRetirement()
    }

    /// Rebuild the reader for the model's current state. Internal so the
    /// app-hosted tests can drive a metadata refresh directly.
    func render() async {
        if case .empty = model.state { return }
        _ = view
        let ticket = model.navigationTicket
        let message = model.currentMessage
        let unchangedHTML: Bool
        switch model.state {
        case .html(_, let rendition):
            unchangedHTML = message?.messageId == shownMessageID
                && rendition.token == shownRenditionToken
                && !model.isShowingSource && !model.showsReadingView
                // A failed load leaves the web view hidden; reusing it
                // would show a blank pane and hide the error.
                && !html.webView.isHidden
        default:
            unchangedHTML = false
        }
        if unchangedHTML {
            status.isHidden = true
            details.isHidden = false
            if let message {
                renderHeader(message)
                renderAccountChip(message)
                sourceButton.title = model.isShowingSource ? "Sender Layout" : "View Source"
                renderNotes()
                renderMetadata(message)
                rebuildAttachments()
            }
            html.isHidden = false
            noteOpen(showingReading: false)
            return
        }
        shownMessageID = nil
        shownRenditionToken = nil
        html.clear(ticket: ticket)
        html.isHidden = true
        textScroll.isHidden = true
        readingScroll.isHidden = true
        status.isHidden = true
        details.isHidden = message == nil
        if let message {
            renderHeader(message)
            renderAccountChip(message)
            sourceButton.title = model.isShowingSource ? "Sender Layout" : "View Source"
            renderNotes()
            renderMetadata(message)
            rebuildAttachments()
        }
        // The Reading view replaces the body rendition while both are
        // kept; source always wins, and a failed load has no message.
        if model.showsReadingView, !model.isShowingSource, model.currentMessage != nil,
           let document = model.readingDocument {
            readingView.show(document)
            readingScroll.isHidden = false
            bodyPresented()
            noteOpen(showingReading: true)
            return
        }
        switch model.state {
        case .html(_, let rendition):
            html.isHidden = false
            shownMessageID = message?.messageId
            shownRenditionToken = rendition.token
            noteOpen(showingReading: false)
            // The navigation (or its replacement) owns the pane after this await.
            await html.show(rendition, ticket: ticket)
            return
        case .plainText(_, let text):
            plainText.mode = .text
            plainText.text = text
            textScroll.isHidden = false
            bodyPresented()
        case .source(_, let text):
            plainText.mode = .source
            plainText.text = text
            textScroll.isHidden = false
            bodyPresented()
        case .unavailable(let error): showError(error)
        case .failed(let error): showError(error)
        case .loading:
            status.stringValue = "Loading message…"
            status.isHidden = false
        case .empty: break
        }
        noteOpen(showingReading: false)
    }

    /// Refresh the header, chip, tags, note and attachment list after a
    /// metadata write. A tag or note write keeps the same body rendition,
    /// so a full `render()` would clear and re-show the body, flicker,
    /// reset its scroll offset and decode inline images again.
    private func renderMetadataOnly() {
        guard let message = model.currentMessage else { return }
        renderHeader(message)
        renderAccountChip(message)
        sourceButton.title = model.isShowingSource ? "Sender Layout" : "View Source"
        renderNotes()
        renderMetadata(message)
        rebuildAttachments()
    }

    /// spec/08 "Latency log": the body a selection opened is on screen,
    /// or this open won't show one. An open that waits for Proton to
    /// fetch the body isn't a cached open, so it isn't recorded.
    private func noteOpen(showingReading: Bool) {
        guard let id = model.occurrenceID else { return }
        // `open_body` fetches a body that wasn't on this Mac (spec/07):
        // this open waited for Proton.
        if let message = shownMessage, message.bodyAvailability != .acquired {
            latency.cancel(.openMessage, key: id)
            return
        }
        switch model.state {
        case .html where !showingReading:
            // WebKit shows it when the navigation finishes (`didShowBody`).
            break
        case .html:
            latency.end(.openMessage, key: id, shownIn: readingScroll)
        case .plainText:
            latency.end(.openMessage, key: id, shownIn: showingReading ? readingScroll : textScroll)
        case .loading, .empty:
            break
        case .source, .unavailable, .failed:
            latency.cancel(.openMessage, key: id)
        }
    }

    /// The message whose body or source is shown, as it was before the
    /// open.
    private var shownMessage: ReaderMessage? {
        switch model.state {
        case .html(let message, _), .plainText(let message, _), .source(let message, _): message
        case .empty, .loading, .unavailable, .failed: nil
        }
    }

    private func renderHeader(_ message: ReaderMessage) {
        let limit = showsAllRecipients ? nil : Self.collapsedRecipientLimit
        header.attributedStringValue = Self.headerText(
            message, primary: headerTint?.foreground ?? .labelColor,
            secondary: headerTint?.foreground.withAlphaComponent(0.75) ?? .secondaryLabelColor,
            recipientLimit: limit)
        recipientsButton.isHidden = !Self.hidesRecipients(message)
        recipientsButton.title = showsAllRecipients ? "Show Fewer" : "Show All Recipients"
        let total = message.headers.to.count + message.headers.cc.count
        recipientsButton.setAccessibilityLabel(
            showsAllRecipients ? "Show fewer recipients" : "Show all \(total) recipients")
    }

    @objc private func toggleRecipients(_ sender: NSButton) {
        showsAllRecipients.toggle()
        if let message = model.currentMessage { renderHeader(message) }
    }

    /// Whether the header hides recipients of `message` until they are
    /// shown all; the button shows for such a message in either state.
    static func hidesRecipients(_ message: ReaderMessage) -> Bool {
        hiddenRecipients(in: message, limit: collapsedRecipientLimit) > 0
    }

    /// How many recipients `limit` leaves out of the header.
    static func hiddenRecipients(in message: ReaderMessage, limit: Int?) -> Int {
        let to = message.headers.to.count
        let cc = message.headers.cc.count
        guard let limit else { return 0 }
        return to > limit ? to + cc - limit : max(0, cc - limit)
    }

    /// The header as Mail lays it out: the subject in bold, then From
    /// with the sender's name in bold, To, Cc when there is one, and the
    /// date, their labels and addresses muted. Addresses stay visible:
    /// a name alone could pass for anyone.
    /// With `recipientLimit`, a line naming more recipients shows its
    /// first `limit` and "and K more"; a `to` line that hides names
    /// hides the `cc` line too, so the body starts within the first
    /// screen (spec/08 "Header area").
    static func headerText(
        _ message: ReaderMessage, primary: NSColor = .labelColor,
        secondary: NSColor = .secondaryLabelColor, recipientLimit: Int? = nil
    ) -> NSAttributedString {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let bold = NSFont.boldSystemFont(ofSize: NSFont.systemFontSize)
        let title = NSFont.boldSystemFont(ofSize: NSFont.preferredFont(forTextStyle: .title3).pointSize)
        let text = NSMutableAttributedString()
        func append(_ string: String, _ font: NSFont, _ color: NSColor) {
            text.append(NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color]))
        }
        func line(_ label: String, _ values: [ReaderAddress], names: NSFont, hidden: Int = 0) {
            guard !values.isEmpty else { return }
            append("\n\(label) ", font, secondary)
            for (index, value) in values.enumerated() {
                if index > 0 { append(", ", font, primary) }
                switch (value.name, value.address) {
                case (let name?, let address?):
                    append(name, names, primary)
                    append(" <\(address)>", font, secondary)
                case (let name?, nil): append(name, names, primary)
                case (nil, let address?): append(address, names, primary)
                case (nil, nil): append("Unknown", names, primary)
                }
            }
            if hidden > 0 {
                if !values.isEmpty { append(", ", font, primary) }
                append("and \(hidden.formatted()) more", font, secondary)
            }
        }
        let subject = message.headers.subject?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        append(subject.isEmpty ? "(No Subject)" : subject, title, primary)
        line("From:", message.headers.from, names: bold)
        if let recipientLimit {
            let to = message.headers.to
            let cc = message.headers.cc
            let toHidden = to.count > recipientLimit ? to.count + cc.count - recipientLimit : 0
            line("To:", Array(to.prefix(recipientLimit)), names: font, hidden: toHidden)
            if toHidden == 0 {
                line("Cc:", Array(cc.prefix(recipientLimit)), names: font,
                     hidden: max(0, cc.count - recipientLimit))
            }
        } else {
            line("To:", message.headers.to, names: font)
            line("Cc:", message.headers.cc, names: font)
        }
        if let timestamp = message.headers.date {
            let seconds = Duration.milliseconds(timestamp) / .seconds(1)
            let date = Date(timeIntervalSince1970: seconds).formatted(date: .abbreviated, time: .shortened)
            append("\n\(date)", font, secondary)
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.paragraphSpacing = 2
        text.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: text.length))
        return text
    }

    /// The message the tag field's unsubmitted draft belongs to.
    private var tagDraftMessageId: Int64?

    /// Show the message's tags and note; the editor keeps the user's
    /// text while it is being edited. A draft typed on another message
    /// does not follow the selection: the field clears when the
    /// selection changes (even to another occurrence of the same
    /// message) or the shown message changes; only re-showing the
    /// identical selection keeps it.
    private func renderMetadata(_ message: ReaderMessage) {
        if tagDraftMessageId != message.messageId { tagPicker.text = "" }
        tagDraftMessageId = message.messageId
        tagPicker.configure(tags: message.tags)
        if noteEditor.isEditing {
            // Navigation moved on mid-edit: save to the edited message.
            guard let draft = noteDraft, draft.messageId != message.messageId else { return }
            saveNote(noteEditor.text)
        }
        noteEditor.text = message.note ?? ""
        noteDraft = (message.messageId, message.note)
    }

    /// Apply or remove a tag on the message shown at the click; the
    /// reader re-renders on success and shows the error without
    /// changing the shown tags.
    private func setTag(_ name: String, applied: Bool) {
        guard let occurrenceID = model.occurrenceID, let messageID = model.currentMessage?.messageId
        else { return }
        let ticket = model.navigationTicket
        reads.run { [weak self] in
            guard let self else { return }
            do {
                try await self.model.setTag(
                    name, applied: applied, occurrenceID: occurrenceID, messageID: messageID
                )
                guard ticket == self.model.navigationTicket else { return }
                self.renderMetadataOnly()
            } catch {
                guard ticket == self.model.navigationTicket else { return }
                self.showError(error)
            }
        }
    }

    /// Save the note on end-editing; empty text clears it (spec/07).
    /// The message is the one the editor was filled for. A failure
    /// restores the shown note and shows even after navigation.
    private func saveNote(_ text: String) {
        guard let message = noteDraft else { return }
        let ticket = model.navigationTicket
        let sent = noteSent?.messageID == message.messageId ? noteSent?.text : nil
        let previous = sent ?? message.note ?? ""
        guard text != previous else { return }
        noteSent = (message.messageId, text)
        reads.run { [weak self] in
            guard let self else { return }
            do {
                try await self.model.setNote(text, messageID: message.messageId)
                guard ticket == self.model.navigationTicket else { return }
                self.renderMetadataOnly()
            } catch {
                // The attempted text was never stored, so a later save of the
                // same message must not treat it as the confirmed note.
                if self.noteSent?.messageID == message.messageId, self.noteSent?.text == text {
                    self.noteSent = (message.messageId, previous)
                }
                // A newer selection owns the status line and the editor; its
                // error must not surface over this message.
                guard ticket == self.model.navigationTicket else { return }
                if self.noteDraft?.messageId == message.messageId { self.noteEditor.text = previous }
            // The shown message may have changed while the save ran;
            // its error belongs to the old selection, not the new one.
            guard ticket == self.model.navigationTicket else { return }
                self.showError(error)
            }
        }
    }

    private func rebuildAttachments() {
        for item in attachments.arrangedSubviews {
            attachments.removeArrangedSubview(item)
            item.removeFromSuperview()
        }
        for attachment in model.manifest?.attachments ?? [] {
            let row = AttachmentRowView()
            row.configure(AttachmentRowViewModel(attachment: attachment))
            row.setAccessibilityIdentifier("attachment-\(attachment.partID)")
            row.translatesAutoresizingMaskIntoConstraints = false
            attachments.addArrangedSubview(row)
            // A vertical stack keeps an arranged row's intrinsic width;
            // the row spans the pane so the whole line is a click target.
            row.widthAnchor.constraint(equalTo: attachments.widthAnchor).isActive = true
            let partID = attachment.partID
            row.onOpen = { [weak self] in
                guard let self else { return }
                self.reads.run { await self.activateAttachment(partID) }
            }
            let name = attachment.displayName
            row.onSave = { [weak self] in
                guard let self else { return }
                Task { await self.saveAttachment(partID, named: name) }
            }
        }
        attachments.isHidden = attachments.arrangedSubviews.isEmpty
    }

    func activateAttachment(_ partID: String) async {
        let ticket = model.navigationTicket
        do {
            guard let url = try await model.openAttachment(partID: partID), ticket == model.navigationTicket else { return }
            if !opener(url) { showError(URLError(.cannotOpenFile)) }
        } catch {
            guard ticket == model.navigationTicket else { return }
            showError(error)
        }
    }

    /// Save As…: ask where, then copy the attachment there. Only the
    /// copy belongs to `reads`: a quit waits for it, never for the panel.
    func saveAttachment(_ partID: String, named name: String) async {
        let ticket = model.navigationTicket
        guard let destination = await chooseDestination(Self.fileName(name)),
            ticket == model.navigationTicket
        else { return }
        await reads.run { [self] in
            do {
                try await model.saveAttachment(partID: partID, to: destination)
            } catch {
                // Said even when another message is shown by now.
                showError(error)
            }
        }.value
    }

    /// The sender's name for a file, as the save panel can offer it: no
    /// path separators, and not hidden by a leading dot.
    static func fileName(_ name: String) -> String {
        let flat = name.map { "/:".contains($0) ? "-" : String($0) }.joined()
        let shown = String(flat.drop { $0 == "." || $0.isWhitespace })
        return shown.isEmpty ? "Attachment" : shown
    }

    private func askForDestination(_ name: String) async -> URL? {
        guard let window = view.window, window.attachedSheet == nil else { return nil }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.canCreateDirectories = true
        return await panel.beginSheetModal(for: window) == .OK ? panel.url : nil
    }

    /// Called only by a pane's current, user-activated link policy.
    func activateLink(_ url: URL, ticket: UInt64) async {
        // Both renditions share one click rule: the manifest lists the
        // current message's destinations and their warnings. Without one,
        // no Reading-view destination was recorded, so nothing admits.
        guard ticket == model.navigationTicket,
            model.manifest != nil || (model.showsReadingView && model.readingDocument != nil),
            let manifest = model.manifest ?? Self.emptyManifest
        else { return }
        await follow(ReaderLinkDecision.decide(url, manifest: manifest), ticket: ticket)
    }

    /// The same for an address the plain-text body spells out. No manifest
    /// lists it; the text on screen is its record.
    func activateWrittenLink(_ url: URL, ticket: UInt64) async {
        guard ticket == model.navigationTicket, plainText.mode == .text else { return }
        await follow(ReaderLinkDecision.decide(writtenOut: url), ticket: ticket)
    }

    private func follow(_ decision: ReaderLinkDecision, ticket: UInt64) async {
        switch decision {
        case .refuse: return
        case .open(let destination):
            openDestination(destination, ticket: ticket)
        case .confirm(let destination, let reasons):
            let confirmed = if let confirmer {
                await confirmer(destination, reasons)
            } else {
                await LinkWarningAlert.confirm(destination, reasons: reasons, in: view.window)
            }
            guard confirmed, ticket == model.navigationTicket else { return }
            openDestination(destination, ticket: ticket)
        }
    }

    /// An admitted destination's last step. A `mailto:` one opens
    /// Sweetbriar's composer, which reports its own refusal; any other
    /// goes to the system's default app.
    private func openDestination(_ destination: URL, ticket: UInt64) {
        guard ticket == model.navigationTicket else { return }
        guard destination.scheme?.lowercased() == "mailto" else {
            if !opener(destination) { showError(URLError(.badURL)) }
            return
        }
        guard let mailComposer else {
            showError(
                CoreFailure.unavailable(reason: "Email links can't open from this window."))
            return
        }
        _ = mailComposer(destination)
    }

    private func showError(_ error: any Error) {
        status.stringValue = error.localizedDescription
        status.isHidden = false
    }

    /// A body lease without a manifest records no destinations; a
    /// Reading-view click is refused against it rather than guessed.
    private static let emptyManifest = try? RenditionManifest.parse(
        Data(#"{"v":1,"resources":[],"links":[],"attachments":[]}"#.utf8)
    )
}

/// The default for controllers built without the app's shared owner:
/// senders cannot be remembered, so a write reports an error and the
/// toggle stays local to the open message.
private final class UnavailableReadingViewMemorySource: ReadingViewMemorySource {
    func readingViewSenders() async throws -> [String] {
        throw CoreFailure.unavailable(reason: "No Reading view sender list is installed.")
    }

    func setReadingViewSenders(_ senders: [String]) async throws -> Receipt {
        throw CoreFailure.unavailable(reason: "No Reading view sender list is installed.")
    }
}
