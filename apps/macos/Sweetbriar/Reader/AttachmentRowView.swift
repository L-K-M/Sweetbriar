import AppKit
import SweetbriarBridge
import UniformTypeIdentifiers

/// One reader attachment's presentation (spec/08 "Reader"): a compact
/// row with the file's type symbol, name and size. Pure, so the
/// app-hosted tests pin the media-type mapping without drawing.
struct AttachmentRowViewModel: Equatable {
    /// The attachment part the row opens.
    let partID: String
    /// The file's display name.
    let name: String
    /// The formatted size, or "damaged" when the manifest has none.
    let size: String
    /// The SF Symbol naming the file's type.
    let symbol: String
    /// The row's one accessibility label.
    let accessibilityLabel: String

    init(attachment: RenditionManifest.Attachment) {
        partID = attachment.partID
        name = attachment.displayName
        size = AttachmentRowViewModel.sizeText(attachment.bytes)
        symbol = Self.symbolName(for: attachment.mediaType)
        accessibilityLabel = "\(name), \(size)"
    }

    static func sizeText(_ bytes: UInt64?) -> String {
        guard let bytes else { return "damaged" }
        // The shared type method reuses one formatter; a per-row
        // `ByteCountFormatter()` was rebuilt for every attachment on
        // every metadata render.
        return ByteCountFormatter.string(
            fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }

    /// The type symbol for a media type: an image, audio, video, PDF,
    /// text or spreadsheet gets its own mark; everything else is a
    /// document. Unknown media types stay legible rather than blank.
    static func symbolName(for mediaType: String) -> String {
        guard let type = UTType(mimeType: mediaType) else { return "doc.fill" }
        if type.conforms(to: .image) { return "photo" }
        if type.conforms(to: .audio) { return "music.note" }
        if type.conforms(to: .audiovisualContent) { return "film" }
        if type.conforms(to: .pdf) { return "doc.richtext" }
        let identifier = type.identifier.lowercased()
        if identifier.contains("spreadsheet") || identifier.contains("excel")
            || identifier.contains("comma-separated") || identifier.contains("tab-separated")
            || identifier.hasSuffix(".csv") {
            return "tablecells"
        }
        if type.conforms(to: .plainText) { return "doc.text" }
        return "doc.fill"
    }
}

/// A full-width attachment row: type symbol, truncating name, trailing
/// size and a hover wash. The whole row is one accessibility element
/// with a button role; clicking it opens the attachment, and its context
/// menu saves it.
@MainActor
final class AttachmentRowView: NSView, NSMenuItemValidation {
    private let icon = NSImageView()
    private let name = NSTextField(labelWithString: "")
    private let size = NSTextField(labelWithString: "")
    private var tracking: NSTrackingArea?
    private var hovered = false
    private var isFocused = false
    /// The row's accessibility label, also the tests' readable value.
    private(set) var labelText = ""
    /// The attachment part this row opens.
    private(set) var attachmentPartID = ""
    /// Opens the attachment through the reader's lease path.
    var onOpen: (() -> Void)?
    /// Asks where to save the attachment.
    var onSave: (() -> Void)?

    init() {
        super.init(frame: .zero)
        // The layer owns the hover wash and the keyboard focus ring, so
        // both repaint cleanly without a custom draw pass.
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.backgroundColor = NSColor.clear.cgColor
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.symbolConfiguration = NSImage.SymbolConfiguration(scale: .small)
        icon.contentTintColor = .secondaryLabelColor
        icon.setAccessibilityElement(false)
        addSubview(icon)

        name.translatesAutoresizingMaskIntoConstraints = false
        name.lineBreakMode = .byTruncatingTail
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        name.setAccessibilityElement(false)
        addSubview(name)

        size.translatesAutoresizingMaskIntoConstraints = false
        size.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        size.textColor = .secondaryLabelColor
        size.lineBreakMode = .byTruncatingTail
        size.setContentHuggingPriority(.required, for: .horizontal)
        size.setAccessibilityElement(false)
        addSubview(size)

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 20),
            icon.heightAnchor.constraint(equalToConstant: 20),
            name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            name.centerYAnchor.constraint(equalTo: centerYAnchor),
            size.leadingAnchor.constraint(greaterThanOrEqualTo: name.trailingAnchor, constant: 8),
            size.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            size.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        let menu = NSMenu()
        menu.addItem(withTitle: "Open", action: #selector(openFromMenu), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Save As…", action: #selector(saveFromMenu), keyEquivalent: "").target = self
        self.menu = menu
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { fatalError("AttachmentRowView is built in code") }

    /// Fill the row from `model`; a new part id replaces the old target.
    func configure(_ model: AttachmentRowViewModel) {
        attachmentPartID = model.partID
        labelText = model.accessibilityLabel
        icon.image = NSImage(systemSymbolName: model.symbol, accessibilityDescription: nil)
        name.stringValue = model.name
        size.stringValue = model.size
        setAccessibilityLabel(model.accessibilityLabel)
    }

    /// VoiceOver's press action: the row advertises a button role, so it
    /// must do what a press would.
    override func accessibilityPerformPress() -> Bool {
        guard let onOpen else { return false }
        onOpen()
        return true
    }

    /// Keyboard users reach the row and open it with Return or Space.
    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        switch event.charactersIgnoringModifiers {
        case " ", "\r": onOpen?()
        default: super.keyDown(with: event)
        }
    }

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became {
            isFocused = true
            applyFocusRing()
        }
        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            isFocused = false
            applyFocusRing()
        }
        return resigned
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: 30)
    }

    private var pressed = false

    /// As a button does: a press that leaves the row before it ends is a
    /// change of mind.
    override func mouseDown(with event: NSEvent) {
        pressed = event.type == .leftMouseDown && !event.modifierFlags.contains(.control)
    }

    override func mouseUp(with event: NSEvent) {
        let open = pressed && bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = false
        if open { onOpen?() }
    }

    @objc private func openFromMenu() { onOpen?() }
    @objc private func saveFromMenu() { onSave?() }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        menuItem.action == #selector(saveFromMenu) ? onSave != nil : onOpen != nil
    }

    /// VoiceOver's way to the context menu's second item.
    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        guard let onSave else { return nil }
        return [
            NSAccessibilityCustomAction(name: "Save As…") {
                onSave()
                return true
            }
        ]
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow],
            owner: self
        )
        if let tracking { addTrackingArea(tracking) }
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        applyHoverFill()
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        applyHoverFill()
    }

    /// The hover wash follows the effective appearance, so Dark Mode
    /// and Increase Contrast re-resolve the dynamic colour.
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyHoverFill()
        applyFocusRing()
    }

    private func applyHoverFill() {
        let fill = NSColor.quaternaryLabelColor.withAlphaComponent(0.25)
        layer?.backgroundColor = hovered ? fill.cgColor : NSColor.clear.cgColor
    }

    private func applyFocusRing() {
        layer?.borderWidth = isFocused ? 1.5 : 0
        layer?.borderColor = NSColor.keyboardFocusIndicatorColor.cgColor
    }
}
