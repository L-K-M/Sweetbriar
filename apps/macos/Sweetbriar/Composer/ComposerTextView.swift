// The composer probe's editor (plan M0.11, spec/08 "Composer"): an
// `NSTextView` on TextKit 2 that live-styles Markdown source as
// presentation only — the display attributes ride on each paragraph's
// `NSTextParagraph`, never into the text storage — and whose
// formatting commands edit the source's `**`/`*` markers as one
// undoable edit. Nothing here touches `layoutManager`, which would
// drop the view into TextKit 1 compatibility mode for good.

import AppKit

/// The composer's editing mode (spec/08 "Composer"): plain text, or
/// Markdown with live styling. The probe window persists it under
/// one defaults key, defaulting to Markdown.
enum ComposerMode: String {
    case plain
    case markdown

    /// The defaults key the probe's mode persists under.
    private static let defaultsKey = "debug.composerProbe.mode"

    /// The stored mode — `.markdown` when unset or unknown.
    static var stored: ComposerMode {
        get {
            guard let raw = UserDefaults.standard.string(
                forKey: Self.defaultsKey
            ) else {
                return .markdown
            }
            return ComposerMode(rawValue: raw) ?? .markdown
        }
        set {
            UserDefaults.standard.set(
                newValue.rawValue,
                forKey: Self.defaultsKey
            )
        }
    }
}

/// The Markdown-aware text view. It builds its own TextKit 2 stack —
/// content storage, layout manager, container — so the content
/// storage's delegate can restyle each paragraph for display.
@MainActor
final class ComposerTextView: NSTextView {

    /// The TextKit 2 content storage backing the view — kept so the
    /// delegate can read the paragraph source and a mode switch can
    /// regenerate the elements it already answered.
    private let contentStorage = NSTextContentStorage()

    /// Plain or Markdown. Switching restyles the document so the
    /// delegate runs again for every paragraph, and sets the text
    /// substitutions the mode allows.
    var mode: ComposerMode = .markdown {
        didSet {
            guard mode != oldValue else { return }
            applySubstitutions()
            restyle(NSRange(location: 0, length: (string as NSString).length))
        }
    }

    /// Markdown source is literal (spec/08 "Composer"): punctuation can
    /// carry formatting or appear in code, so Markdown mode turns off
    /// smart quotes, smart dashes and text replacement. Entering plain mode
    /// applies the current system text settings.
    private func applySubstitutions() {
        let literal = mode == .markdown
        isAutomaticQuoteSubstitutionEnabled =
            !literal && NSSpellChecker.isAutomaticQuoteSubstitutionEnabled
        isAutomaticDashSubstitutionEnabled =
            !literal && NSSpellChecker.isAutomaticDashSubstitutionEnabled
        isAutomaticTextReplacementEnabled =
            !literal && NSSpellChecker.isAutomaticTextReplacementEnabled
    }

    /// Receives files dropped on the editor (spec/08 "Attachments"), so
    /// they attach instead of inserting their paths as text. Nil keeps
    /// AppKit's own drop handling (the composer probe).
    var fileDropHandler: (@MainActor ([URL]) -> Bool)?

    private func droppedFiles(_ sender: any NSDraggingInfo) -> [URL]? {
        guard fileDropHandler != nil else { return nil }
        let urls = ComposeAttachmentControls.fileURLs(on: sender.draggingPasteboard)
        return urls.isEmpty ? nil : urls
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        droppedFiles(sender) == nil ? super.draggingEntered(sender) : .copy
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        droppedFiles(sender) == nil ? super.draggingUpdated(sender) : .copy
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let urls = droppedFiles(sender), let fileDropHandler else {
            return super.performDragOperation(sender)
        }
        return fileDropHandler(urls)
    }

    /// Whether the view still runs TextKit 2 — the probe window's
    /// status line reads it, and the tests assert it stays true.
    /// `false` means a TextKit 1 API slipped in and forced
    /// compatibility mode.
    var isOnTextKit2: Bool {
        textLayoutManager != nil
    }

