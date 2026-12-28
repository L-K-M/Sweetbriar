import AppKit
import Observation
import SweetbriarBridge

/// What a compose window opens on, which decides where typing starts.
enum ComposeOpening: Equatable {
    /// A draft written before.
    case stored
    /// An empty message, or one a mailto link fills in.
    case newMessage
    /// A reply or reply-all the core just wrote the quote for.
    case reply
    /// A forward the core just wrote; it has no recipients yet.
    case forward

    init(_ source: DraftSource) {
        switch source {
        case .new: self = .newMessage
        case .reply, .replyAll: self = .reply
        case .forward: self = .forward
        }
    }

    var startsInRecipients: Bool { self == .newMessage || self == .forward }
    var quotesOriginal: Bool { self == .reply || self == .forward }
    /// A mailto link writes its fields as the draft's first revision
    /// before the window opens; that new-message revision still takes
    /// the catalog's default route once, unlike a stored draft.
    var appliesNewMessageDefault: Bool { self == .newMessage }
}

/// One draft's text editor. Other revision fields remain owned by DraftModel;
/// text edits never reconstruct recipients, routing or attachment references.
@MainActor
final class ComposeWindowController: NSWindowController, NSWindowDelegate, NSTextFieldDelegate,
    NSTextViewDelegate
{
    let model: DraftModel
    let textView = ComposerTextView()
    let subjectField = NSTextField()
    let toRecipients: RecipientField
    let ccRecipients: RecipientField
    let bccRecipients: RecipientField
    private var recipientFields: [RecipientField] { [toRecipients, ccRecipients, bccRecipients] }
    let statusLabel = NSTextField(wrappingLabelWithString: "Loading draft…")
    let cueStatusLabel = NSTextField(wrappingLabelWithString: "")
    let identityStrip = IdentityStripAccessory(nibName: nil, bundle: nil)
    private let appearance: AppearanceModel?
    private let cue: ComposeCueModel?
    private var announceRoute: @MainActor (String) -> Void
    private let modeControl = NSSegmentedControl(
        labels: ["Plain", "Markdown"], trackingMode: .selectOne,
        target: nil, action: nil)
    private let saveButton = NSButton(title: "Save", target: nil, action: nil)
    private let retryDraftButton = NSButton(title: "Retry Draft", target: nil, action: nil)
    let sendButton = NSButton(title: "Send", target: nil, action: nil)
    /// The times Send Later offers, built as its menu opens.
    let sendLaterButton = NSPopUpButton(frame: .zero, pullsDown: true)
    /// The sheet that asks for a time, while it is up.
    private(set) var sendLaterAlert: NSAlert?
    private let undoSendButton = NSButton(title: "Undo Send", target: nil, action: nil)
    let openOutBoxButton = NSButton(title: "Open Out Box", target: nil, action: nil)
    private let sendStatusLabel = NSTextField(wrappingLabelWithString: "")
    private lazy var sendBar: NSStackView = {
        let bar = NSStackView(views: [sendStatusLabel, undoSendButton, openOutBoxButton])
        bar.spacing = 8
        bar.isHidden = true
        return bar
    }()
    private let abandonButton = NSButton(title: "Close Without Saving…", target: nil, action: nil)
    let keepBothButton = NSButton(title: "Keep Both", target: nil, action: nil)
    /// Opens a Keep Both copy (the window owner's `openCopy`).
    typealias OpenCopy = @MainActor (DraftSource, DraftContent, String, String) async throws -> Void
    private let openCopy: OpenCopy?
    /// A Keep Both whose create or save began: its exact keys and content
    /// are kept for an explicit retry, and the editor stays frozen.
    private struct KeepBothIntent {
        let source: DraftSource
        let content: DraftContent
        let createKey: String
        let saveKey: String
    }
    private var keepBothIntent: KeepBothIntent?
    private(set) var keepingBoth: Task<Void, Never>?
    private(set) var keepBothFailure: (any Error)?
    private lazy var autosave = DraftAutosave(
        model: model,
        prepareForSave: { [weak self] in
            guard let self else { return .refused }
            if self.hasMarkedInput {
                self.autosaveDeferredByMarkedInput = true
                return .refused
            }
            return await self.prepareRecipients()
        })
    private var autosaveDeferredByMarkedInput = false
    private let canWrite: @MainActor () -> Bool
    private let catalogSource: any ComposeCatalogSource
    /// Names the account a reply's original arrived in; nil shows no
    /// reply line.
    private let replyAccountSource: (any ReplyAccountSource)?
    /// The reply line's account: its id and, once read, its name.
    private var replyAccountId: String?
    private var replyAccountName: String?
    private var replyAccountTask: Task<Void, Never>?
    /// "Reply to a message received in" and that account's chip, under
    /// the header (spec/08 "Reply line").
    let replyLine = ComposeReplyLine(frame: .zero)
    /// Color Wash's gradient behind everything below the header.
    let washView = ComposeWashView(frame: .zero)
    let editorScroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 640, height: 340))
    /// The header rows' labels, which take the strip foreground on the
    /// wash's strip fill.
    private var headerLabels: [NSTextField] = []
    /// Where the wash begins: under Subject, or under the reply line
    /// while it shows.
    private var washBelowSubject: NSLayoutConstraint?
    private var washBelowReplyLine: NSLayoutConstraint?
    /// The neutral plate every warning banner draws in a tinted mode.
    private var bannerPlate: CGColor?
    /// What Send shows now; nil is the plain Send.
    private(set) var sendAsAccount: ComposeCuePresentation.SendAsAccount?
    /// The header rows and the editor, hidden while a send-off covers
    /// them.
    private var contentStack: NSStackView?
    /// The envelope a held send shows in place of the frozen editor
    /// (docs/design/postmark.md); nil while there is none.
    private(set) var sendOff: SendOffView?
    /// The envelope is unfolding or leaving; no new one starts meanwhile.
    private var sendOffIsLeaving = false
    /// What had the keyboard when Send was asked for, and what was
    /// selected there if it was a field; Undo Send gives both back.
    private weak var sendOffFocus: NSView?
    private var sendOffSelection: NSRange?
    /// Reduce Motion, read when a send-off begins; tests replace it.
    var reduceMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    /// The recipient check (spec/08 "Recipient check"): its source, the
    /// current revision's answer, a banner per blocked recipient and the
    /// not-ready note.
    private let fenceSource: (any RecipientFenceSource)?
    let recipientFence = RecipientFenceModel()
    let recipientFenceBanners = NSStackView()
    let recipientCheckNote = NSTextField(wrappingLabelWithString: RecipientFencePresentation.notReady)
    /// How often the window rereads the check while it has recipients:
    /// sender history and readiness change without a compose event.
    var fenceRereadInterval: Duration = .seconds(30)
    private var fenceReread: Task<Void, Never>?
    private var mailArrivalObserver: (any NSObjectProtocol)?
    /// Allow's confirmation, while it shows.
    private(set) var allowAlert: NSAlert?
    /// Increase Contrast and Reduce Transparency, read on each render;
    /// tests replace it (spec/08 "Fallbacks").
    var displayOptions: () -> (increaseContrast: Bool, reduceTransparency: Bool) = {
        (
            NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast,
            NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        )
    } {
        didSet { renderChrome() }
    }
    private var displayOptionsObserver: (any NSObjectProtocol)?
    private let preferredAccountId: String?
    private let opening: ComposeOpening
    private let sendSource: (any SendSource)?
    private let sendSettingsSource: (any SendSafetySettingsSource)?
    private let pasteSource: (any PasteConversionSource)?
    private let pasteboard: NSPasteboard
    /// Paste as Markdown's open sheet and its conversion, if any.
    private(set) var pasteSheet: PasteMarkdownSheet?
    private var pasteConversion: Task<Void, Never>?
    /// Built once, from the sources this archive actually offers; nil
    /// keeps Send disabled.
    private(set) lazy var sendModel: ComposeSendModel? = {
        guard let sendSource, let sendSettingsSource else { return nil }
        return ComposeSendModel(
            source: sendSource, settingsSource: sendSettingsSource, draftId: model.draftId,
            canBegin: { [weak self] in
                guard let self else { return false }
                return !self.hasMarkedInput
            },
            settlePendingSave: { [weak self] in
                guard let self else { return nil }
                return try await self.settlePendingSaveForSend()
            },
            closeAfterHold: { [weak self] in
                // Claim the envelope before the state change is observed,
                // so it leaves instead of unfolding.
                let leaving = self?.beginSendOffDeparture()
                Task { @MainActor [weak self] in
                    await leaving?.depart()
                    guard let self else { return }
                    // A close that fails keeps the window: show it again,
                    // whether or not its envelope had room to leave.
                    if !(await closeAndWait()), let overlay = sendOff {
                        removeSendOff(overlay, cancelled: false)
                    }
                }
            },
            confirmCrossAccount: { [weak self] notice in
                await self?.confirmCrossAccountSend(notice) ?? false
            },
            isCrossAccountAcknowledged: { [weak self] ack in
                self?.crossAccount.isAcknowledged(ack) == true
            })
    }()
    private(set) lazy var identityControls: ComposeIdentityControls = {
        guard let window else { preconditionFailure("the compose window is installed before its controls") }
        return ComposeIdentityControls(
            draft: model, source: catalogSource, preferredAccountId: preferredAccountId,
            quotesOriginal: opening.quotesOriginal,
            appliesNewMessageDefault: opening.appliesNewMessageDefault,
            textView: textView, window: window,
            editable: { [weak self] in self?.canChangeIdentity == true },
            inputReady: { [weak self] in self?.identityInputReady == true },
            prepareInput: { [weak self] in await self?.prepareIdentityInput() ?? false },
            changed: { [weak self] in self?.identityChanged($0) })
    }()
    let publications: DraftAttachmentPublications
    /// This window's cross-account banner state (spec/08 "Cross-account
    /// check"): the current revision's notice and its memory-only
    /// acknowledgements, shared with Send's confirmation.
    let crossAccount = CrossAccountBannerModel()
    private let crossAccountLabel = NSTextField(wrappingLabelWithString: "")
    /// A warning symbol in the label color: no account's hue (spec/08).
    private let crossAccountSymbol = NSImageView(
        image: NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Warning")
            ?? NSImage())
    private let crossAccountUseButton = NSButton(title: "", target: nil, action: nil)
    private let crossAccountKeepButton = NSButton(title: "", target: nil, action: nil)
    private(set) lazy var crossAccountBannerView: NSStackView = {
        crossAccountLabel.textColor = .labelColor
        crossAccountLabel.setAccessibilityIdentifier("crossAccountBannerLabel")
        crossAccountSymbol.contentTintColor = .labelColor
        crossAccountSymbol.setAccessibilityIdentifier("crossAccountBannerSymbol")
        crossAccountSymbol.setContentHuggingPriority(.required, for: .horizontal)
        crossAccountUseButton.target = self
        crossAccountUseButton.action = #selector(useCrossAccountSource)
        crossAccountUseButton.setAccessibilityIdentifier("crossAccountUse")
        crossAccountKeepButton.target = self
        crossAccountKeepButton.action = #selector(keepCrossAccountRoute)
        crossAccountKeepButton.setAccessibilityIdentifier("crossAccountKeep")
        let stack = NSStackView(
            views: [crossAccountSymbol, crossAccountLabel, crossAccountUseButton, crossAccountKeepButton])
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.alignment = .centerY
        stack.setAccessibilityIdentifier("crossAccountBanner")
        stack.edgeInsets = Self.bannerInsets
        crossAccountLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        stack.isHidden = true
        return stack
    }()
    private(set) lazy var attachmentControls: ComposeAttachmentControls = {
        guard let window else { preconditionFailure("the compose window is installed before its controls") }
        return ComposeAttachmentControls(
            model: model, publications: publications, window: window,
            admitted: { [weak self] in self?.canAttach == true },
            changed: { [weak self] in self?.attachmentsChanged() },
            breakCoalescing: { [weak self] in self?.textView.breakUndoCoalescing() },
            inlineAdmitted: { [weak self] in self?.textView.canInsertMarkdown == true },
            // A body out in an external editor would be overwritten by its
            // read-back, so an image arriving then fails its row.
            inlineJoinable: { [weak self] in
                guard let self else { return false }
                return externalEdit == nil && textView.takesAdmittedImageReference
            },
            insertReference: { [weak self] reference in
                guard let self, externalEdit == nil else { return false }
                return textView.insertAdmittedImageReference(reference)
            })
    }()
    private var loadTask: Task<Void, Never>?
    private var closing: Task<Bool, Never>?
    private var closeIntent: CloseMode?
    /// A send's settle in flight. Close awaits it before its own flush and
    /// fences: a close that waits on the send's save wakes first (Swift
    /// resumes the later waiter first) and would otherwise stop the
    /// autosave before the send reads that save's acknowledgement.
    private var sendSettle: Task<String?, any Error>?
    private var abandonAlert: NSAlert?
    /// Where external edits go and what opens them; nil offers none.
    private let externalEditor: ExternalEditor?
    /// The body out in an external editor, if any.
    private(set) var externalEdit: ExternalEdit?
    /// Close's or quit's settling of `externalEdit`, shared by callers.
    private var externalSettle: Task<Bool, Never>?
    /// The discard question an invalid final read asks, while it is up.
    private(set) var externalDiscardAlert: NSAlert?
    private let externalEditLabel = NSTextField(wrappingLabelWithString: "")
    private let externalEditDoneButton = NSButton(title: "Done", target: nil, action: nil)
    private(set) lazy var externalEditBanner: NSStackView = {
        externalEditLabel.setAccessibilityIdentifier("externalEditBannerLabel")
        externalEditDoneButton.target = self
        externalEditDoneButton.action = #selector(externalEditDone(_:))
        externalEditDoneButton.setAccessibilityIdentifier("externalEditDone")
        let stack = NSStackView(views: [externalEditLabel, externalEditDoneButton])
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.alignment = .centerY
        stack.setAccessibilityIdentifier("externalEditBanner")
        stack.edgeInsets = Self.bannerInsets
        externalEditLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        stack.isHidden = true
        return stack
    }()
    /// Send's cross-account confirmation, while its sheet is up: the
    /// window's close ends it and cancels the send. The flag fences the
    /// handler and the close against resuming the continuation twice.
    private var crossAccountConfirmation: (
        alert: NSAlert, continuation: CheckedContinuation<Bool, Never>)?
    private var crossAccountConfirmationResumed = false
    /// The open question about a missing attachment, and its answer: this
    /// window doesn't ask again.
    private(set) var attachmentQuestion: NSAlert?
    private var sendsWithoutAttachment = false
    var isClosing: Bool { closeIntent != nil }
    private var finished = false
    /// A quit waits for this window's send and takes no questions.
    private var isQuitting = false
    var onClosed: (@MainActor () -> Void)?
    /// Open the Out Box after a scheduled send whose window stayed up.
    var onOpenOutBox: (@MainActor () -> Void)?

    init(
        source: any DraftStore & RecipientSource & ComposeCatalogSource, draftId: String,
        preferredAccountId: String? = nil, appearance: AppearanceModel? = nil, cue: ComposeCueModel? = nil,
        canWrite: @escaping @MainActor () -> Bool = { true },
        openCopy: OpenCopy? = nil,
        sendSource: (any SendSource)? = nil,
        settingsSource: (any SendSafetySettingsSource)? = nil,
        pasteSource: (any PasteConversionSource)? = nil,
        pasteboard: NSPasteboard = .general,
        externalEditor: ExternalEditor? = nil,
        replyAccountSource: (any ReplyAccountSource)? = nil,
        fenceSource: (any RecipientFenceSource)? = nil,
        opening: ComposeOpening = .stored,
        onOpenOutBox: (@MainActor () -> Void)? = nil,
        announceRoute: @escaping @MainActor (String) -> Void = { message in
            NSAccessibility.post(
                element: NSApp!, notification: .announcementRequested,
                userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        }
    ) {
        self.appearance = appearance
        self.cue = cue
        self.announceRoute = announceRoute
        self.canWrite = canWrite
        self.openCopy = openCopy
        self.sendSource = sendSource
        self.sendSettingsSource = settingsSource
        self.pasteSource = pasteSource
        self.pasteboard = pasteboard
        self.externalEditor = externalEditor
        self.replyAccountSource = replyAccountSource
        self.fenceSource = fenceSource
        self.onOpenOutBox = onOpenOutBox
        catalogSource = source
        self.preferredAccountId = preferredAccountId
        self.opening = opening
        let policy = ComposeSavePolicy(source: source, canWrite: canWrite)
        model = DraftModel(source: policy, draftId: draftId)
        publications = DraftAttachmentPublications(model: model, source: policy)
        toRecipients = RecipientField(label: "To", source: source)
        ccRecipients = RecipientField(label: "Cc", source: source)
        bccRecipients = RecipientField(label: "Bcc", source: source)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 630),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.title = "New Message"
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 600, height: 430)
        window.setAccessibilityIdentifier("compose-\(draftId)")
        window.identifier = ComposeRestoration.windowIdentifier
        window.restorationClass = ComposeRestoration.self
        window.isRestorable = true
        super.init(window: window)
        window.delegate = self
        window.addTitlebarAccessoryViewController(identityStrip)
        identityStrip.strip.appearanceDidChange = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !finished else { return }
                renderChrome()
            }
        }
        buildContent(window)
        if opening.startsInRecipients { window.initialFirstResponder = toRecipients.control }
        displayOptionsObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !finished else { return }
                renderChrome()
            }
        }
        installRouteAnnouncementRecorder(in: window)
        render()
        observeModel()
        observeBanner()
        observeFence()
        observeSend()
        observeAppearance()
        observeCue()
        startLoad()
        startFenceRereads()
    }

    /// Read the draft again without replacing the window. A failed first
    /// read has no editable content, so Save cannot recover it.
    private func startLoad(movingFocusAfterRetry: Bool = false) {
        let focusingRecipients = opening.startsInRecipients
        loadTask = Task { [self] in
            await model.load()
            render()
            // AppKit leaves the caret behind text it was given: here
            // below the quote. The answer goes above it.
            if opening.quotesOriginal, model.content != nil {
                textView.setSelectedRange(NSRange(location: 0, length: 0))
            }
            if opening == .reply, window?.isKeyWindow == true, textView.isEditable,
                window?.firstResponder === window
            {
                window?.makeFirstResponder(textView)
            }
            // The window can still own focus when the To field becomes
            // editable. A control that already has focus keeps it.
            if focusingRecipients, window?.isKeyWindow == true, toRecipients.control.isEditable,
                window?.firstResponder === window
            {
                window?.makeFirstResponder(toRecipients.control)
            }
            if movingFocusAfterRetry, model.content != nil, window?.isKeyWindow == true,
               window?.firstResponder === window || window?.firstResponder === retryDraftButton
            {
                if focusingRecipients {
                    window?.makeFirstResponder(toRecipients.control)
                } else {
                    window?.makeFirstResponder(subjectField)
                }
            }
            if model.content != nil, !isClosing, !finished { identityControls.startDiscovery() }
        }
    }

    required init?(coder: NSCoder) { fatalError("ComposeWindowController is built in code") }

    /// Room around a banner's plate of window background.
    private static let bannerInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
    /// Send's widest title before a long account name truncates.
    private static let sendMaximumWidth: CGFloat = 260
    /// The arrow alone; an untitled pull-down is twice as wide by itself.
    private static let sendLaterWidth: CGFloat = 28
    /// Every header row's label column, wide enough for "Subject:" at
    /// the system font. All five rows share it, so the controls they
    /// introduce start at one x instead of jogging by each label's width.
    private static let headerLabelWidth: CGFloat = 52

    /// The draft's first load and render are done: its fields take
    /// keystrokes unless the load failed.
    func waitForLoad() async {
        await loadTask?.value
    }

    /// `-recordRouteAnnouncements YES` (UI-test hook, spec/11 "UI"): the
    /// default `announceRoute` additionally writes the last message into a
    /// `RouteAnnouncementRecorder` in this window, so the From-switch test
    /// can read it. Without the argument nothing changes: no element and
    /// the same announcement.
    private static let recordRouteAnnouncementsKey = "recordRouteAnnouncements"

    private func installRouteAnnouncementRecorder(in window: NSWindow) {
        guard UserDefaults.standard.bool(forKey: Self.recordRouteAnnouncementsKey) else { return }
        let recorder = RouteAnnouncementRecorder(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
        window.contentView?.addSubview(recorder)
        let post = announceRoute
        announceRoute = { message in
            post(message)
            recorder.record(message)
        }
    }

    private func buildContent(_ window: NSWindow) {
        func headerRow(_ title: String, field: NSControl) -> NSStackView {
            let row = NSStackView(views: [headerLabel(title), field])
            row.spacing = 8
            row.distribution = .fill
            field.setContentHuggingPriority(.defaultLow, for: .horizontal)
            return row
        }

        /// One label column for every header row: the same width and the
        /// same right alignment, so the controls they introduce share one
        /// leading edge instead of jogging by each label's own width.
        func headerLabel(_ title: String) -> NSTextField {
            let label = NSTextField(labelWithString: title)
            label.alignment = .right
            label.widthAnchor.constraint(equalToConstant: Self.headerLabelWidth).isActive = true
            headerLabels.append(label)
            return label
        }

        let recipientRows = zip(["To:", "Cc:", "Bcc:"], recipientFields).map { title, field in
            field.inputDidChange = { [weak self] in self?.recipientInputDidChange() }
            field.editingDidEnd = { [weak self] in self?.saveNow() }
            field.presentationDidChange = { [weak self] in self?.render() }
            return headerRow(title, field: field.control)
        }
        let subjectRow = headerRow("Subject:", field: subjectField)
        subjectField.setAccessibilityLabel("Subject")
        subjectField.setAccessibilityIdentifier("composeSubject")
        subjectField.delegate = self
        textView.delegate = self
        textView.setAccessibilityIdentifier("composeBody")
        textView.fileDropHandler = { [weak self] urls in self?.attachmentControls.attach(urls) ?? false }
        textView.imagePasteTarget = self
        modeControl.target = self
        modeControl.action = #selector(modeChanged)
        saveButton.target = self
        saveButton.action = #selector(saveNow)
        saveButton.setAccessibilityIdentifier("composeSave")
        retryDraftButton.target = self
        retryDraftButton.action = #selector(retryDraft(_:))
        retryDraftButton.setAccessibilityIdentifier("composeRetryDraft")
        retryDraftButton.isHidden = true
        abandonButton.target = self
        abandonButton.action = #selector(confirmAbandon)
        keepBothButton.target = self
        keepBothButton.action = #selector(keepBoth)
        keepBothButton.setAccessibilityIdentifier("composeKeepBoth")
        keepBothButton.isHidden = true
        abandonButton.setAccessibilityIdentifier("composeCloseWithoutSaving")
        statusLabel.setAccessibilityIdentifier("composeSaveStatus")
        statusLabel.textColor = .secondaryLabelColor
        cueStatusLabel.setAccessibilityIdentifier("composeAppearanceStatus")
        cueStatusLabel.textColor = .secondaryLabelColor
        // The From row's control shares the header's label column, so the
        // pop-up button lines up with the recipient and subject fields.
        let fromLabel = headerLabel("From:")
        headerLabels.append(replyLine.label)
        let identity = NSStackView(views: [
            fromLabel, identityControls.popup, identityControls.refreshButton,
        ])
        identity.spacing = 8
        identityControls.popup.setContentHuggingPriority(.defaultLow, for: .horizontal)
        sendButton.target = self
        sendButton.action = #selector(send)
        sendButton.setAccessibilityIdentifier("composeSend")
        // A long account name truncates in the middle (spec/08 "Send as
        // the account").
        sendButton.cell?.lineBreakMode = .byTruncatingMiddle
        sendButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        sendButton.widthAnchor.constraint(lessThanOrEqualToConstant: Self.sendMaximumWidth).isActive = true
        // Only the arrow at Send's edge, so that Send keeps room for the
        // account's name. The menu says itself what can be chosen.
        sendLaterButton.addItem(withTitle: "")
        sendLaterButton.widthAnchor.constraint(equalToConstant: Self.sendLaterWidth).isActive = true
        sendLaterButton.autoenablesItems = false
        sendLaterButton.toolTip = "Send Later"
        sendLaterButton.setAccessibilityLabel("Send Later")
        sendLaterButton.menu?.delegate = self
        sendLaterButton.setAccessibilityIdentifier("composeSendLater")
        undoSendButton.target = self
        undoSendButton.action = #selector(undoSend)
        undoSendButton.setAccessibilityIdentifier("composeUndoSend")
        openOutBoxButton.target = self
        openOutBoxButton.action = #selector(openOutBox)
        openOutBoxButton.setAccessibilityIdentifier("composeOpenOutBox")
        openOutBoxButton.isHidden = true
        sendStatusLabel.setAccessibilityIdentifier("composeSendStatus")
        sendStatusLabel.textColor = .secondaryLabelColor
        let controls = NSStackView(views: [
            modeControl, attachmentControls.attachButton, saveButton, retryDraftButton, sendButton,
            sendLaterButton, keepBothButton, abandonButton,
        ])
        controls.spacing = 8
        controls.setCustomSpacing(2, after: sendButton)
        let scroll = editorScroll
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = .textBackgroundColor
        textView.drawsBackground = true
        textView.backgroundColor = .textBackgroundColor
        scroll.documentView = textView
        textView.minSize = NSSize(width: 0, height: scroll.contentSize.height)
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.containerSize = NSSize(
            width: scroll.contentSize.width, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        let stack = NSStackView(
            views: [crossAccountBannerView, recipientFenceBanners, externalEditBanner, identity as NSView]
                + recipientRows + [
                subjectRow, replyLine, attachmentControls.list, controls, sendBar, scroll, statusLabel,
                cueStatusLabel, recipientCheckNote,
            ])
        recipientFenceBanners.orientation = .vertical
        recipientFenceBanners.alignment = .leading
        recipientFenceBanners.spacing = 6
        recipientFenceBanners.isHidden = true
        recipientFenceBanners.setAccessibilityIdentifier("recipientFenceBanners")
        recipientCheckNote.textColor = .labelColor
        recipientCheckNote.isHidden = true
        recipientCheckNote.setAccessibilityIdentifier("recipientCheckNote")
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        washView.translatesAutoresizingMaskIntoConstraints = false
        washView.isHidden = true
        content.addSubview(washView)
        content.addSubview(stack)
        contentStack = stack
        window.contentView = content
        // Halfway into the stack's spacing under the last header row.
        washBelowSubject = washView.topAnchor.constraint(
            equalTo: subjectRow.bottomAnchor, constant: stack.spacing / 2)
        washBelowReplyLine = washView.topAnchor.constraint(
            equalTo: replyLine.bottomAnchor, constant: stack.spacing / 2)
        washBelowSubject?.isActive = true
        guard let contentGuide = window.contentLayoutGuide else {
            preconditionFailure("a titled compose window must have a content layout guide")
        }
        NSLayoutConstraint.activate([
            washView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            washView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            washView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            NSLayoutConstraint(
                item: stack, attribute: .top, relatedBy: .equal,
                toItem: contentGuide, attribute: .top, multiplier: 1, constant: 16),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            crossAccountBannerView.widthAnchor.constraint(equalTo: stack.widthAnchor),
            recipientFenceBanners.widthAnchor.constraint(equalTo: stack.widthAnchor),
            recipientCheckNote.widthAnchor.constraint(equalTo: stack.widthAnchor),
            externalEditBanner.widthAnchor.constraint(equalTo: stack.widthAnchor),
            identity.widthAnchor.constraint(equalTo: stack.widthAnchor),
            subjectRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            attachmentControls.list.widthAnchor.constraint(equalTo: stack.widthAnchor),
            sendBar.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),
            statusLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            cueStatusLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        for row in recipientRows { row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        window.center()
    }

    func controlTextDidChange(_ notification: Notification) { captureEdit() }
    func textDidChange(_ notification: Notification) { captureEdit() }
    @objc private func modeChanged() { captureEdit() }

    /// When an edit is captured: while editing, or once Send, Keep Both
    /// or Close has settled its publications and an admitted image's
    /// reference landed in the frozen body, even if a close began
    /// meanwhile.
    private enum CaptureMoment { case editing, publicationsSettled }

    private func captureEdit(_ moment: CaptureMoment = .editing) {
        guard !finished, moment == .publicationsSettled || !isClosing,
            !identityControls.isPublishing, var content = model.content
        else {
            return
        }
        guard !hasMarkedInput else { return }
        let hadDeferredAutosave = autosaveDeferredByMarkedInput
        resumeDeferredAutosaveIfNeeded()
        let format: ComposeFormat = modeControl.selectedSegment == 0 ? .plain : .markdown
        textView.mode = format == .plain ? .plain : .markdown
        // Canonical String equality conflates distinct source bytes. An edit
        // must retain the spelling actually entered in the native buffers.
        guard
            !content.subject.utf8.elementsEqual(subjectField.stringValue.utf8)
                || !content.bodySource.utf8.elementsEqual(textView.string.utf8)
                || content.format != format
        else {
            if hadDeferredAutosave { render() }
            return
        }
        content.subject = subjectField.stringValue
        content.bodySource = textView.string
        content.format = format
        model.update(content)
        if abandonAlert == nil, !identityControls.isDeciding { autosave.contentDidChange() }
        render()
    }

    private func recipientInputDidChange() {
        guard !finished, !isClosing, !hasMarkedInput, let content = model.content else { return }
        resumeDeferredAutosaveIfNeeded()
        // Version raw input too: a prior receipt must not clear its dirty state
        // just because it cannot yet be represented as validated recipients.
        model.update(content)
        if abandonAlert == nil, !identityControls.isDeciding { autosave.contentDidChange() }
        render()
    }

    private func resumeDeferredAutosaveIfNeeded() {
        guard autosaveDeferredByMarkedInput, !hasMarkedInput else { return }
        autosaveDeferredByMarkedInput = false
        if abandonAlert == nil, !identityControls.isDeciding {
            autosave.contentDidChange()
        }
    }

    private var hasMarkedInput: Bool {
        textView.hasMarkedText()
            || recipientFields.contains(where: \.hasMarkedText)
            || (subjectField.currentEditor() as? NSTextView)?.hasMarkedText() == true
            || (window?.firstResponder as? NSTextView)?.hasMarkedText() == true
    }

    private var canChangeIdentity: Bool {
        // A send in flight or a held attempt owns the window, so From,
        // Refresh Identities, Attach…, Remove and file drops freeze with
        // the subject, body and recipients (spec/08).
        !finished && !isClosing && model.content != nil && keepingBoth == nil && keepBothIntent == nil
            && sendModel?.isBusy != true
    }
    private var canAttach: Bool {
        canChangeIdentity && canWrite() && abandonAlert == nil && !identityControls.isDeciding
    }

    private func attachmentsChanged() {
        guard !finished else { return }
        if !isClosing, abandonAlert == nil, !identityControls.isDeciding { autosave.contentDidChange() }
        render()
    }
    private var identityInputReady: Bool {
        canChangeIdentity && !recipientFields.contains(where: \.isPending)
            && !hasMarkedInput
    }

    private func prepareIdentityInput() async -> Bool {
        guard canChangeIdentity, !hasMarkedInput else { return false }
        captureEdit()
        guard await prepareRecipients() == .ready else { return false }
        captureEdit()
        return identityInputReady
    }

    private func identityChanged(_ event: ComposeIdentityControls.Event) {
        switch event {
        case .route:
            autosave.contentDidChange()
            render(routeChanged: true)
            announceRoute("From: \(identityStrip.strip.content.accessibilityLabel)")
            return
        case .decision:
            if identityControls.isDeciding {
                autosave.suspendDebounce()
            } else if !isClosing, !finished, abandonAlert == nil {
                autosave.contentDidChange()
            }
        case .presentation: break
        }
        render()
    }

    private func prepareRecipients() async -> DraftAutosave.Readiness {
        guard !identityControls.isDeciding else { return .refused }
        let versions = recipientFields.map(\.inputVersion)
        var prepared: [[DraftRecipient]] = []
        for field in recipientFields {
            guard let values = await field.prepare() else {
                render()
                return versions == recipientFields.map(\.inputVersion) ? .refused : .superseded
            }
            prepared.append(values)
        }
        guard versions == recipientFields.map(\.inputVersion),
            !recipientFields.contains(where: \.isPending)
        else { return .superseded }
        // Another native selection may have opened its sheet while this
        // preparation awaited parsing. Do not start a new write behind it.
        guard !identityControls.isDeciding else { return .refused }
        guard var content = model.content else { return .refused }
        if !RecipientField.sameBytes(content.to, prepared[0])
            || !RecipientField.sameBytes(content.cc, prepared[1])
            || !RecipientField.sameBytes(content.bcc, prepared[2])
        {
            content.to = prepared[0]
            content.cc = prepared[1]
            content.bcc = prepared[2]
            model.update(content)
        }
        render()
        return .ready
    }

    @objc func saveNow() {
        guard !isClosing, !finished, abandonAlert == nil, !identityControls.isDeciding else { return }
        guard !hasMarkedInput else {
            NSSound.beep()
            return
        }
        captureEdit()
        Task { [self] in _ = await saveAndWait() }
    }

    func saveAndWait() async -> Bool {
        guard !isClosing, !finished, abandonAlert == nil, !identityControls.isDeciding else { return false }
        guard !hasMarkedInput else { return false }
        captureEdit()
        let saved = await autosave.flush()
        render()
        return saved
    }

    /// Settle the pending save exactly as Save/Close do, so the send
    /// queues the revision the user last saw saved (spec/05).
    private func settlePendingSaveForSend() async throws -> String? {
        guard !finished, !isClosing else {
            throw CoreFailure.unavailable(reason: "This draft is closing.")
        }
        guard !hasMarkedInput else {
            throw CoreFailure.localRefusal(
                reason: "Finish composing text before sending this draft.")
        }
        if !(await finishExternalEdit()) {
            let reason =
                externalEdit?.watch.failure?.message
                ?? "Finish the external edit before sending this draft."
            render()
            throw CoreFailure.localRefusal(reason: reason)
        }
        guard !finished, !isClosing else {
            throw CoreFailure.unavailable(reason: "This draft is closing.")
        }
        guard !hasMarkedInput else {
            throw CoreFailure.localRefusal(
                reason: "Finish composing text before sending this draft.")
        }
        captureEdit()
        let settle = Task { [self] in try await settleCapturedEditForSend() }
        sendSettle = settle
        defer { if sendSettle == settle { sendSettle = nil } }
        return try await settle.value
    }

    private func settleCapturedEditForSend() async throws -> String? {
        // A file still publishing joins the revision being sent, as Close
        // settles it before its final save; an inline image's reference
        // landed in the frozen body.
        await publications.settle()
        captureEdit(.publicationsSettled)
        guard await autosave.flush() else {
            if let failure = model.failure { throw failure }
            if model.conflict != nil {
                throw CoreFailure.conflict(detail: "Another window saved this draft.")
            }
            throw CoreFailure.unavailable(reason: "Save this draft before sending it.")
        }
        render()
        return model.baseRevisionId
    }

    @objc private func send() {
        // The menu and keyboard reach this too: admit exactly what the
        // button's enabled state admits.
        guard canSendNow else { return }
        // The freeze that follows takes the keyboard from a field, so
        // note where it is now.
        sendOffFocus = focusedView()
        sendOffSelection = (sendOffFocus as? NSTextField)?.currentEditor()?.selectedRange
        Task { [self] in
            guard await hasWhatItAnnounces() else { return }
            _ = await sendModel?.send()
        }
    }

    @objc private func scheduleSend(_ sender: NSMenuItem) {
        guard let time = sender.representedObject as? Date else { return }
        schedule(at: time)
    }

    private func schedule(at time: Date) {
        guard canSendNow else { return }
        Task { [self] in
            guard await hasWhatItAnnounces() else { return }
            _ = await sendModel?.schedule(at: time)
        }
    }

    /// Ask once when the text says that a file is attached and none is
    /// (spec/08 "Sending"). True goes on with the send.
    private func hasWhatItAnnounces() async -> Bool {
        guard !sendsWithoutAttachment, let content = model.content, content.attachments.isEmpty,
            AttachmentMention.isIn(
                content.bodySource,
                signature: identityControls.model.selectedIdentity?.signatureSource)
        else { return true }
        guard attachmentQuestion == nil, let window, window.attachedSheet == nil else { return false }
        let alert = NSAlert()
        alert.messageText = "Send without an attachment?"
        alert.informativeText = "Your message mentions one, but no file is attached."
        alert.addButton(withTitle: "Attach…")
        alert.addButton(withTitle: "Send Anyway")
        alert.addButton(withTitle: "Cancel")
        attachmentQuestion = alert
        let answer = await alert.beginSheetModal(for: window)
        attachmentQuestion = nil
        // The sheet is gone, but the message may have changed under it.
        guard !isClosing, !finished else { return false }
        switch answer {
        case .alertFirstButtonReturn:
            attachmentControls.chooseFiles()
            return false
        case .alertSecondButtonReturn:
            sendsWithoutAttachment = true
            return canSendNow
        default:
            return false
        }
    }

    /// The view with the keyboard; a field editor stands in for its
    /// field.
    private func focusedView() -> NSView? {
        guard let responder = window?.firstResponder else { return nil }
        if let editor = responder as? NSTextView, editor.isFieldEditor { return editor.delegate as? NSView }
        return responder as? NSView
    }

    @objc private func undoSend() {
        guard case .held = sendModel?.state else { return }
        Task { [self] in _ = await sendModel?.undo() }
    }

    @objc private func openOutBox() {
        onOpenOutBox?()
    }

    func windowDidResignKey(_ notification: Notification) {
        guard !isClosing, !finished, abandonAlert == nil, !identityControls.isDeciding else { return }
        captureEdit()
        Task { [self] in
            _ = await autosave.flush()
            render()
        }
    }

    /// Keep Both (spec/08 "Saving"): after a conflict, save this window's
    /// content as a new draft in its own window and close this one; the
    /// draft the other window saved stays as it is. Never automatic.
    @objc func keepBoth() {
        guard model.conflict != nil, let openCopy, keepingBoth == nil, !isClosing, !finished,
            abandonAlert == nil, !identityControls.isDeciding, canWrite(), let window,
            !recipientFields.contains(where: \.hasMarkedText), window.makeFirstResponder(nil),
            !textView.hasMarkedText()
        else { return }
        captureEdit()
        autosave.suspendDebounce()
        keepBothFailure = nil
        keepingBoth = Task { [self] in
            defer {
                keepingBoth = nil
                render()
            }
            // A file still publishing joins the copy, an inline image's
            // reference with it.
            await publications.settle()
            let intent: KeepBothIntent
            if let keepBothIntent {
                intent = keepBothIntent
            } else {
                captureEdit(.publicationsSettled)
                // An address typed but not yet a token joins the copy
                // too, as Save and Close would commit it.
                guard await prepareRecipients() == .ready else {
                    keepBothFailure = CoreFailure.unavailable(
                        reason: "Correct the recipients first.")
                    return
                }
                do {
                    let copy = try await model.copyForKeepBoth()
                    intent = KeepBothIntent(
                        source: copy.source, content: copy.content,
                        createKey: UUID().uuidString, saveKey: UUID().uuidString)
                } catch {
                    // Nothing was written: editing resumes.
                    keepBothFailure = error
                    return
                }
            }
            keepBothIntent = intent
            do {
                try await openCopy(intent.source, intent.content, intent.createKey, intent.saveKey)
            } catch {
                keepBothFailure = error
                return
            }
            keepBothIntent = nil
            // The copy now holds this window's content: close without another save.
            _ = beginClose(mode: .abandonEdits)
        }
        render()
    }

    @objc private func confirmAbandon() {
        guard !isClosing, !finished, let window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Close without saving your changes?"
        alert.informativeText =
            "Unsaved editor changes will be lost. Your last saved revision remains. Any save already in progress will finish; it is not rolled back."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Keep Editing")
        alert.addButton(withTitle: "Close Without Saving").hasDestructiveAction = true
        autosave.suspendDebounce()
        abandonAlert = alert
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            abandonAlert = nil
            if response == .alertSecondButtonReturn {
                _ = beginClose(mode: .abandonEdits)
            } else if !isClosing, !finished {
                autosave.contentDidChange()
            }
        }
    }

    /// A failed close leaves text and its base untouched. All callers share
    /// one close decision, and cancellation cannot abandon the owned save.
    func closeAndWait() async -> Bool { await close(mode: .save) }

    /// Only after explicit confirmation. This is not discard_draft: immutable
    /// saved revisions, including a late receipt, remain in the archive.
    func closeWithoutSavingAndWait() async -> Bool { await close(mode: .abandonEdits) }

    /// Close for the Drafts list's Delete, which discards the draft itself.
    func closeForDeletionAndWait() async -> Bool { await close(mode: .deletion) }

    private enum CloseMode { case save, abandonEdits, deletion }

    private func close(mode: CloseMode) async -> Bool {
        if finished { return true }
        if mode == .save, !(await settleExternalEdit()) { return false }
        guard let task = beginClose(mode: mode) else { return false }
        return await task.value
    }

    /// Whether a new message closes with nothing worth keeping: nothing
    /// written, or nothing saved and the rest given up. Its empty draft
    /// would stay in Drafts (local) for good.
    private func leavesNothing(_ mode: CloseMode) -> Bool {
        guard opening == .newMessage, model.draft?.state == .editing, model.failure == nil else {
            return false
        }
        switch mode {
        case .save: return identityControls.model.isBlank
        case .abandonEdits: return model.baseRevisionId == nil
        case .deletion: return false
        }
    }

    /// Synchronous admission also fences a deadline in the sheet's response
    /// callback, before another main-actor task can begin a new save.
    private func beginClose(mode: CloseMode) -> Task<Bool, Never>? {
        if let closing { return closing }
        guard !finished else { return nil }
        cancelCrossAccountConfirmation()
        if let question = attachmentQuestion {
            window?.endSheet(question.window, returnCode: .alertThirdButtonReturn)
        }
        if mode == .save {
            identityControls.cancelDecision()
            autosave.suspendDebounce()
            if let alert = abandonAlert {
                window?.endSheet(alert.window, returnCode: .alertFirstButtonReturn)
                alert.window.orderOut(nil)
                abandonAlert = nil
            }
            // Close settles an external edit first; its final read
            // must reach the model before the close fences edits.
            guard externalEdit == nil else {
                statusLabel.stringValue = "Finish the external edit before closing this draft."
                return nil
            }
            // Let the field editor/input method commit before freezing controls.
            guard !hasMarkedInput,
                window?.makeFirstResponder(nil) != false, !textView.hasMarkedText()
            else {
                statusLabel.stringValue = "Finish composing text before closing this draft."
                return nil
            }
            captureEdit()
        } else {
            // Fence an unbegun deadline and publications before scheduling
            // the drain task; a begun publication's result is dropped.
            autosave.stop()
            attachmentControls.stop()
            // Close Without Saving drops the external edits too.
            endExternalEdit(discarding: true)
        }
        pasteSheet?.cancel(nil)
        closeIntent = mode
        identityControls.cancelDecision()
        render()
        let task = Task { [self] in
            await loadTask?.value
            // A file that finishes publishing now joins the final save,
            // an inline image's reference with it.
            if mode == .save {
                await publications.settle()
                captureEdit(.publicationsSettled)
            }
            // A send that began settling first reads its own save's
            // acknowledgement before this close flushes and fences.
            _ = try? await sendSettle?.value
            // It then has to reach the Out Box, or it stays a draft.
            await sendModel?.waitUntilQueued()
            if mode == .save, model.content != nil, !(await autosave.flush()) {
                closeIntent = nil
                closing = nil
                // The debounce was suspended for the close and the flush
                // failed, so restart it: dirty text must autosave again
                // without waiting for the next keystroke.
                autosave.contentDidChange()
                identityControls.startDiscovery()
                render()
                return false
            }
            await attachmentControls.stopAndWait()
            await autosave.stopAndWait()
            for field in recipientFields { await field.stopAndWait() }
            await identityControls.stopAndWait()
            if leavesNothing(mode) { await model.discard() }
            model.stop()
            finished = true
            replyAccountTask?.cancel()
            fenceReread?.cancel()
            if let mailArrivalObserver { NotificationCenter.default.removeObserver(mailArrivalObserver) }
            if let allowAlert, let sheet = window?.attachedSheet, sheet === allowAlert.window {
                window?.endSheet(sheet, returnCode: .alertSecondButtonReturn)
            }
            if let displayOptionsObserver {
                NSWorkspace.shared.notificationCenter.removeObserver(displayOptionsObserver)
            }
            window?.close()
            onClosed?()
            return true
        }
        closing = task
        return task
    }

    /// AppKit restoration keeps only the draft id (spec/08 "Windows").
    func window(_ window: NSWindow, willEncodeRestorableState state: NSCoder) {
        ComposeRestoration.encode(draftId: model.draftId, into: state)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if finished { return true }
        guard externalEdit != nil else {
            _ = beginClose(mode: .save)
            return false
        }
        Task { [weak self] in
            guard let self, await settleExternalEdit() else { return }
            _ = beginClose(mode: .save)
        }
        return false
    }

    private func observeModel() {
        withObservationTracking {
            _ = model.content
            _ = model.isDirty
            _ = model.isSaving
            _ = model.isLoading
            _ = model.baseRevisionId
            _ = model.failure
            _ = model.conflict
            _ = publications.publications.count
            _ = canWrite()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !finished else { return }
                render()
                // Re-register before the notice query awaits, so a save
                // landing meanwhile still triggers its own refresh.
                observeModel()
                await refreshCrossAccountNotice()
                await refreshRecipientFence(sameRevision: false)
            }
        }
    }

    private func observeBanner() {
        withObservationTracking {
            _ = crossAccount.isVisible
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !finished else { return }
                render()
                observeBanner()
            }
        }
    }

    /// Re-query the cross-account notice when a load or a successful
    /// save moved the current revision (spec/08 "Cross-account check").
    /// A stale answer is dropped inside the banner model; a query
    /// failure hides the banner.
    private func refreshCrossAccountNotice() async {
        guard !finished, !isClosing, let sendSource,
            let revision = crossAccount.nextRevision(toQuery: model.baseRevisionId)
        else { return }
        await crossAccount.refresh(
            source: sendSource, draftId: model.draftId, revisionId: revision)
        guard !finished else { return }
        render()
    }

    /// The account's display name, as the identity catalog knows it;
    /// the id itself when no identity names it.
    private func accountDisplayName(_ accountId: String) -> String {
        identityControls.model.catalog?.identities.first { sameStoredID($0.accountId, accountId) }?
            .accountName ?? accountId
    }

    /// The sending identity with its account and address (spec/08).
    private func crossAccountSender(_ notice: CrossAccountNotice) -> String {
        CrossAccountPresentation.sender(
            routeAccountId: notice.routeAccountId,
            routeAccountName: accountDisplayName(notice.routeAccountId),
            identity: identityControls.model.selectedIdentity)
    }

    // MARK: Recipient check (spec/08 "Recipient check")

    private func observeFence() {
        withObservationTracking {
            _ = recipientFence.fence
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !finished else { return }
                render()
                observeFence()
            }
        }
    }

    /// Reread the check for the current saved revision. Without
    /// `sameRevision` only a revision not yet asked about is queried.
    func refreshRecipientFence(sameRevision: Bool) async {
        guard !finished, !isClosing, let fenceSource else { return }
        guard let revision = model.baseRevisionId else {
            recipientFence.clear()
            return
        }
        guard sameRevision || recipientFence.revisionId != revision else { return }
        await recipientFence.refresh(source: fenceSource, draftId: model.draftId, revisionId: revision)
    }

    /// Reread every interval while the draft has recipients, and when
    /// mail arrives (spec/08).
    private func startFenceRereads() {
        guard fenceSource != nil else { return }
        mailArrivalObserver = NotificationCenter.default.addObserver(
            forName: .sweetbriarMailArrived, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in await self?.refreshRecipientFence(sameRevision: true) }
        }
        fenceReread = Task { [weak self] in
            while !Task.isCancelled {
                guard let interval = self?.fenceRereadInterval else { return }
                try? await Task.sleep(for: interval)
                guard let self, !Task.isCancelled, !finished else { return }
                let content = model.content
                if content.map({ !$0.to.isEmpty || !$0.cc.isEmpty || !$0.bcc.isEmpty }) == true {
                    await refreshRecipientFence(sameRevision: true)
                }
            }
        }
    }

    /// The sending account's name, for the banner and Send's help.
    private func fenceSendingName() -> String {
        identityControls.model.selectedIdentity?.accountName ?? "this account"
    }

    /// A banner per blocked recipient, the tokens' warning symbol and
    /// the not-ready note.
    private func renderRecipientFence() {
        recipientCheckNote.isHidden = !recipientFence.isWaitingForHistory
        let sending = fenceSendingName()
        // The words name accounts from the identity catalog: until it
        // loads they would show raw ids, and Send is disabled without a
        // From anyway.
        let catalog = identityControls.model.catalog
        let identities = catalog?.identities ?? []
        let contents = (catalog == nil ? [] : recipientFence.blocked).map { recipient in
            RecipientFenceBanner.Content(
                address: recipient.address,
                text: RecipientFencePresentation.banner(
                    address: recipient.address,
                    accountNames: recipient.accountIds.map(accountDisplayName), sendingName: sending),
                accounts: recipient.accountIds.map { ($0, accountDisplayName($0)) },
                uses: RecipientFencePresentation.useIdentities(for: recipient, in: identities).map {
                    .init(identityId: $0.identityId, accountName: $0.accountName)
                },
                sendingName: sending)
        }
        let shown = recipientFenceBanners.arrangedSubviews.compactMap { ($0 as? RecipientFenceBanner)?.content }
        if shown != contents {
            for view in recipientFenceBanners.arrangedSubviews { view.removeFromSuperview() }
            for content in contents {
                let banner = RecipientFenceBanner(
                    content, appearance: appearance?.appearance,
                    onUse: { [weak self] identityId in self?.useFenceAccount(identityId) },
                    onAllow: { [weak self] address in self?.askToAllow(address) })
                recipientFenceBanners.addArrangedSubview(banner)
                banner.widthAnchor.constraint(equalTo: recipientFenceBanners.widthAnchor).isActive = true
            }
        }
        recipientFenceBanners.isHidden = contents.isEmpty
        let enabled = sendModel?.isBusy != true && !finished && !isClosing
        for case let banner as RecipientFenceBanner in recipientFenceBanners.arrangedSubviews {
            banner.setControlsEnabled(enabled)
        }
        applyBannerPlate(bannerPlate)
        let blocked = Set(recipientFence.blocked.map { RecipientFencePresentation.canonical($0.address) })
        for field in recipientFields { field.blockedAddresses = blocked }
    }

    /// Use <account>: the identity picker's route change saves a new
    /// revision, whose check is reread.
    private func useFenceAccount(_ identityId: String) {
        guard sendModel?.isBusy != true, !finished else { return }
        identityControls.choose(identityId: identityId)
    }

    /// Allow asks first; Allow calls `allow_recipient` for the sending
    /// account, Cancel changes nothing (spec/08).
    private func askToAllow(_ address: String) {
        guard let window, !finished, allowAlert == nil, let fenceSource,
            let accountId = identityControls.model.selectedIdentity?.accountId
        else { return }
        let text = RecipientFencePresentation.allowConfirmation(address: address, sendingName: fenceSendingName())
        let alert = NSAlert()
        alert.messageText = text.message
        alert.informativeText = text.information
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Allow")
        alert.addButton(withTitle: "Cancel")
        allowAlert = alert
        alert.beginSheetModal(for: window) { [weak self] response in
            Task { @MainActor [weak self] in
                guard let self else { return }
                allowAlert = nil
                guard response == .alertFirstButtonReturn, !finished else { return }
                do {
                    _ = try await fenceSource.allowRecipient(accountId: accountId, address: address)
                } catch {
                    statusLabel.stringValue = "Couldn't allow \(address): \(error.localizedDescription)"
                }
                await refreshRecipientFence(sameRevision: true)
            }
        }
    }

    /// The banner's text and buttons for the current notice (spec/08).
    private func renderCrossAccountBanner() {
        guard let notice = crossAccount.notice, crossAccount.isVisible else {
            crossAccountBannerView.isHidden = true
            return
        }
        crossAccountBannerView.isHidden = false
        crossAccountLabel.stringValue = CrossAccountPresentation.banner(
            sender: crossAccountSender(notice), sourceAccountName: accountDisplayName(notice.sourceAccountId))
        crossAccountUseButton.title = "Use \(accountDisplayName(notice.sourceAccountId))"
        crossAccountKeepButton.title = "Keep \(accountDisplayName(notice.routeAccountId))"
        // A send in flight owns the window, From and Keep included.
        crossAccountKeepButton.isEnabled = sendModel?.isBusy != true
        crossAccountUseButton.isEnabled =
            sendModel?.isBusy != true
            && CrossAccountBannerModel.useIdentity(
                for: notice, in: identityControls.model.catalog?.identities ?? []) != nil
    }

    /// Use the source account's default sendable identity (spec/08): the
    /// identity picker's normal route change saves a new revision, whose
    /// notice is then nil and the banner hides.
    @objc private func useCrossAccountSource() {
        guard sendModel?.isBusy != true, let notice = crossAccount.notice,
            let identity = CrossAccountBannerModel.useIdentity(
                for: notice, in: identityControls.model.catalog?.identities ?? [])
        else { return }
        identityControls.choose(identityId: identity.identityId)
    }

    /// Keep the route account: remember this notice's acknowledgement in
    /// memory for this window only (spec/05, 08).
    @objc private func keepCrossAccountRoute() {
        guard sendModel?.isBusy != true else { return }
        crossAccount.keepCurrentNotice()
        render()
    }

    /// Send's cross-account confirmation (spec/08): the window asks once
    /// more before the acknowledgement is passed.
    private func confirmCrossAccountSend(_ notice: CrossAccountNotice) async -> Bool {
        // One sheet at a time: a second ask while one is pending (the
        // send model's busy gate keeps this unreachable) is a Cancel, so
        // the pending continuation stays the one its sheet resumes.
        guard let window, !finished, !isClosing, !isQuitting, crossAccountConfirmation == nil
        else { return false }
        return await withCheckedContinuation { continuation in
            let alert = NSAlert()
            let text = CrossAccountPresentation.confirmation(
                routeAccountName: accountDisplayName(notice.routeAccountId),
                sender: crossAccountSender(notice),
                sourceAccountName: accountDisplayName(notice.sourceAccountId))
            alert.messageText = text.message
            alert.informativeText = text.information
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Send")
            alert.addButton(withTitle: "Cancel")
            crossAccountConfirmation = (alert, continuation)
            crossAccountConfirmationResumed = false
            alert.beginSheetModal(for: window) { [weak self] response in
                guard let self, !self.crossAccountConfirmationResumed else { return }
                self.crossAccountConfirmationResumed = true
                self.crossAccountConfirmation = nil
                continuation.resume(returning: response == .alertFirstButtonReturn)
            }
        }
    }

    /// For a quit, before it counts the mail on its way: a send that has
    /// begun gets to the Out Box, and one that needs an answer stays a
    /// draft. No other send begins until `quitRefused`, or it would escape
    /// the question.
    func finishQueueing() async {
        isQuitting = true
        cancelCrossAccountConfirmation()
        await sendModel?.waitUntilQueued()
    }

    /// The app stays open: this window can send again.
    func quitRefused() { isQuitting = false }

    /// End a confirmation sheet the window's close interrupted: the
    /// send is cancelled rather than left awaiting a dismissed alert.
    private func cancelCrossAccountConfirmation() {
        guard let confirmation = crossAccountConfirmation,
            !crossAccountConfirmationResumed
        else { return }
        crossAccountConfirmationResumed = true
        crossAccountConfirmation = nil
        window?.endSheet(confirmation.alert.window, returnCode: .alertSecondButtonReturn)
        confirmation.alert.window.orderOut(nil)
        confirmation.continuation.resume(returning: false)
    }

    private func observeSend() {
        withObservationTracking {
            _ = sendModel?.state
            _ = sendModel?.undoError
            _ = sendModel?.reminder
            _ = sendModel?.unlessAnswered
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !finished else { return }
                render()
                observeSend()
                // Send's refusal names the check: show its banner (spec/08).
                if case .failed(let message) = sendModel?.state, message.contains("recipient_fence") {
                    await refreshRecipientFence(sameRevision: true)
                }
            }
        }
    }

    private func observeAppearance() {
        withObservationTracking {
            _ = appearance?.appearance
            _ = appearance?.lastError
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !finished else { return }
                render()
                observeAppearance()
            }
        }
    }

    private func observeCue() {
        withObservationTracking {
            _ = cue?.mode
            _ = cue?.lastError
            _ = cue?.isLoading
            _ = cue?.isStopped
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !finished else { return }
                render()
                observeCue()
            }
        }
    }

    private var appearanceReadPending: Bool {
        guard let identity = identityControls.model.selectedIdentity, identity.sendable != .unavailable,
            let appearance
        else { return false }
        return appearance.appearance == nil && appearance.lastError == nil
    }

    private var identityAppearanceIsLoading: Bool {
        guard let content = model.content else { return model.failure == nil }
        guard content.identityId != nil else { return false }
        switch identityControls.model.readState {
        case .unloaded, .loading:
            return true
        case .loaded:
            return appearanceReadPending
        case .failed, .stopped:
            return false
        }
    }

    /// The selected identity's account logo, unless the identity has its
    /// own symbol (spec/08 "Logo").
    private func stripLogo(_ content: IdentityStripView.Content) -> NSImage? {
        guard case .identity = content, let identity = identityControls.model.selectedIdentity,
            let resolved = IdentityStripContent.matchingAppearance(for: identity, in: appearance?.appearance)
        else { return nil }
        return AccountLogoImages.image(for: resolved, in: appearance?.appearance)
    }

    private func renderChrome() {
        guard let window else { return }
        let strip = identityStrip.strip
        strip.cueMode = cue?.mode
        let options = displayOptions()
        let rendered = ComposeCuePresentation.renderedMode(
            cue?.mode, increaseContrast: options.increaseContrast,
            reduceTransparency: options.reduceTransparency)
        let tint = ComposeCuePresentation.windowTint(
            mode: rendered, content: strip.content, appearance: strip.effectiveAppearance)
        if let tint {
            if !window.styleMask.contains(.fullSizeContentView) {
                window.styleMask.insert(.fullSizeContentView)
            }
            if !window.titlebarAppearsTransparent { window.titlebarAppearsTransparent = true }
            if window.backgroundColor != tint { window.backgroundColor = tint }
        } else {
            if window.titlebarAppearsTransparent { window.titlebarAppearsTransparent = false }
            if window.styleMask.contains(.fullSizeContentView) {
                window.styleMask.remove(.fullSizeContentView)
            }
            if window.backgroundColor != .windowBackgroundColor {
                window.backgroundColor = .windowBackgroundColor
            }
        }
        renderWash(rendered, content: strip.content, tinted: tint != nil)
        renderSendAsAccount(rendered, content: strip.content)
        let message: String?
        if let error = cue?.lastError {
            message =
                "Compose appearance may be out of date: \(error.localizedDescription). Quit and reopen Sweetbriar to retry."
        } else if cue == nil || cue?.isStopped == true {
            message = "Compose appearance is unavailable. Quit and reopen Sweetbriar to retry."
        } else if cue?.mode == nil {
            message = "Loading compose appearance…"
        } else if ComposeCuePresentation.tintsWindow(cue?.mode) && tint == nil && !(model.content == nil && model.failure != nil) {
            message =
                identityAppearanceIsLoading
                ? "Loading compose appearance…"
                : "\(cue?.mode == .wash ? "Color Wash" : "Strong") appearance is unavailable for this sending identity."
        } else {
            message = nil
        }
        let text = message ?? ""
        if cueStatusLabel.stringValue != text { cueStatusLabel.stringValue = text }
        if cueStatusLabel.isHidden != (message == nil) { cueStatusLabel.isHidden = message == nil }
    }

    /// The resolved identity's effective account color as its palette
    /// name, or the `#rrggbb` itself when it is not a preset (spec/08
    /// "Identity strip and account colors"). Empty when the strip shows
    /// no resolved identity. Published through the strip's accessibility
    /// value so a UI test can observe a route's color.
    private func stripColorName() -> String {
        guard case .identity = identityStrip.strip.content,
            let identity = identityControls.model.selectedIdentity,
            let resolved = IdentityStripContent.matchingAppearance(
                for: identity, in: appearance?.appearance)
        else { return "" }
        let srgb = resolved.colorSrgb
        return appearance?.palette.first { $0.colorSrgb == srgb }?.name ?? srgb
    }

    /// The window's existing admission checks: a selected identity that
    /// can actually send, at least one stored recipient, an editing draft,
    /// no conflict or deciding sheet, no send already owning the window,
    /// and archive writes (spec/05).
    private var canSendNow: Bool {
        guard let content = model.content, let sendModel, !sendModel.isBusy, canWrite(), !finished,
            !isClosing, !isQuitting,
            // An envelope still on stage is a send still ending: one
            // admitted now would be held with no envelope of its own,
            // or behind a window that is about to close.
            sendOff == nil,
            abandonAlert == nil, !identityControls.isDeciding, !model.isSaving, model.conflict == nil,
            model.draft?.state == .editing,
            let identity = identityControls.model.selectedIdentity,
            identity.sendable != .unavailable,
            // IMAP accounts still need an SMTP worker (spec/05).
            identity.accountKind == .proton || identity.accountKind == .graph
        else { return false }
        // A blocked recipient keeps Send disabled; the core refuses it
        // anyway (spec/05 "Recipient check").
        guard !recipientFence.isBlocking else { return false }
        return !content.to.isEmpty || !content.cc.isEmpty || !content.bcc.isEmpty
    }

    /// Color Wash's gradient under the header, with the editor, status
    /// text and header labels on it; banners keep a plate of window
    /// background in either tinted mode (spec/08 "Color Wash mode").
    private func renderWash(_ mode: ComposeCueMode?, content: IdentityStripView.Content, tinted: Bool) {
        let appearance = identityStrip.strip.effectiveAppearance
        let stops = ComposeCuePresentation.wash(mode: mode, content: content, appearance: appearance)
        washView.stops = stops
        let onWash = stops != nil
        if washView.isHidden == onWash { washView.isHidden = !onWash }
        if editorScroll.drawsBackground == onWash { editorScroll.drawsBackground = !onWash }
        if textView.drawsBackground == onWash { textView.drawsBackground = !onWash }
        // The secondary label color is under 4.5:1 even on the plain
        // background; on the wash status text takes the label color.
        let status: NSColor = onWash ? .labelColor : .secondaryLabelColor
        for label in [statusLabel, cueStatusLabel, sendStatusLabel] where label.textColor != status {
            label.textColor = status
        }
        var headerInk = NSColor.labelColor
        if onWash, case .identity(_, _, let tokens) = content {
            let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            headerInk = appearanceColor(dark ? tokens.dark.foregroundSrgb : tokens.light.foregroundSrgb)
        }
        for label in headerLabels where label.textColor != headerInk { label.textColor = headerInk }
        var plate: CGColor?
        if tinted {
            appearance.performAsCurrentDrawingAppearance { plate = NSColor.windowBackgroundColor.cgColor }
        }
        applyBannerPlate(plate)
    }

    /// Tinted modes put every warning banner on the window's neutral
    /// plate, including recipient-fence banners created later.
    func applyBannerPlate(_ plate: CGColor?) {
        bannerPlate = plate
        let banners: [NSView] = [crossAccountBannerView, externalEditBanner]
            + recipientFenceBanners.arrangedSubviews
        for banner in banners {
            banner.wantsLayer = true
            banner.layer?.backgroundColor = plate
            banner.layer?.cornerRadius = plate == nil ? 0 : 6
        }
    }

    /// Send names the account in Color Wash and Strong, filled with the
    /// marker and labelled in its ink (spec/08 "Send as the account").
    private func renderSendAsAccount(_ mode: ComposeCueMode?, content: IdentityStripView.Content) {
        let named = ComposeCuePresentation.sendAsAccount(
            mode: mode, content: content, identity: identityControls.model.selectedIdentity,
            appearance: identityStrip.strip.effectiveAppearance)
        guard named != sendAsAccount else { return }
        sendAsAccount = named
        guard let named else {
            sendButton.bezelColor = nil
            sendButton.title = "Send"
            sendButton.setAccessibilityLabel(nil)
            return
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingMiddle
        sendButton.bezelColor = named.fill
        sendButton.attributedTitle = NSAttributedString(
            string: named.title,
            attributes: [
                .foregroundColor: named.ink, .paragraphStyle: paragraph,
                .font: sendButton.font ?? .systemFont(ofSize: NSFont.systemFontSize),
            ])
        sendButton.setAccessibilityLabel(named.accessibilityLabel)
    }

    /// The reply line shows for a reply or reply-all once its account's
    /// name is read, whichever account that is (spec/08 "Reply line").
    private func renderReplyLine() {
        let accountId = model.draft?.replyAccountId
        if accountId != replyAccountId {
            replyAccountId = accountId
            replyAccountName = nil
            replyAccountTask?.cancel()
            if let accountId, let source = replyAccountSource {
                replyAccountTask = Task { [weak self] in
                    let name: String
                    do {
                        let accounts = try await source.accounts()
                        name = accounts.first { $0.accountId.utf8.elementsEqual(accountId.utf8) }?
                            .displayName ?? "an account Sweetbriar can't find"
                    } catch {
                        name = "an account Sweetbriar couldn't read"
                    }
                    guard let self, !Task.isCancelled, !finished, replyAccountId == accountId else { return }
                    replyAccountName = name
                    renderReplyLine()
                }
            }
        }
        let shown: (id: String, name: String)? = accountId.flatMap { id in replyAccountName.map { (id, $0) } }
        if let shown {
            replyLine.show(accountId: shown.id, accountName: shown.name, appearance: appearance?.appearance)
        }
        guard replyLine.isHidden == (shown != nil) else { return }
        // A hidden arranged view leaves the hierarchy: move the wash's
        // anchor off the reply line before hiding it and onto it after
        // showing it.
        if shown == nil {
            washBelowReplyLine?.isActive = false
            replyLine.isHidden = true
            washBelowSubject?.isActive = true
        } else {
            washBelowSubject?.isActive = false
            replyLine.isHidden = false
            washBelowReplyLine?.isActive = true
        }
    }

    private func renderSendChrome() {
        sendButton.isEnabled = canSendNow
        sendLaterButton.isEnabled = canSendNow
        if recipientFence.isBlocking, identityControls.model.selectedIdentity != nil {
            let help = RecipientFencePresentation.sendHelp(
                addresses: recipientFence.blocked.map(\.address), sendingName: fenceSendingName())
            sendButton.toolTip = help
            sendButton.setAccessibilityHelp(help)
        } else {
            sendButton.toolTip =
                sendModel == nil
                ? "Sending needs an archive that can write and a sending identity."
                : "Send from your Proton or Microsoft 365 address."
            sendButton.setAccessibilityHelp(nil)
        }
        guard let sendModel else {
            sendBar.isHidden = true
            return
        }
        switch sendModel.state {
        // An envelope carries the countdown and Undo Send itself; this
        // bar is what a hold shows without one.
        case .held(_, let remaining) where sendOff == nil:
            sendBar.isHidden = false
            undoSendButton.isHidden = false
            undoSendButton.isEnabled = true
            openOutBoxButton.isHidden = true
            sendStatusLabel.stringValue = sendModel.undoError.map {
                "Sending in \(remaining) s. Couldn't undo: \($0)"
            } ?? "Sending in \(remaining) s" + (sendModel.reminderError.map { ". \($0)" } ?? "")
        case .scheduled(let message):
            sendBar.isHidden = false
            undoSendButton.isHidden = true
            openOutBoxButton.isHidden = false
            sendStatusLabel.stringValue = message ?? "The message is scheduled."
        case .failed(let message):
            sendBar.isHidden = false
            undoSendButton.isHidden = true
            openOutBoxButton.isHidden = true
            sendStatusLabel.stringValue = message
        case .committed(let message):
            openOutBoxButton.isHidden = false
            sendBar.isHidden = false
            undoSendButton.isHidden = true
            sendStatusLabel.stringValue = message
        default:
            let choices = Self.replyChoices(
                reminder: sendModel.reminder, unlessAnswered: sendModel.unlessAnswered)
            sendBar.isHidden = choices == nil
            undoSendButton.isHidden = true
            openOutBoxButton.isHidden = true
            sendStatusLabel.stringValue = choices ?? ""
        }
    }

    /// Show a held send as its postmarked envelope, and take the
    /// envelope away when the hold ends one way or the other
    /// (docs/design/postmark.md). Without a resolved identity there is
    /// no envelope, and the status line above carries the countdown.
    private func renderSendOff() {
        guard let sendModel else { return }
        switch sendModel.state {
        case .held(let attemptId, let remaining):
            if sendOff == nil, !sendOffIsLeaving { presentSendOff(attemptId: attemptId, seconds: remaining) }
            sendOff?.update(remaining: remaining, undoError: sendModel.undoError, isUndoing: false)
        case .sending:
            // An Undo Send in flight: the attempt is still held.
            sendOff?.update(remaining: nil, undoError: nil, isUndoing: true)
        case .idle:
            if sendOff != nil, !sendOffIsLeaving { endSendOff(returningLetter: true) }
        case .failed, .committed, .scheduled:
            // Undo came too late. The letter is on its way, so the
            // envelope leaves; it never unfolds mail that is being sent.
            if sendOff != nil, !sendOffIsLeaving { endSendOff(returningLetter: false) }
        }
    }

    private func presentSendOff(attemptId: String, seconds: Int) {
        guard !finished, !isClosing, let window, let content = window.contentView, let stack = contentStack,
            let draft = model.content, let identity = identityControls.model.selectedIdentity,
            case .identity(_, let monogram, _) = identityStrip.strip.content
        else { return }
        let strip = identityStrip.strip
        let options = displayOptions()
        let contrast = strip.contrastOptions()
        let palette = SendOffPalette.resolve(
            content: strip.content,
            mode: ComposeCuePresentation.renderedMode(
                cue?.mode, increaseContrast: options.increaseContrast,
                reduceTransparency: options.reduceTransparency),
            appearance: strip.effectiveAppearance, increaseContrast: contrast.increase,
            differentiate: contrast.differentiate)
        let letter = SendOffLetter(identity: identity, monogram: monogram, content: draft, attemptId: attemptId)
        // Everything below the title bar is the letter that folds.
        let area = content.convert(window.contentLayoutRect, from: nil)
        let overlay = SendOffView(
            scene: SendOffView.Scene(
                letter: letter, palette: palette,
                snapshot: SendOffSnapshot.capture(
                    content, rect: area, background: window.backgroundColor ?? .windowBackgroundColor),
                logo: strip.logo, holdSeconds: seconds, reduceMotion: reduceMotion(),
                textScale: EnvelopeArt.textScale(
                    bodyPointSize: NSFont.preferredFont(forTextStyle: .body).pointSize)))
        overlay.onUndo = { [weak self] in self?.undoSend() }
        overlay.playSound = { SendOffSound.shared.play($0) }
        overlay.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            overlay.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            NSLayoutConstraint(
                item: overlay, attribute: .top, relatedBy: .equal, toItem: window.contentLayoutGuide,
                attribute: .top, multiplier: 1, constant: 0),
        ])
        if sendOffFocus == nil { sendOffFocus = focusedView() }
        stack.isHidden = true
        sendOff = overlay
        window.makeFirstResponder(overlay)
        overlay.arrive()
        announceRoute(letter.announcement(seconds: seconds))
    }

    /// The hold ended: hand the envelope to its departure, so the state
    /// change that follows doesn't also unfold it. Answers the envelope
    /// to send off, or nil when there is nothing to animate.
    private func beginSendOffDeparture() -> SendOffView? {
        guard let overlay = sendOff, !sendOffIsLeaving else { return nil }
        // Claimed even when nothing will move. The model is `idle` after
        // an undo and after the hold alike; only this tells them apart,
        // and a letter that went must never unfold or be called cancelled.
        sendOffIsLeaving = true
        // A window already closing takes its envelope with it.
        guard !finished, !isClosing else { return nil }
        return overlay
    }

    private func endSendOff(returningLetter: Bool) {
        guard let overlay = sendOff else { return }
        sendOffIsLeaving = true
        Task { @MainActor [weak self] in
            if returningLetter { await overlay.returnLetter() } else { await overlay.depart() }
            self?.removeSendOff(overlay, cancelled: returningLetter)
        }
    }

    /// Put the editor back where the envelope was, with the keyboard
    /// where it had been.
    private func removeSendOff(_ overlay: SendOffView, cancelled: Bool) {
        guard sendOff === overlay else { return }
        contentStack?.isHidden = false
        overlay.removeFromSuperview()
        sendOff = nil
        sendOffIsLeaving = false
        let focus = sendOffFocus
        let selection = sendOffSelection
        sendOffFocus = nil
        sendOffSelection = nil
        guard !finished, !isClosing, let window else { return }
        // Re-enable the editor first: a field still frozen refuses the
        // keyboard.
        render()
        let wanted = focus.flatMap { $0.window === window ? $0 : nil } ?? textView
        if !window.makeFirstResponder(wanted) { window.makeFirstResponder(textView) }
        // A field takes the keyboard with everything selected, where one
        // keystroke would replace it all. Give it the selection it had,
        // or the caret at its end when that is no longer known.
        if let field = wanted as? NSTextField, let editor = field.currentEditor() {
            let length = editor.string.utf16.count
            if let selection, NSMaxRange(selection) <= length {
                editor.selectedRange = selection
            } else {
                editor.selectedRange = NSRange(location: length, length: 0)
            }
        }
        if cancelled { announceRoute("Send cancelled. Editing restored.") }
    }

    private func render(routeChanged: Bool = false) {
        // A send in flight or a held attempt owns the window: the draft
        // can no longer be edited (spec/08).
        let busy = sendModel?.isBusy ?? false
        let editable = model.content != nil && !isClosing && !finished && keepingBoth == nil
            && keepBothIntent == nil && !busy
        subjectField.isEditable = editable
        // A body out in an external editor is read-only; recipients,
        // subject and attachments stay editable (spec/08).
        textView.isEditable = editable && externalEdit == nil
        modeControl.isEnabled = editable && externalEdit == nil
        for field in recipientFields { field.control.isEditable = editable }
        saveButton.isEnabled = editable && canWrite() && !model.isSaving && model.conflict == nil
        retryDraftButton.isHidden = model.content != nil || model.failure == nil || model.isLoading
            || isClosing || finished
        retryDraftButton.isEnabled = model.content == nil && model.failure != nil && !model.isLoading
            && !isClosing && !finished
        attachmentControls.render()
        renderCrossAccountBanner()
        renderRecipientFence()
        renderExternalEditBanner()
        renderReplyLine()
        // The envelope first: it pictures the window before the status
        // bar below could change the layout, and that bar then leaves
        // the countdown to it.
        renderSendOff()
        renderSendChrome()
        abandonButton.isEnabled = !isClosing && !finished && keepingBoth == nil
        keepBothButton.isHidden = model.conflict == nil || openCopy == nil
        keepBothButton.isEnabled = !isClosing && !finished && keepingBoth == nil && canWrite()
        if let content = model.content, !model.isDirty, !textView.hasMarkedText() {
            if !subjectField.stringValue.utf8.elementsEqual(content.subject.utf8) {
                subjectField.stringValue = content.subject
            }
            if !textView.string.utf8.elementsEqual(content.bodySource.utf8) {
                textView.string = content.bodySource
            }
            toRecipients.load(content.to)
            ccRecipients.load(content.cc)
            bccRecipients.load(content.bcc)
            modeControl.selectedSegment = content.format == .plain ? 0 : 1
            textView.mode = content.format == .plain ? .plain : .markdown
        }
        window?.isDocumentEdited = model.isDirty || recipientFields.contains(where: \.isPending)
        identityControls.appearanceSnapshot = appearance?.appearance
        identityControls.render()
        let stripContent: IdentityStripView.Content
        if let content = model.content {
            if content.identityId != nil && identityControls.isCatalogLoading
                && identityControls.model.selectedIdentity == nil
            {
                stripContent = .unavailable(label: "Loading sending identity…")
            } else if appearanceReadPending, let identity = identityControls.model.selectedIdentity {
                stripContent = .unavailable(
                    label: "Loading appearance: \(IdentityStripContent.label(for: identity))")
            } else {
                stripContent = IdentityStripContent.resolve(
                    route: content.identityId, identity: identityControls.model.selectedIdentity,
                    appearance: appearance?.appearance)
            }
        } else {
            stripContent = .unavailable(
                label: model.failure == nil ? "Loading sending identity…" : "Sending identity unavailable")
        }
        identityStrip.setContent(stripContent, routeChanged: routeChanged)
        identityStrip.strip.logo = stripLogo(stripContent)
        identityStrip.strip.colorName = stripColorName()
        renderChrome()
        window?.title = IdentityStripContent.windowTitle(
            subject: model.content?.subject ?? "", identity: identityControls.model.selectedIdentity)
        if closeIntent == .abandonEdits || closeIntent == .deletion {
            statusLabel.stringValue =
                model.isSaving ? "Waiting for an in-progress save…" : "Closing without another save…"
        } else if keepingBoth != nil {
            statusLabel.stringValue = "Saving your text as a new draft…"
        } else if let failure = keepBothFailure {
            statusLabel.stringValue =
                keepBothIntent == nil
                ? "Keep Both: \(failure.localizedDescription) Your text remains here."
                : "Keep Both didn't finish: \(failure.localizedDescription) Your text remains here; try Keep Both again, or explicitly close without saving."
        } else if model.conflict != nil {
            statusLabel.stringValue =
                openCopy == nil
                ? "Another window saved this draft. Your text remains here. Keep editing or explicitly close without saving."
                : "Another window saved this draft. Your text remains here. Keep Both saves it as a new draft in its own window, or explicitly close without saving."
        } else if let failure = model.failure {
            statusLabel.stringValue =
                model.content == nil
                ? "Couldn't load the draft: \(failure.localizedDescription) Retry Draft, or close this window."
                : "Draft error: \(failure.localizedDescription) Try Save again, keep editing, or explicitly close without saving."
        } else if identityControls.isDeciding {
            statusLabel.stringValue = "Choose Keep Text, Append Signature, or Cancel. From has not changed."
        } else if let problem = identityControls.model.problem ?? identityControls.problem {
            statusLabel.stringValue = problem
        } else if case .failed(let error) = identityControls.model.readState {
            statusLabel.stringValue =
                "Identity catalog: \(error.localizedDescription) Try Refresh Identities."
        } else if let field = recipientFields.first(where: { $0.problem != nil }) {
            statusLabel.stringValue =
                "\(field.control.accessibilityLabel() ?? "Recipient"): \(field.problem ?? "Input is not ready.")"
        } else if recipientFields.contains(where: \.isPending) {
            statusLabel.stringValue = "Recipient input is not saved. Finish the address or try Save again."
        } else if model.isLoading && model.content == nil {
            statusLabel.stringValue = "Loading draft…"
        } else if model.isSaving || isClosing {
            statusLabel.stringValue = "Saving…"
        } else if !canWrite() && (model.isDirty || model.baseRevisionId == nil) {
            statusLabel.stringValue =
                "Writes are unavailable. Keep this window open or explicitly close without saving."
        } else if model.isDirty || model.baseRevisionId == nil {
            statusLabel.stringValue = "Not saved"
        } else {
            statusLabel.stringValue = "Saved"
        }
    }

    @objc private func retryDraft(_ sender: Any?) {
        guard model.content == nil, model.failure != nil, !model.isLoading,
              retryDraftButton.isEnabled, !isClosing, !finished else { return }
        retryDraftButton.isEnabled = false
        startLoad(movingFocusAfterRetry: true)
    }
}

