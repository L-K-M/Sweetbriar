// The reader header's metadata controls (spec/08 Reader): a tag picker
// and a note editor that saves on end-editing. The writes belong to
// `ReaderModel`.

import AppKit
import SweetbriarBridge

/// The message's tags as removable chips and a field adding one (spec/08).
@MainActor
final class TagPickerView: NSView {
    /// Add the name in the field.
    var onAdd: (@MainActor (String) -> Void)?
    /// Remove one of the message's tags.
    var onRemove: (@MainActor (ReaderTag) -> Void)?

    private let chips = NSStackView()
    private let chipScroll = NSScrollView()
    private let field = NSTextField(string: "")
    private let addButton = NSButton(title: "Add", target: nil, action: nil)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        chips.orientation = .horizontal
        chips.spacing = 4
        chips.alignment = .centerY
        chips.setAccessibilityIdentifier("readerTags")

        field.placeholderString = "Add tag"
        field.setAccessibilityIdentifier("readerTag.field")
        field.setAccessibilityLabel("Add tag")
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.target = self
        field.action = #selector(addFromField(_:))

        addButton.bezelStyle = .rounded
        addButton.controlSize = .small
        addButton.target = self
        addButton.action = #selector(addFromField(_:))
        addButton.setAccessibilityIdentifier("readerTag.add")
        addButton.setAccessibilityLabel("Add tag")

        chipScroll.documentView = chips
        chipScroll.hasHorizontalScroller = true
        chipScroll.hasVerticalScroller = false
        chipScroll.autohidesScrollers = true
        chipScroll.borderType = .noBorder
        chipScroll.drawsBackground = false
        chipScroll.setAccessibilityIdentifier("readerTag.chips")
        chips.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            chips.leadingAnchor.constraint(equalTo: chipScroll.contentView.leadingAnchor),
            chips.topAnchor.constraint(equalTo: chipScroll.contentView.topAnchor),
            chips.bottomAnchor.constraint(equalTo: chipScroll.contentView.bottomAnchor),
            chips.trailingAnchor.constraint(greaterThanOrEqualTo: chipScroll.contentView.trailingAnchor),
        ])
        chipScroll.isHidden = true

        let trailingSpace = NSView()
        trailingSpace.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [chipScroll, field, addButton, trailingSpace])
        row.orientation = .horizontal
        row.spacing = 6
        row.alignment = .centerY
        // The scroller takes the width of its chips, so the field follows
        // the last one. The row would rather stay wider than its views than
        // stretch the scroller, and neither may widen the reader pane.
        row.setHuggingPriority(.init(1), for: .horizontal)
        let fitted = chipScroll.widthAnchor.constraint(equalTo: chips.widthAnchor)
        fitted.priority = .init(200)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
            fitted,
            chipScroll.widthAnchor.constraint(greaterThanOrEqualToConstant: 40),
            chipScroll.widthAnchor.constraint(lessThanOrEqualToConstant: 240),
            chipScroll.heightAnchor.constraint(equalToConstant: 24),
            field.widthAnchor.constraint(greaterThanOrEqualToConstant: 80),
            // The field takes what is left of the row, so without a cap
            // it spans the whole reader and strands the button that
            // commits it at the far edge.
            // Trailing space absorbs the rest of a wide reader rather
            // than stretching the chip scroller past the field.
            field.widthAnchor.constraint(lessThanOrEqualToConstant: 200),
        ])
        setAccessibilityIdentifier("readerTag.picker")
    }

    required init?(coder: NSCoder) {
        fatalError("TagPickerView is built in code")
    }

    /// Show `tags` as chips, in the message's order. Without any, the
    /// row leaves the scroller out and starts with the field.
    func configure(tags: [ReaderTag]) {
        chipScroll.isHidden = tags.isEmpty
        for chip in chips.arrangedSubviews { chip.removeFromSuperview() }
        for tag in tags {
            let chip = TagChipButton(title: tag.name, target: self, action: #selector(removeChip(_:)))
            chip.bezelStyle = .rounded
            chip.controlSize = .small
            chip.readerTag = tag
            chip.toolTip = "Remove tag \(tag.name)"
            chip.setAccessibilityIdentifier("readerTag.remove.\(tag.tagId)")
            chip.setAccessibilityLabel("Remove tag \(tag.name)")
            chips.addArrangedSubview(chip)
        }
    }

    /// The field's text, for tests and for the add action.
    var text: String {
        get { field.stringValue }
        set { field.stringValue = newValue }
    }

    /// The shown tag names, for tests.
    var tagNames: [String] {
        chips.arrangedSubviews.compactMap { ($0 as? TagChipButton)?.readerTag }.map(\.name)
    }

    @objc private func addFromField(_ sender: Any?) {
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        field.stringValue = ""
        onAdd?(name)
    }

    @objc private func removeChip(_ sender: TagChipButton) {
        guard let tag = sender.readerTag else { return }
        onRemove?(tag)
    }
}

/// A tag chip holds its tag; `NSButton` has no represented object.
@MainActor
private final class TagChipButton: NSButton {
    var readerTag: ReaderTag?
}

/// A multi-line note editor (spec/08): saved when editing ends; empty
/// text clears the note (spec/07).
@MainActor
final class NoteEditorView: NSScrollView {
    /// The note's Markdown source, saved when editing ends.
    var onEndEditing: (@MainActor (String) -> Void)?

    let textView = NoteTextView()
    /// Whether it is being edited: the reader leaves the text alone.
    var isEditing: Bool { textView.isEditingNote }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.allowsUndo = true
        textView.onResign = { [weak self] in
            guard let self else { return }
            self.onEndEditing?(self.textView.string)
        }
        textView.identifier = NSUserInterfaceItemIdentifier("readerNote")
        textView.setAccessibilityIdentifier("readerNote")
        textView.setAccessibilityLabel("Note")
        textView.setAccessibilityPlaceholderValue(NoteTextView.placeholder)
        textView.drawsBackground = false
        textView.font = .systemFont(ofSize: NSFont.systemFontSize)
        documentView = textView
        hasVerticalScroller = true
        autohidesScrollers = true
        // Borderless, as the header's other text: the placeholder says
        // it can be edited.
        borderType = .noBorder
        drawsBackground = false
        focusRingType = .none
        setAccessibilityIdentifier("readerNote")
    }

    required init?(coder: NSCoder) {
        fatalError("NoteEditorView is built in code")
    }

    var text: String {
        get { textView.string }
        set {
            textView.string = newValue
            textView.needsDisplay = true
        }
    }

}

/// A text view that reports when it stops being the first responder.
@MainActor
final class NoteTextView: NSTextView {
    var onResign: (() -> Void)?
    private(set) var isEditingNote = false
    /// Drawn while the note is empty, as a text field's placeholder.
    static let placeholder = "Add a note"

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty else { return }
        let origin = NSPoint(
            x: textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0),
            y: textContainerInset.height)
        (Self.placeholder as NSString).draw(at: origin, withAttributes: [
            .font: font ?? .systemFont(ofSize: NSFont.systemFontSize),
            .foregroundColor: NSColor.placeholderTextColor,
        ])
    }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { isEditingNote = true }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted, isEditingNote {
            isEditingNote = false
            onResign?()
        }
        return accepted
    }
}
