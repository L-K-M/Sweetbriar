// The HTML reader's find bar (spec/08 "Reader"): Edit → Find reaches the
// focused text view's find bar for plain-text and Reading views, but a
// WKWebView has no NSTextFinder, so the sanitized HTML body gets this
// small bar in the same place and shape: a search field, Previous and
// Next, and Done. It only collects the string and the direction; the
// HTML view runs WebKit's own find.

import AppKit

@MainActor
final class ReaderFindBar: NSView, NSSearchFieldDelegate {
    /// Find `string`, forwards or backwards from the current match.
    var onFind: ((_ string: String, _ backwards: Bool) -> Void)?
    /// The query was cleared while editing.
    var onClearQuery: (() -> Void)?
    /// Done, or Escape in the field.
    var onClose: (() -> Void)?

    let field = NSSearchField()
    private let steps: NSSegmentedControl
    private let status = NSTextField(labelWithString: "")
    private let done = NSButton(title: "Done", target: nil, action: nil)
    private let debounce: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private var typingSearch: Task<Void, Never>?
    private var typingGeneration: UInt64 = 0

    /// "Not found" after a search that found nothing; empty otherwise.
    var statusText: String { status.stringValue }

    init(
        frame: NSRect = .zero,
        debounce: Duration = .milliseconds(150),
        sleep: @escaping @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        }
    ) {
        let previous = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "Previous match")
            ?? NSImage()
        let next = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: "Next match")
            ?? NSImage()
        steps = NSSegmentedControl(images: [previous, next], trackingMode: .momentary, target: nil, action: nil)
        self.debounce = debounce
        self.sleep = sleep
        super.init(frame: frame)

        field.placeholderString = "Find in message"
        field.sendsSearchStringImmediately = true
        field.delegate = self
        field.setAccessibilityLabel("Find in message")
        field.translatesAutoresizingMaskIntoConstraints = false

        steps.target = self
        steps.action = #selector(stepped(_:))
        steps.setToolTip("Previous match (⇧⌘G)", forSegment: 0)
        steps.setToolTip("Next match (⌘G)", forSegment: 1)
        steps.segmentStyle = .separated
        steps.translatesAutoresizingMaskIntoConstraints = false

        status.textColor = .secondaryLabelColor
        status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        status.translatesAutoresizingMaskIntoConstraints = false

        done.target = self
        done.action = #selector(close)
        done.bezelStyle = .push
        done.controlSize = .small
        done.translatesAutoresizingMaskIntoConstraints = false

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        for view in [field, steps, status, done, separator] { addSubview(view) }
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
            field.widthAnchor.constraint(greaterThanOrEqualToConstant: 160),
            field.widthAnchor.constraint(lessThanOrEqualToConstant: 280),
            steps.leadingAnchor.constraint(equalTo: field.trailingAnchor, constant: 6),
            steps.centerYAnchor.constraint(equalTo: centerYAnchor),
            status.leadingAnchor.constraint(equalTo: steps.trailingAnchor, constant: 8),
            status.centerYAnchor.constraint(equalTo: centerYAnchor),
            status.trailingAnchor.constraint(lessThanOrEqualTo: done.leadingAnchor, constant: -8),
            done.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            done.centerYAnchor.constraint(equalTo: centerYAnchor),
            separator.leadingAnchor.constraint(equalTo: leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: bottomAnchor),
            heightAnchor.constraint(equalToConstant: 32),
        ])
        setAccessibilityRole(.group)
        setAccessibilityLabel("Find")
    }

    required init?(coder: NSCoder) { fatalError("ReaderFindBar is built in code") }

    deinit { typingSearch?.cancel() }

    /// Show the result of the last search.
    func showResult(found: Bool) {
        status.stringValue = found ? "" : "Not found"
    }

    func clearResult() { status.stringValue = "" }

    /// Find again in `backwards` direction with the field's string; an
    /// empty field finds nothing.
    func findAgain(backwards: Bool) {
        cancelPendingSearch()
        let string = field.stringValue
        guard !string.isEmpty else { return }
        onFind?(string, backwards)
    }

    /// Stop a typing-driven search when the body, bar or query changes.
    func cancelPendingSearch() {
        typingGeneration &+= 1
        typingSearch?.cancel()
        typingSearch = nil
    }

    // Typing searches forwards from the current match, as Safari does.
    func controlTextDidChange(_ notification: Notification) {
        cancelPendingSearch()
        guard (field.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
        guard !field.stringValue.isEmpty else {
            onClearQuery?()
            return
        }
        let string = field.stringValue
        let generation = typingGeneration
        let delay = debounce
        let sleep = sleep
        typingSearch = Task { @MainActor [weak self] in
            do { try await sleep(delay) } catch { return }
            guard let self, !Task.isCancelled, self.typingGeneration == generation else { return }
            self.typingSearch = nil
            self.onFind?(string, false)
        }
    }

    /// Return finds the next match and Shift-Return the previous one;
    /// Escape closes the bar rather than only clearing the field.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            let backwards = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
            findAgain(backwards: backwards)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            close()
            return true
        default:
            return false
        }
    }

    /// ⌘G, ⇧⌘G and ⌘F while the field has the keyboard. Its field
    /// editor is a text view, which answers Edit → Find's actions
    /// itself, so they would never reach the HTML view; a window offers
    /// key equivalents to its views before the menu bar.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !isHidden, let editor = field.currentEditor() as? NSTextView,
              window?.firstResponder === editor,
              !editor.hasMarkedText()
        else {
            return super.performKeyEquivalent(with: event)
        }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch (event.charactersIgnoringModifiers?.lowercased(), modifiers) {
        case ("g", [.command]):
            findAgain(backwards: false)
            return true
        case ("g", [.command, .shift]):
            findAgain(backwards: true)
            return true
        case ("f", [.command]):
            field.selectText(nil)
            return true
        default:
            return super.performKeyEquivalent(with: event)
        }
    }

    @objc private func stepped(_ sender: NSSegmentedControl) {
        findAgain(backwards: sender.selectedSegment == 0)
    }

    @objc private func close() {
        cancelPendingSearch()
        onClose?()
    }
}
