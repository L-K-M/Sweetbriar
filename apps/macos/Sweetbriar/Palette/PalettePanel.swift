// The panel both palettes share (spec/08 "Keyboard filing" and
// "Command palette"): a sheet with a search field over one ranked
// list. The field keeps the keyboard: Up and Down choose, Return
// chooses, Escape closes. A palette supplies the rows and what Return
// does with one.

import AppKit

/// One row as a palette's table draws it and VoiceOver reads it.
struct PaletteRow: Equatable {
    var title: String
    var secondary: String = ""
    var shortcut: String = ""

    /// The row's parts as one phrase, the empty ones left out.
    var spoken: String {
        [title, secondary, shortcut].filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

/// The palette sheet catches Escape even when focus moves off the
/// search field onto the table.
@MainActor
private final class PaletteWindow: NSPanel {
    var onCancel: (() -> Void)?

    override func cancelOperation(_ sender: Any?) {
        guard let onCancel else { return super.cancelOperation(sender) }
        onCancel()
    }
}

@MainActor
class PalettePanel: NSObject, NSSearchFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private static let margin: CGFloat = 16

    let panel: NSPanel
    let field = NSSearchField()
    let table = NSTableView()
    let emptyLabel: NSTextField
    /// The row views' identifier, which a palette's cells carry.
    let cellID: NSUserInterfaceItemIdentifier
    /// The row Return chose, once it has.
    private(set) var chosenRow: Int?
    private let size: NSSize

    init(
        size: NSSize, cellID: NSUserInterfaceItemIdentifier, title: String,
        identifier: String, fieldLabel: String, fieldIdentifier: String,
        tableLabel: String, tableIdentifier: String, emptyText: String
    ) {
        self.size = size
        self.cellID = cellID
        emptyLabel = NSTextField(labelWithString: emptyText)
        let paletteWindow = PaletteWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled], backing: .buffered, defer: false)
        panel = paletteWindow
        super.init()
        paletteWindow.onCancel = { [weak self] in self?.cancel(nil) }
        panel.isReleasedWhenClosed = false
        panel.title = title
        panel.setAccessibilityIdentifier(identifier)

        field.delegate = self
        field.sendsSearchStringImmediately = true
        field.setAccessibilityLabel(fieldLabel)
        field.setAccessibilityIdentifier(fieldIdentifier)

        let column = NSTableColumn(identifier: cellID)
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.allowsEmptySelection = true
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(choose(_:))
        table.setAccessibilityLabel(tableLabel)
        table.setAccessibilityIdentifier(tableIdentifier)

        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.isHidden = true
    }

    /// Lay the content out: `header` above the field, the list and the
    /// empty note, `footer` below; each view in `wide` spans the
    /// panel's width.
    func build(header: [NSView] = [], footer: [NSView] = [], wide: [NSView] = []) {
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let stack = NSStackView(views: header + [field, scroll, emptyLabel] + footer)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView(frame: NSRect(origin: .zero, size: size))
        content.addSubview(stack)
        panel.contentView = content
        NSLayoutConstraint.activate(
            [
                content.widthAnchor.constraint(equalToConstant: size.width),
                content.heightAnchor.constraint(equalToConstant: size.height),
                stack.leadingAnchor.constraint(
                    equalTo: content.leadingAnchor, constant: Self.margin),
                stack.trailingAnchor.constraint(
                    equalTo: content.trailingAnchor, constant: -Self.margin),
                stack.topAnchor.constraint(equalTo: content.topAnchor, constant: Self.margin),
                stack.bottomAnchor.constraint(
                    equalTo: content.bottomAnchor, constant: -Self.margin),
                field.widthAnchor.constraint(equalTo: stack.widthAnchor),
                scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            ] + wide.map { $0.widthAnchor.constraint(equalTo: stack.widthAnchor) })
        panel.initialFirstResponder = field
    }

    // MARK: - What a palette supplies

    /// Rank the entries for the field's text; the palette keeps the list.
    func rank() { fatalError("a palette ranks its own entries") }

    /// The rows the list shows.
    var rowCount: Int { fatalError("a palette supplies its rows") }

    /// Row `index` as the list draws it and reads it.
    func row(_ index: Int) -> PaletteRow { fatalError("a palette supplies its rows") }

    /// A new row view for the table.
    func makeCell() -> NSTableCellView { fatalError("a palette makes its own cells") }

    /// Fill `cell` in for `index`.
    func configure(_ cell: NSTableCellView, row index: Int) {
        fatalError("a palette fills in its own cells")
    }

    /// The list changed for the field's text.
    func filterDidChange() {}

    // MARK: - The sheet and the keyboard

    /// Show the sheet; `completion` gets the chosen row, or nil when
    /// it was cancelled or ended from outside.
    func begin(on window: NSWindow, completion: @escaping @MainActor (Int?) -> Void) {
        window.beginSheet(panel) { [weak self] response in
            guard let self else { return }
            panel.orderOut(nil)
            completion(response == .OK ? chosenRow : nil)
        }
        panel.makeFirstResponder(field)
    }

    /// List what the field's text matches, the first one chosen.
    func filter() {
        rank()
        table.reloadData()
        table.selectRowIndexes(rowCount == 0 ? [] : [0], byExtendingSelection: false)
        if rowCount > 0 {
            table.scrollRowToVisible(0)
        }
        emptyLabel.isHidden = rowCount > 0
        filterDidChange()
    }

    /// Up or Down from the field: the choice moves and is announced,
    /// since the keyboard stays in the field.
    func moveChoice(by step: Int) {
        guard rowCount > 0 else { return }
        let row = min(max(table.selectedRow + step, 0), rowCount - 1)
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
        NSAccessibility.post(
            element: panel, notification: .announcementRequested,
            userInfo: [
                .announcement: self.row(row).spoken,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ])
    }

    @objc func choose(_ sender: Any?) {
        let row = table.selectedRow
        guard row >= 0, row < rowCount else {
            NSSound.beep()
            return
        }
        chosenRow = row
        panel.sheetParent?.endSheet(panel, returnCode: .OK)
    }

    @objc func cancel(_ sender: Any?) {
        panel.sheetParent?.endSheet(panel, returnCode: .cancel)
    }

    func controlTextDidChange(_ notification: Notification) {
        filter()
    }

    func control(
        _ control: NSControl, textView: NSTextView, doCommandBy command: Selector
    ) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        switch command {
        case #selector(NSResponder.moveUp(_:)): moveChoice(by: -1)
        case #selector(NSResponder.moveDown(_:)): moveChoice(by: 1)
        case #selector(NSResponder.insertNewline(_:)): choose(nil)
        case #selector(NSResponder.cancelOperation(_:)): cancel(nil)
        default: return false
        }
        return true
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        rowCount
    }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: cellID, owner: nil) as? NSTableCellView
            ?? makeCell()
        configure(cell, row: row)
        return cell
    }
}