/// Queries remain usable, but every unbegun write rechecks current health.
/// The native service still performs its own authoritative admission check.
@MainActor
private final class ComposeSavePolicy: DraftStore {
    private let source: any DraftStore
    private let canWrite: @MainActor () -> Bool
    init(source: any DraftStore, canWrite: @escaping @MainActor () -> Bool) {
        self.source = source
        self.canWrite = canWrite
    }
    func draft(id: String) async throws -> Draft { try await source.draft(id: id) }
    func saveDraft(
        idempotencyKey: String, draftId: String, baseRevisionId: String?,
        content: DraftContent
    ) async throws -> DraftSaved {
        try requireWrites()
        return try await source.saveDraft(
            idempotencyKey: idempotencyKey, draftId: draftId,
            baseRevisionId: baseRevisionId, content: content)
    }
    func discardDraft(idempotencyKey: String, draftId: String) async throws -> Receipt {
        try requireWrites()
        return try await source.discardDraft(idempotencyKey: idempotencyKey, draftId: draftId)
    }
    func publishDraftAttachment(file: URL) async throws -> DraftAttachmentObject {
        try requireWrites()
        return try await source.publishDraftAttachment(file: file)
    }
    func publishDraftAttachment(bytes: Data) async throws -> DraftAttachmentObject {
        try requireWrites()
        return try await source.publishDraftAttachment(bytes: bytes)
    }
    func republishDraftAttachment(
        draftId: String, revisionId: String, reference: DraftAttachmentRef
    ) async throws -> DraftAttachmentObject {
        try requireWrites()
        return try await source.republishDraftAttachment(
            draftId: draftId, revisionId: revisionId, reference: reference)
    }
    private func requireWrites() throws {
        guard canWrite() else {
            // A local refusal: no command began, so nothing can have
            // committed and no intent should be replayed.
            throw CoreFailure.localRefusal(
                reason:
                    "Archive writes are unavailable. Keep this draft open or explicitly close without saving."
            )
        }
    }
}

