// The filing palette (spec/08 "Keyboard filing"): a panel sheet with a
// search field over one account's mailboxes, on the shared
// `PalettePanel`. The field keeps the keyboard: Up and Down choose,
// Return files, Escape changes nothing.

import AppKit
import SweetbriarBridge

/// What the palette chooses a mailbox for.
enum FilingChoice {
    case move
    case addLabel
    case removeLabel

    var title: String {
        switch self {
        case .move: "Move to…"
        case .addLabel: "Add Label…"
        case .removeLabel: "Remove Label…"
        }
    }

    var verb: String {
        switch self {
        case .move: "Move"
        case .addLabel: "Add"
        case .removeLabel: "Remove"
        }
    }

    func action(_ mailbox: Mailbox) -> FilingAction {
        switch self {
        case .move: .move(to: mailbox)
        case .addLabel: .addLabel(mailbox)
        case .removeLabel: .removeLabel(mailbox)
        }
    }

    /// The account's mailboxes this choice can be made from.
    func candidates(in mailboxes: [Mailbox], shownMailboxId: Int64?) -> [Mailbox] {
        switch self {
        case .move: FilingDestinations.folders(in: mailboxes, shownMailboxId: shownMailboxId)
        case .addLabel, .removeLabel: FilingDestinations.labels(in: mailboxes)
        }
    }

    /// Why there is nothing to choose from.
    func nothingToChoose(account: String) -> String {
        switch self {
        case .move: "\(account) has no other folder to move to."
        case .addLabel, .removeLabel: "\(account) has no labels."
        }
    }
}

@MainActor
final class FilingPalette: PalettePanel {
    private static let size = NSSize(width: 420, height: 360)
    private static let badgeSize: CGFloat = 20
    private static let destinationCellID = NSUserInterfaceItemIdentifier("FilingDestination")

    private(set) var shown: [Mailbox] = []

    private let mailboxes: [Mailbox]
    private let recent: [Int64]
    private let chooseButton: NSButton
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)

    init(
        choice: FilingChoice, mailboxes: [Mailbox], recent: [Int64],
        accountName: String, account: AccountAppearance?
    ) {
        self.mailboxes = mailboxes
        self.recent = recent
        chooseButton = NSButton(title: choice.verb, target: nil, action: nil)
        let heading = NSTextField(labelWithString: choice.title)
        heading.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        let badge = SidebarMonogramView()
        badge.account = account
        badge.setAccessibilityElement(false)
        NSLayoutConstraint.activate([
            badge.widthAnchor.constraint(equalToConstant: Self.badgeSize),
            badge.heightAnchor.constraint(equalToConstant: Self.badgeSize),
        ])
        let name = NSTextField(labelWithString: accountName)
        name.lineBreakMode = .byTruncatingTail
        name.setAccessibilityLabel("Account, \(accountName)")
        name.setAccessibilityIdentifier("filingPaletteAccount")
        let buttons = NSStackView(views: [NSView(), cancelButton, chooseButton])
        super.init(
            size: Self.size, cellID: Self.destinationCellID, title: choice.title,
            identifier: "filingPalette", fieldLabel: "Mailbox",
            fieldIdentifier: "filingPaletteField", tableLabel: "Mailboxes",
            tableIdentifier: "filingPaletteList", emptyText: "No matching mailboxes")
        build(
            header: [NSStackView(views: [heading, badge, name])],
            footer: [buttons],
            wide: [buttons])
        chooseButton.target = self
        chooseButton.action = #selector(choose(_:))
        chooseButton.keyEquivalent = "\r"
        chooseButton.setAccessibilityIdentifier("filingPaletteChoose")
        cancelButton.target = self
        cancelButton.action = #selector(cancel(_:))
        cancelButton.keyEquivalent = "\u{1b}"
        filter()
    }

    /// Show the sheet; `completion` gets the chosen mailbox, or nil when
    /// it was cancelled or ended from outside.
    func begin(on window: NSWindow, completion: @escaping @MainActor (Mailbox?) -> Void) {
        super.begin(on: window) { [weak self] row in
            completion(row.flatMap { self?.shown[$0] })
        }
    }

    /// The mailboxes the field's text matches, recent ones first.
    override func rank() {
        shown = FilingDestinations.ranked(mailboxes, recent: recent, query: field.stringValue)
    }

    override var rowCount: Int { shown.count }

    override func row(_ index: Int) -> PaletteRow {
        PaletteRow(title: shown[index].name)
    }

    override func filterDidChange() {
        chooseButton.isEnabled = !shown.isEmpty
    }

    override func makeCell() -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = cellID
        let text = NSTextField(labelWithString: "")
        text.lineBreakMode = .byTruncatingMiddle
        text.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(text)
        cell.textField = text
        NSLayoutConstraint.activate([
            text.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
            text.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
            text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    override func configure(_ cell: NSTableCellView, row index: Int) {
        let name = shown[index].name
        cell.textField?.stringValue = name
        cell.textField?.toolTip = name
        cell.toolTip = name
        cell.setAccessibilityLabel(name)
    }
}