    init() {
        // The manual TextKit 2 stack (Apple's `init(frame:textContainer:)`
        // recipe): the content storage owns the text storage, the
        // layout manager lays out, the container bounds the text.
        // Handing the container to `init(frame:textContainer:)` puts
        // the text view on TextKit 2 (`textLayoutManager` non-nil).
        let layoutManager = NSTextLayoutManager()
        let container = NSTextContainer(
            size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        )
        layoutManager.textContainer = container
        contentStorage.addTextLayoutManager(layoutManager)
        super.init(frame: .zero, textContainer: container)

        contentStorage.delegate = self
        allowsUndo = true
        isRichText = false
        // Edit → Find and Find and Replace use the scroll view's find bar.
        usesFindBar = true
        isIncrementalSearchingEnabled = true
        // Natural direction: right-to-left text is the composer's to
        // honor, never to force (spec/08).
        baseWritingDirection = .natural
        font = .systemFont(ofSize: NSFont.systemFontSize)
        setAccessibilityLabel("Message body")
        applySubstitutions()
    }

    required init?(coder: NSCoder) {
        fatalError("ComposerTextView is built in code")
    }

    /// Native signature insertion uses the same TextKit 2 edit/undo machinery
    /// as typing. Its caller owns the group that also restores the route.
    func replaceSourceUndoably(_ source: String) -> Bool {
        guard isEditable, !hasMarkedText(), let textStorage else { return false }
        let range = NSRange(location: 0, length: string.utf16.count)
        guard shouldChangeText(in: range, replacementString: source) else { return false }
        let selection = selectedRange()
        contentStorage.performEditingTransaction {
            put(source, in: range, of: textStorage)
        }
        didChangeText()
        let value = source as NSString
        let location = min(selection.location, value.length)
        let length = min(selection.length, value.length - location)
        // A caret has no characters to complete: AppKit would answer with
        // the one after it, and the next key would replace that.
        let whole = value.rangeOfComposedCharacterSequences(for: NSRange(location: location, length: length))
        setSelectedRange(length == 0 ? NSRange(location: whole.location, length: 0) : whole)
        return true
    }

    /// Text put into an empty body has no neighbour to take its font and
    /// color from, so it takes those of typed text.
    private func put(_ source: String, in range: NSRange, of storage: NSTextStorage) {
        guard storage.length == 0 else { return storage.replaceCharacters(in: range, with: source) }
        storage.replaceCharacters(
            in: range, with: NSAttributedString(string: source, attributes: typingAttributes))
    }

    /// Paste as Markdown's insertion (spec/08 "Paste"): the source
    /// replaces the selection as one undoable edit of its own, never
    /// coalesced with the typing around it.
    @discardableResult
    func insertMarkdownPaste(_ source: String) -> Bool {
        insertMarkdownSource(source, actionName: "Paste as Markdown")
    }

    /// Whether Markdown source can go in at the selection now.
    var canInsertMarkdown: Bool { canFormat }

    /// Replace the selection with Markdown source, never coalesced with
    /// the typing around it. A nil `actionName` leaves the name to the
    /// caller's undo group, as an inline image's reference does.
    @discardableResult
    func insertMarkdownSource(_ source: String, actionName: String?) -> Bool {
        guard canInsertMarkdown, let textStorage else { return false }
        let range = selectedRange()
        breakUndoCoalescing()
        guard shouldChangeText(in: range, replacementString: source) else { return false }
        contentStorage.performEditingTransaction {
            put(source, in: range, of: textStorage)
        }
        didChangeText()
        if let actionName { undoManager?.setActionName(actionName) }
        breakUndoCoalescing()
        setSelectedRange(NSRange(location: range.location + (source as NSString).length, length: 0))
        scrollRangeToVisible(selectedRange())
        return true
    }