// MARK: Menu commands (File → Save and Attach Files…, Message → Send,
// Format → Make Plain Text)

extension ComposeWindowController: ComposeCommands {
    /// File → Save (⌘S): the Save button's explicit save.
    @objc func saveDraft(_ sender: Any?) {
        guard saveButton.isEnabled else { return }
        saveNow()
    }

    /// File → Attach Files… (⇧⌘A): the Attach… button's file sheet.
    @objc func attachFiles(_ sender: Any?) {
        guard attachmentControls.attachButton.isEnabled else { return }
        attachmentControls.chooseFiles()
    }

    /// Message → Send (⇧⌘D): the Send button, with its admission.
    @objc func sendMessage(_ sender: Any?) {
        guard sendButton.isEnabled else { return }
        send()
    }

    /// Message → Send Later…: ask for a time, with Send's admission.
    @objc func sendMessageLater(_ sender: Any?) {
        guard canSendNow, let window, window.attachedSheet == nil else { return }
        let range = SendLater.range(now: Date())
        let picker = NSDatePicker()
        picker.datePickerStyle = .textFieldAndStepper
        picker.datePickerElements = [.yearMonthDay, .hourMinute]
        picker.minDate = range.lowerBound
        picker.maxDate = range.upperBound
        picker.dateValue = SendLater.choices(now: Date()).first?.time ?? range.lowerBound
        picker.setAccessibilityLabel("Send at")
        picker.setAccessibilityIdentifier("sendLaterTime")
        picker.sizeToFit()

        let alert = NSAlert()
        alert.messageText = "When should this message be sent?"
        alert.informativeText = Self.sendLaterNote
        alert.accessoryView = picker
        alert.addButton(withTitle: "Schedule")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = picker
        sendLaterAlert = alert
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            sendLaterAlert = nil
            guard response == .alertFirstButtonReturn else { return }
            schedule(at: picker.dateValue)
        }
    }

    /// What scheduling depends on: this Mac sends it (spec/05 step 2).
    static let sendLaterNote =
        "Sweetbriar must be open then. If it opens up to 4 hours late, it sends the message at once. "
        + "Later than that, it asks you first."

    /// Format → Make Plain Text or Make Markdown (⇧⌘T): the format
    /// control's other segment, as one edit of the draft.
    @objc func toggleComposeFormat(_ sender: Any?) {
        guard modeControl.isEnabled else { return }
        modeControl.selectedSegment = modeControl.selectedSegment == 0 ? 1 : 0
        modeChanged()
    }
}

