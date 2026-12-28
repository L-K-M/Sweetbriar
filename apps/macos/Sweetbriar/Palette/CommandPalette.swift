// The command palette (spec/08 "Command palette"): View → Go to or
// Run… opens one searchable list of the sidebar's places and the menu
// bar's commands, on the filing palette's panel. Return runs the
// chosen entry once the main window is key again.

import AppKit
import SweetbriarBridge

/// What Return does with an entry.
enum CommandPaletteTarget {
    /// Choose this sidebar entry, as a click would.
    case place(String)
    /// Send the menu item's action to its target, as the menu does.
    case command(NSMenuItem)
}

@MainActor
final class CommandPalette: PalettePanel {
    private static let size = NSSize(width: 520, height: 400)
    private static let entryCellID = NSUserInterfaceItemIdentifier("CommandPaletteEntry")

    private(set) var shown: [CommandPaletteEntry<CommandPaletteTarget>] = []
    private let entries: [CommandPaletteEntry<CommandPaletteTarget>]

    init(entries: [CommandPaletteEntry<CommandPaletteTarget>]) {
        self.entries = entries
        super.init(
            size: Self.size, cellID: Self.entryCellID, title: "Go to or Run",
            identifier: "commandPalette", fieldLabel: "Search places and commands",
            fieldIdentifier: "commandPaletteField", tableLabel: "Places and commands",
            tableIdentifier: "commandPaletteList", emptyText: "No matches")
        build()
        filter()
    }

    /// The entries the field's text matches, word starts first.
    override func rank() {
        shown = CommandPaletteEntries.ranked(entries, query: field.stringValue)
    }

    override var rowCount: Int { shown.count }

    override func row(_ index: Int) -> PaletteRow {
        let entry = shown[index]
        return PaletteRow(
            title: entry.title, secondary: entry.secondaryText, shortcut: entry.shortcut)
    }

    override func makeCell() -> NSTableCellView {
        CommandPaletteCell(identifier: cellID)
    }

    override func configure(_ cell: NSTableCellView, row index: Int) {
        (cell as? CommandPaletteCell)?.configure(row(index))
    }
}

/// One row: the title, its secondary text, and the shortcut at the
/// trailing edge. VoiceOver reads the three as one phrase.
@MainActor
final class CommandPaletteCell: NSTableCellView {
    private let title = NSTextField(labelWithString: "")
    private let secondary = NSTextField(labelWithString: "")
    private let shortcut = NSTextField(labelWithString: "")

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        title.lineBreakMode = .byTruncatingTail
        secondary.lineBreakMode = .byTruncatingMiddle
        secondary.textColor = .secondaryLabelColor
        shortcut.textColor = .secondaryLabelColor
        for label in [title, secondary, shortcut] {
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
        }
        // A long path gives way before the title, and both before the keys.
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        secondary.setContentCompressionResistancePriority(.defaultLow - 1, for: .horizontal)
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: leadingAnchor),
            title.centerYAnchor.constraint(equalTo: centerYAnchor),
            title.trailingAnchor.constraint(
                lessThanOrEqualTo: secondary.leadingAnchor, constant: -8),
            secondary.centerYAnchor.constraint(equalTo: centerYAnchor),
            secondary.trailingAnchor.constraint(equalTo: shortcut.leadingAnchor, constant: -8),
            shortcut.centerYAnchor.constraint(equalTo: centerYAnchor),
            shortcut.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        setAccessibilityElement(true)
    }

    required init?(coder: NSCoder) {
        fatalError("CommandPaletteCell is built in code")
    }

    func configure(_ row: PaletteRow) {
        title.stringValue = row.title
        secondary.stringValue = row.secondary
        shortcut.stringValue = row.shortcut
        title.toolTip = row.title
        secondary.toolTip = row.secondary
        shortcut.toolTip = row.shortcut
        setAccessibilityLabel(row.spoken)
    }
}

/// Opens the palette on a main window and runs what Return chose
/// (spec/08 "Command palette").
@MainActor
final class CommandPaletteController: NSObject {
    private weak var window: NSWindow?
    private let sidebar: SidebarViewController
    private let model: SidebarModel
    private(set) var palette: CommandPalette?

    init(window: NSWindow, sidebar: SidebarViewController, model: SidebarModel) {
        self.window = window
        self.sidebar = sidebar
        self.model = model
        super.init()
    }

    /// Open the palette over the window: its sidebar's places, then the
    /// commands `menu` offers now. A window already showing a sheet
    /// takes no second one.
    func show(menu: NSMenu? = NSApp.mainMenu) {
        guard let window, palette == nil, window.attachedSheet == nil else { return NSSound.beep() }
        // The menu validates its items against the window they will run in.
        window.makeKeyAndOrderFront(nil)
        let commands = CommandPaletteCommands.commands(in: menu ?? NSMenu()).map { entry in
            CommandPaletteEntry(
                kind: .command, title: entry.title, secondaryText: entry.secondaryText,
                shortcut: entry.shortcut, payload: CommandPaletteTarget.command(entry.payload))
        }
        let entries = places() + commands
        let palette = CommandPalette(entries: entries)
        self.palette = palette
        let focus = window.firstResponder
        palette.begin(on: window) { [weak self] row in
            guard let self else { return }
            self.palette = nil
            // The command meets the responder chain the menu would have
            // used: the window is key again and holds the focus it had.
            window.makeKeyAndOrderFront(nil)
            if let focus, window.firstResponder !== focus {
                window.makeFirstResponder(focus)
            }
            guard let row, palette.shown.indices.contains(row) else { return }
            run(palette.shown[row].payload)
        }
    }

    /// End the palette's sheet, if one is open, and drop it.
    func dismiss() {
        palette?.cancel(nil)
        palette = nil
    }

    private func run(_ target: CommandPaletteTarget) {
        switch target {
        case .place(let entryID):
            sidebar.choose(entryID: entryID)
        case .command(let item):
            guard let action = item.action else { return }
            // Nothing answered: the command could not run.
            if !NSApp.sendAction(action, to: item.target, from: item) { NSSound.beep() }
        }
    }

    /// Every mailbox and saved view the sidebar can choose, in sidebar
    /// order, with the account's name as the secondary text.
    private func places() -> [CommandPaletteEntry<CommandPaletteTarget>] {
        let sections = model.sections
        return sections.flatMap { section in
            let label = SidebarViewController.accountLabel(section, among: sections)
            return section.entries
                .filter { SidebarViewController.isChoosable($0) }
                .map { entry in
                    CommandPaletteEntry<CommandPaletteTarget>(
                        kind: .place, title: entry.path,
                        secondaryText: label,
                        payload: .place(entry.id))
                }
        }
    }
}