    /// Insert an inline image's reference that was admitted while the
    /// body was editable (`DraftAttachmentPublications`), even if a
    /// Send, Keep Both or Close froze the editor since: each settles
    /// publications and then captures the body, so the reference must
    /// land in it. The image was chosen earlier, so its reference never
    /// replaces text selected since: it goes in after the selection.
    @discardableResult
    func insertAdmittedImageReference(_ reference: String) -> Bool {
        guard takesAdmittedImageReference else { return false }
        // NSTextView refuses programmatic changes while not editable;
        // lift the freeze for this one insertion only.
        let frozen = !isEditable
        if frozen { isEditable = true }
        defer { if frozen { isEditable = false } }
        let selection = selectedRange()
        if selection.length > 0 {
            setSelectedRange(NSRange(location: NSMaxRange(selection), length: 0))
        }
        return insertMarkdownSource(reference, actionName: nil)
    }

    /// Whether an admitted image's reference can go in now, the editor's
    /// freeze aside: a Markdown body, never into marked text.
    var takesAdmittedImageReference: Bool { mode == .markdown && !hasMarkedText() }

    // MARK: formatting commands

    /// Format ▸ Bold (⌘B), reached through the responder chain.
    @objc
    func toggleBoldMarkdown(_ sender: Any?) {
        applyMarkdownFormatting(.strong)
    }

    /// Format ▸ Italic (⌘I).
    @objc
    func toggleItalicMarkdown(_ sender: Any?) {
        applyMarkdownFormatting(.emphasis)
    }

    /// Apply the command's `MarkdownFormatting` edit — every
    /// selection's replacements at once — through
    /// `shouldChangeText(inRanges:replacementStrings:)`, the storage
    /// replacements and `didChangeText()`, so the undo manager records
    /// one undoable edit for the whole command (spec/08).
    private func applyMarkdownFormatting(_ marker: MarkdownFormatting.Marker) {
        // No edits mid-composition: a storage change under marked
        // text would corrupt the input method's state.
        guard canFormat, let textStorage else {
            return
        }

        let edit = MarkdownFormatting.edit(
            for: marker,
            in: string,
            selections: selectedRanges.map(\.rangeValue)
        )
        guard !edit.replacements.isEmpty else { return }

        // Its own undo step, never coalesced with the typing around it.
        breakUndoCoalescing()
        guard shouldChangeText(
            inRanges: edit.replacements.map { NSValue(range: $0.range) },
            replacementStrings: edit.replacements.map(\.string)
        ) else {
            return
        }

        // Last to first, so each replacement leaves the earlier ranges
        // intact; one transaction and one storage edit batch, so
        // TextKit 2 regenerates the paragraphs once however many
        // markers the command touched.
        contentStorage.performEditingTransaction {
            textStorage.beginEditing()
            for replacement in edit.replacements.reversed() {
                put(replacement.string, in: replacement.range, of: textStorage)
            }
            textStorage.endEditing()
        }
        didChangeText()
        // One named undo step per command, as Paste as Markdown and
        // Insert Image name theirs (spec/08 Composer).
        undoManager?.setActionName(marker.actionName)
        breakUndoCoalescing()

        if !edit.selections.isEmpty {
            selectedRanges = edit.selections.map { NSValue(range: $0) }
        }
    }

    // MARK: pasted images

    /// Takes pasted image data (spec/08 "Inline images"). ⌘V hands the
    /// pasteboard here when it holds an image and no text and the body
    /// takes Markdown; otherwise AppKit pastes plain text, so a plain
    /// body ignores image data.
    weak var imagePasteTarget: (any ComposerImagePasting)?

    private var pastesImage: Bool {
        canInsertMarkdown && imagePasteTarget?.canPasteImage() == true
    }

    override func paste(_ sender: Any?) {
        guard pastesImage, let imagePasteTarget else {
            super.paste(sender)
            return
        }
        if !imagePasteTarget.pasteImage() { NSSound.beep() }
    }