// MARK: Send Later (spec/08 "Sending")

extension ComposeWindowController: NSMenuDelegate {
    /// The first item is the button's own face.
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === sendLaterButton.menu else { return }
        while menu.items.count > 1 { menu.removeItem(at: 1) }
        for choice in SendLater.choices(now: Date()) {
            let item = NSMenuItem(title: choice.title, action: #selector(scheduleSend(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = choice.time
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let other = NSMenuItem(
            title: "Choose a Time…", action: #selector(sendMessageLater(_:)), keyEquivalent: "")
        other.target = self
        menu.addItem(other)
        menu.addItem(.separator())
        if model.draft?.replyToOccurrenceId != nil {
            let unless = NSMenuItem(
                title: "Don't Send If Someone Replies First",
                action: #selector(toggleUnlessAnswered(_:)), keyEquivalent: "")
            unless.target = self
            unless.state = sendModel?.unlessAnswered == true ? .on : .off
            menu.addItem(unless)
        }
        let remind = NSMenuItem(title: "Remind Me If Nobody Replies", action: nil, keyEquivalent: "")
        remind.submenu = reminderMenu()
        menu.addItem(remind)
        menu.addItem(.separator())
        // A menu can't carry a sheet's explanation, so it says the one
        // thing a preset depends on.
        let note = NSMenuItem(title: "Sweetbriar must be open then", action: nil, keyEquivalent: "")
        note.isEnabled = false
        menu.addItem(note)
    }

    private func reminderMenu() -> NSMenu {
        let menu = NSMenu()
        for reminder in ReplyReminder.allCases {
            let item = NSMenuItem(
                title: reminder.title, action: #selector(chooseReminder(_:)), keyEquivalent: "")
            item.target = self
            item.tag = reminder.rawValue
            item.state = sendModel?.reminder == reminder ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    @objc private func toggleUnlessAnswered(_ sender: Any?) {
        guard canSendNow else { return }
        sendModel?.unlessAnswered.toggle()
    }

    @objc private func chooseReminder(_ sender: NSMenuItem) {
        guard canSendNow, let reminder = ReplyReminder(rawValue: sender.tag) else { return }
        sendModel?.reminder = reminder
    }

    /// What the send bar says before sending: the choices in Send Later's
    /// menu, which is closed while the user writes. Nil without any.
    static func replyChoices(reminder: ReplyReminder, unlessAnswered: Bool) -> String? {
        var lines: [String] = []
        if unlessAnswered { lines.append("If you send this later, it goes out only if nobody replies first.") }
        switch reminder {
        case .never: break
        case .oneDay: lines.append("You'll be reminded after 1 day if nobody replies.")
        case .threeDays: lines.append("You'll be reminded after 3 days if nobody replies.")
        case .oneWeek: lines.append("You'll be reminded after 1 week if nobody replies.")
        }
        return lines.isEmpty ? nil : lines.joined(separator: " ")
    }
}

// MARK: Paste as Markdown (spec/08 "Paste")

extension ComposeWindowController: NSMenuItemValidation {
    /// Enabled only for an editable Markdown body that has focus, with
    /// HTML on the pasteboard and no sheet already open.
    var canPasteAsMarkdown: Bool {
        pasteSource != nil && pasteSheet == nil && window?.attachedSheet == nil
            && window?.firstResponder === textView
            && textView.isEditable && textView.mode == .markdown && !textView.hasMarkedText()
            && pasteboard.availableType(from: [.html]) != nil
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(pasteAsMarkdown(_:)): return canPasteAsMarkdown
        case #selector(insertImage(_:)): return canInsertImage
        case #selector(editInExternalEditor(_:)): return canEditExternally
        // The menu admits exactly what the window's own controls admit.
        case #selector(saveDraft(_:)): return saveButton.isEnabled && window?.attachedSheet == nil
        case #selector(sendMessage(_:)), #selector(sendMessageLater(_:)):
            return sendButton.isEnabled && window?.attachedSheet == nil
        case #selector(attachFiles(_:)):
            return attachmentControls.attachButton.isEnabled && window?.attachedSheet == nil
        case #selector(toggleComposeFormat(_:)):
            menuItem.title = modeControl.selectedSegment == 0 ? "Make Markdown" : "Make Plain Text"
            return modeControl.isEnabled && window?.attachedSheet == nil
        default: return true
        }
    }

    /// Edit ▸ Paste as Markdown (⌥⌘V): capture the HTML once, convert it
    /// in the core, and insert the source only when the user confirms.
    @objc func pasteAsMarkdown(_ sender: Any?) {
        guard canPasteAsMarkdown, let pasteSource, let window,
            let html = pasteboard.string(forType: .html)
        else { return }
        let sheet = PasteMarkdownSheet()
        pasteSheet = sheet
        sheet.begin(on: window) { [weak self] markdown in
            guard let self else { return }
            pasteConversion?.cancel()
            pasteConversion = nil
            pasteSheet = nil
            // The body can stop taking edits while the sheet is open;
            // say so rather than closing on a silent no-op.
            if let markdown, !textView.insertMarkdownPaste(markdown) { NSSound.beep() }
        }
        // A sheet dismissed mid-conversion cancels this task; a late
        // answer must not reach it, whatever the call threw.
        pasteConversion = Task { [weak sheet] in
            do {
                let converted = try await pasteSource.markdownFromHtml(html: html)
                guard !Task.isCancelled else { return }
                sheet?.show(.ready(converted))
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                let reason = (error as? CoreFailure)?.errorDescription ?? error.localizedDescription
                sheet?.show(.refused(reason))
            }
        }
    }
}

// MARK: Inline images (spec/08 "Inline images")

extension ComposeWindowController: ComposerImagePasting {
    /// Enabled for an editable Markdown body with no sheet open.
    var canInsertImage: Bool {
        window?.attachedSheet == nil && attachmentControls.canInsertImages
    }

    /// Edit ▸ Insert Image…: pick PNG, JPEG or GIF files to insert.
    @objc func insertImage(_ sender: Any?) {
        guard canInsertImage else { return }
        attachmentControls.chooseImages()
    }

    func canPasteImage() -> Bool {
        attachmentControls.canInsertImages && ComposeAttachmentControls.holdsPastedImage(pasteboard)
    }

    func pasteImage() -> Bool {
        attachmentControls.pasteImage(from: pasteboard)
    }
}

// MARK: External editor (spec/08 "External editor", M4.4e4)

extension ComposeWindowController {
    /// Enabled for an editable body with no edit already out.
    var canEditExternally: Bool {
        externalEditor != nil && externalEdit == nil && model.content != nil
            && textView.isEditable && !textView.hasMarkedText() && window?.attachedSheet == nil
    }

    /// Edit ▸ Edit in External Editor (⇧⌘E): write the body to a private
    /// file, open it in the default app for its type, and keep the body
    /// read-only while it is out. A file no app opens leaves the body
    /// editable, says why and is deleted.
    @objc func editInExternalEditor(_ sender: Any?) {
        guard canEditExternally, let externalEditor else { return }
        let body = textView.string
        let format: ComposeFormat = textView.mode == .plain ? .plain : .markdown
        let file: URL
        do {
            file = try ExternalEditFiles.create(body: body, format: format, in: externalEditor.root)
        } catch {
            statusLabel.stringValue = Self.reason(error)
            return
        }
        guard let appName = externalEditor.opener.applicationName(for: file) else {
            ExternalEditFiles.remove(file)
            statusLabel.stringValue = "No app can open \(file.lastPathComponent) files."
            return
        }
        let watch = ExternalEditWatch(file: file, original: body)
        watch.onChange = { [weak self] text in self?.applyExternalEdit(text) }
        watch.onFailureChange = { [weak self] in self?.renderExternalEditBanner() }
        let edit = ExternalEdit(watch: watch, appName: appName)
        externalEdit = edit
        watch.start()
        render()
        let opener = externalEditor.opener
        Task { [weak self] in
            do {
                try await opener.open(file)
            } catch {
                guard let self, externalEdit === edit else { return }
                endExternalEdit(discarding: true)
                statusLabel.stringValue = "\(appName) couldn't open the message: \(Self.reason(error))"
            }
        }
    }

    /// Each change replaces the whole body as one undoable edit and
    /// goes through autosave as any edit.
    private func applyExternalEdit(_ text: String) {
        guard externalEdit != nil, !isClosing, !textView.hasMarkedText() else { return }
        let undo = window?.undoManager
        // The body is read-only while the edit is out; only this
        // replacement may change it.
        textView.isEditable = true
        textView.breakUndoCoalescing()
        undo?.beginUndoGrouping()
        let replaced = textView.replaceSourceUndoably(text)
        undo?.setActionName("External Edit")
        undo?.endUndoGrouping()
        textView.breakUndoCoalescing()
        textView.isEditable = false
        // The text view's change notification captured the edit.
        if !replaced { NSSound.beep() }
        render()
    }

    /// Done: wait for quiet, read once more and end the edit. An invalid
    /// read keeps it open, its reason in the banner, and answers false.
    @discardableResult
    func finishExternalEdit() async -> Bool {
        guard let edit = externalEdit else { return true }
        guard !edit.isFinishing else { return false }
        edit.isFinishing = true
        renderExternalEditBanner()
        let failure = await edit.watch.finish()
        edit.isFinishing = false
        guard externalEdit === edit else { return failure == nil }
        if failure == nil { externalEdit = nil }
        render()
        return failure == nil
    }

    /// End the edit without reading it: the file and its directory go.
    private func endExternalEdit(discarding: Bool) {
        guard let edit = externalEdit else { return }
        if discarding { edit.watch.discard() } else { edit.watch.stop() }
        externalEdit = nil
        render()
    }

    /// Close and quit first end an edit as Done does; when that read is
    /// invalid they ask whether to discard the external edits. False
    /// keeps the window open.
    private func settleExternalEdit() async -> Bool {
        guard externalEdit != nil else { return true }
        if let externalSettle { return await externalSettle.value }
        let task = Task { [self] () -> Bool in
            defer { externalSettle = nil }
            if await finishExternalEdit() { return true }
            guard await confirmDiscardExternalEdits() else { return false }
            endExternalEdit(discarding: true)
            return true
        }
        externalSettle = task
        return await task.value
    }

    private func confirmDiscardExternalEdits() async -> Bool {
        // Done's read still in flight, or another sheet up: nothing to ask yet.
        guard let window, window.attachedSheet == nil, let failure = externalEdit?.watch.failure else {
            statusLabel.stringValue = "Finish the external edit before closing this draft."
            return false
        }
        let alert = NSAlert()
        alert.messageText = "Discard the external edits?"
        alert.informativeText =
            "\(failure.message) Discarding keeps the message as it is here and deletes the edited file."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Discard External Edits").hasDestructiveAction = true
        externalDiscardAlert = alert
        let response = await alert.beginSheetModal(for: window)
        externalDiscardAlert = nil
        return response == .alertSecondButtonReturn
    }

    private func renderExternalEditBanner() {
        guard let edit = externalEdit else {
            externalEditBanner.isHidden = true
            return
        }
        externalEditBanner.isHidden = false
        externalEditLabel.stringValue =
            edit.watch.failure?.message
            ?? "Editing in \(edit.appName). Changes you save there appear here."
        externalEditDoneButton.isEnabled = !edit.isFinishing && !isClosing
    }

    @objc private func externalEditDone(_ sender: Any?) {
        Task { await finishExternalEdit() }
    }

    private static func reason(_ error: any Error) -> String {
        (error as? CoreFailure)?.errorDescription ?? error.localizedDescription
    }
}
