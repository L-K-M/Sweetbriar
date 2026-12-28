// The filing toast (spec/08 "Keyboard filing"): what was done, each
// account's share when there were several, and Undo while the model
// offers it.

import AppKit
import SweetbriarBridge

@MainActor
final class FilingToastView: NSVisualEffectView {
    private static let cornerRadius: CGFloat = 8
    private static let inset: CGFloat = 10

    /// One filed account: its monogram and count on its marker.
    struct Stub: Equatable {
        var words: String
        /// What VoiceOver reads for it.
        var spoken: String
        var fill: NSColor
        var ink: NSColor
        /// Under Increase Contrast and Differentiate Without Color.
        var outline: NSColor?
    }

    private let stubRow = NSStackView()
    private let message = NSTextField(labelWithString: "")
    private let undoButton = NSButton(title: "Undo", target: nil, action: nil)
    private var shown: FilingToast.ID?

    /// The stubs shown, for tests: each one's words, then "+N".
    var stubWords: [String] {
        stubRow.isHidden ? [] : stubRow.arrangedSubviews.compactMap { ($0 as? StubView)?.words }
    }

    /// Undo was pressed on the toast with this id.
    var onUndo: (@MainActor (FilingToast.ID) -> Void)?

    init() {
        super.init(frame: .zero)
        material = .popover
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = Self.cornerRadius
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false

        message.lineBreakMode = .byTruncatingMiddle
        message.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // The message keeps room to be read beside the stubs.
        message.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        stubRow.spacing = 4
        stubRow.setHuggingPriority(.required, for: .horizontal)
        stubRow.setContentCompressionResistancePriority(.required, for: .horizontal)
        stubRow.isHidden = true
        message.setAccessibilityIdentifier("filingToastMessage")
        undoButton.target = self
        undoButton.action = #selector(undoPressed(_:))
        undoButton.setAccessibilityIdentifier("filingUndo")

        let row = NSStackView(views: [stubRow, message, undoButton])
        row.spacing = Self.inset
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.inset),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.inset),
            row.topAnchor.constraint(equalTo: topAnchor, constant: Self.inset),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.inset),
        ])
        isHidden = true
    }

    required init?(coder: NSCoder) {
        fatalError("FilingToastView is built in code")
    }

    func show(_ toast: FilingToast?, stubs: [Stub] = []) {
        shown = toast?.id
        message.stringValue = toast?.message ?? ""
        // The field truncates visually (.byTruncatingMiddle); VoiceOver
        // must still read the whole message, so the accessibility label
        // carries the full text rather than the truncated display.
        message.setAccessibilityLabel(toast?.message)
        message.toolTip = toast?.message
        undoButton.isHidden = toast?.canUndo != true
        let (first, more) = FilingFlight.stubs(stubs)
        var views: [NSView] = first.map { StubView($0) }
        if more > 0 {
            views.append(
                StubView(
                    Stub(
                        words: "+\(more.formatted(.number))", spoken: "and \(more.formatted(.number)) more accounts",
                        fill: .quaternaryLabelColor, ink: .labelColor, outline: nil)))
        }
        stubRow.setViews(views, in: .leading)
        stubRow.isHidden = toast == nil || views.isEmpty
        isHidden = toast == nil
    }

    @objc private func undoPressed(_ sender: NSButton) {
        guard let shown else { return }
        onUndo?(shown)
    }
}

/// A toast stub: a capsule in the account's marker with its words.
@MainActor
private final class StubView: NSView {
    private static let font = NSFont.systemFont(ofSize: 11, weight: .semibold)
    private let stub: FilingToastView.Stub

    var words: String { stub.words }

    init(_ stub: FilingToastView.Stub) {
        self.stub = stub
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(stub.spoken)
        setAccessibilityIdentifier("filingToastStub")
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) {
        fatalError("StubView is built in code")
    }

    override var intrinsicContentSize: NSSize {
        let text = (stub.words as NSString).size(withAttributes: [.font: Self.font])
        return NSSize(width: ceil(text.width) + 14, height: 18)
    }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 9, yRadius: 9)
        stub.fill.setFill()
        shape.fill()
        if let outline = stub.outline {
            outline.setStroke()
            shape.lineWidth = 1
            shape.stroke()
        }
        let attributes: [NSAttributedString.Key: Any] = [.font: Self.font, .foregroundColor: stub.ink]
        let size = (stub.words as NSString).size(withAttributes: attributes)
        (stub.words as NSString).draw(
            at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2),
            withAttributes: attributes)
    }
}