    /// Bold and Italic are Markdown-only, and wait for a composition
    /// to end. Paste is enabled for image data the body takes. Anything
    /// else NSTextView validates itself.
    override func validateUserInterfaceItem(
        _ item: any NSValidatedUserInterfaceItem
    ) -> Bool {
        if item.action == #selector(paste(_:)), pastesImage { return true }
        guard let action = item.action,
              action == #selector(toggleBoldMarkdown(_:))
                  || action == #selector(toggleItalicMarkdown(_:)) else {
            return super.validateUserInterfaceItem(item)
        }
        return canFormat
    }

    /// Menu-item validation reaches the view through the same rule —
    /// covered separately in case AppKit prefers this entry point.
    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(paste(_:)), pastesImage { return true }
        guard let action = menuItem.action,
              action == #selector(toggleBoldMarkdown(_:))
                  || action == #selector(toggleItalicMarkdown(_:)) else {
            return super.validateMenuItem(menuItem)
        }
        return canFormat
    }

    /// Whether the formatting commands would act.
    private var canFormat: Bool {
        isEditable && mode == .markdown && !hasMarkedText()
    }

    // MARK: marked text

    /// Marking text restyles the paragraphs it left and the ones it
    /// holds now, so the delegate — which leaves a paragraph holding
    /// marked text unstyled — answers again even if TextKit
    /// regenerated them while the marked range was out of date.
    override func setMarkedText(
        _ string: Any,
        selectedRange: NSRange,
        replacementRange: NSRange
    ) {
        let old = hasMarkedText() ? markedRange() : nil
        super.setMarkedText(
            string, selectedRange: selectedRange, replacementRange: replacementRange
        )

        let new = hasMarkedText() ? markedRange() : nil
        let touched = [old, new].compactMap { $0 }
        guard let first = touched.first else { return }
        restyle(touched.dropFirst().reduce(first) { union($0, $1) })
    }

    /// Committing marked text restyles the paragraphs it landed in:
    /// TextKit may have regenerated them while the range still read as
    /// marked, which would leave them unstyled (spec/08).
    override func insertText(_ string: Any, replacementRange: NSRange) {
        guard hasMarkedText() else {
            super.insertText(string, replacementRange: replacementRange)
            return
        }
        let marked = markedRange()
        super.insertText(string, replacementRange: replacementRange)

        // The committed text ends at the caret; it replaced the marked
        // text, or the replacement range when the input method named
        // one.
        var touched = union(marked, NSRange(location: selectedRange().location, length: 0))
        if replacementRange.location != NSNotFound {
            touched = union(touched, replacementRange)
        }
        restyle(touched)
    }

    /// Accepting marked text as it stands changes no characters, so
    /// nothing else would restyle its paragraph.
    override func unmarkText() {
        let marked = markedRange()
        super.unmarkText()
        restyle(marked)
    }

    /// The smallest range covering `a` and `b`; nil stands for none.
    private func union(_ a: NSRange?, _ b: NSRange) -> NSRange {
        guard let a else { return b }
        let start = min(a.location, b.location)
        return NSRange(location: start, length: max(NSMaxRange(a), NSMaxRange(b)) - start)
    }

    /// Regenerate the paragraphs covering `range` so the delegate
    /// answers again: an attributes-only edit notification inside an
    /// editing transaction makes the content storage rebuild their
    /// elements and lay them out anew. No character or stored
    /// attribute changes, so undo sees nothing — and only TextKit 2's
    /// managers are involved.
    private func restyle(_ range: NSRange) {
        guard let textStorage = contentStorage.textStorage,
              range.location != NSNotFound else {
            return
        }
        let source = textStorage.string as NSString
        guard source.length > 0 else { return }

        let location = min(range.location, source.length)
        let length = min(range.length, source.length - location)
        let paragraphs = source.paragraphRange(
            for: NSRange(location: location, length: length)
        )
        contentStorage.performEditingTransaction {
            textStorage.edited(.editedAttributes, range: paragraphs, changeInLength: 0)
        }
    }

    // MARK: display attributes

    /// The display layer's constants — the heading scale, the dimmed
    /// markers' color, the list hang.
    private enum Display {
        /// A marker's dim: still readable, clearly syntax.
        static let markerColor = NSColor.tertiaryLabelColor

        /// How far wrapped list text hangs right of the marker.
        static let listHeadIndent: CGFloat = 24

        /// A heading's point size, scaled off the body size — h1
        /// doubles it, h6 keeps it.
        static func headingFontSize(for level: Int, base: CGFloat) -> CGFloat {
            /// The h1…h6 multipliers.
            let factors: [CGFloat] = [2.0, 1.6, 1.4, 1.2, 1.1, 1.0]
            return factors[max(1, min(level, factors.count)) - 1] * base
        }

        /// The hanging indent a `.listItem` paragraph carries:
        /// marker at the margin, wraps aligned.
        static var listParagraphStyle: NSParagraphStyle {
            let style = NSMutableParagraphStyle()
            style.firstLineHeadIndent = 0
            style.headIndent = listHeadIndent
            return style
        }
    }

    /// The runs' display attributes, applied to the paragraph's
    /// presentation copy — the storage is never touched (spec/08).
    private func apply(
        _ runs: [MarkdownStyler.Run],
        to paragraph: NSMutableAttributedString
    ) {
        let baseSize = font?.pointSize ?? NSFont.systemFontSize
        for run in runs {
            switch run.style {
            case .heading(let level):
                paragraph.addAttribute(
                    .font,
                    value: NSFont.systemFont(
                        ofSize: Display.headingFontSize(
                            for: level, base: baseSize
                        ),
                        weight: .bold
                    ),
                    range: run.range
                )
            case .strong:
                addTrait(.boldFontMask, to: paragraph, range: run.range)
            case .emphasis:
                addTrait(.italicFontMask, to: paragraph, range: run.range)
            case .listItem:
                paragraph.addAttribute(
                    .paragraphStyle,
                    value: Display.listParagraphStyle,
                    range: run.range
                )
            case .marker:
                paragraph.addAttribute(
                    .foregroundColor,
                    value: Display.markerColor,
                    range: run.range
                )
            }
        }
    }

    /// A font trait over `range`, converting the font the run sits on
    /// — a heading's, say — rather than replacing it.
    private func addTrait(
        _ trait: NSFontTraitMask,
        to paragraph: NSMutableAttributedString,
        range: NSRange
    ) {
        let current = paragraph.attribute(
            .font, at: range.location, effectiveRange: nil
        ) as? NSFont ?? font ?? .systemFont(ofSize: NSFont.systemFontSize)
        paragraph.addAttribute(
            .font,
            value: NSFontManager.shared.convert(current, toHaveTrait: trait),
            range: range
        )
    }
}

// The protocol is nonisolated in the SDK; TextKit asks for paragraphs
// on the main thread, where the view lays out, so the conformance is
// main-actor isolated and `@preconcurrency` asserts that at run time.
extension ComposerTextView: @preconcurrency NSTextContentStorageDelegate {
    /// TextKit 2 asks for each paragraph's presentation: in Markdown
    /// mode, an `NSTextParagraph` carrying the styler's display
    /// attributes; in plain mode — and for any paragraph an input
    /// method holds marked — nil, so TextKit renders the source
    /// untouched. Marked text is never restyled mid-composition.
    func textContentStorage(
        _ textContentStorage: NSTextContentStorage,
        textParagraphWith range: NSRange
    ) -> NSTextParagraph? {
        guard mode == .markdown,
              let textStorage = contentStorage.textStorage,
              range.location >= 0,
              range.upperBound <= textStorage.length else {
            return nil
        }
        let marked = markedRange()
        guard marked.length == 0
                || NSIntersectionRange(marked, range).length == 0 else {
            return nil
        }
        let paragraph = NSMutableAttributedString(
            attributedString: textStorage.attributedSubstring(from: range)
        )
        apply(
            MarkdownStyler.styles(forParagraph: paragraph.string),
            to: paragraph
        )
        return NSTextParagraph(attributedString: paragraph)
    }
}

/// The composer's owner of pasted image data: the window, which reads
/// its own pasteboard and publishes the image.
@MainActor
protocol ComposerImagePasting: AnyObject {
    /// Whether the pasteboard holds image data and no text.
    func canPasteImage() -> Bool
    /// Start inserting the pasted image; false when it can't start.
    func pasteImage() -> Bool
}
