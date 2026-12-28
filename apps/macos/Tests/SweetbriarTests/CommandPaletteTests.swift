// The command palette (spec/08 "Command palette"): the commands of a
// synthetic menu, the list on real AppKit controls, and what Return
// runs once the sheet has closed.

#if canImport(Sweetbriar)
@testable import Sweetbriar
#endif
#if canImport(AppKit)
import AppKit
import SweetbriarBridge
import Testing

/// Answers a synthetic menu's validation and records what ran.
@MainActor
private final class PaletteProbe: NSObject, NSMenuItemValidation {
    private(set) var ran: [String] = []
    /// Whether a main window is open, for the menu item's admission.
    var open = false

    @objc func run(_ sender: NSMenuItem) { ran.append(sender.title) }

    /// The menu shows it disabled, so the palette leaves it out.
    @objc func refused(_ sender: NSMenuItem) { ran.append("refused") }

    func note(_ text: String) { ran.append(text) }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        menuItem.action != #selector(refused(_:))
    }
}

/// What the sidebar was asked to open.
@MainActor
private final class PaletteChosen {
    var specs: [WindowSpec] = []
}

@MainActor
private func item(
    _ title: String, _ action: Selector, key: String = "",
    _ modifiers: NSEvent.ModifierFlags = [.command], target: AnyObject? = nil,
    id: NSUserInterfaceItemIdentifier? = nil
) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
    if !key.isEmpty { item.keyEquivalentModifierMask = modifiers }
    item.target = target
    item.identifier = id
    return item
}

@MainActor
private func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    let menu = NSMenu(title: title)
    for child in items { menu.addItem(child) }
    item.submenu = menu
    return item
}

/// A menu bar holding one of everything the palette leaves out.
@MainActor
private func syntheticMenu(
    _ probe: PaletteProbe, window: NSWindow
) -> NSMenu {
    let services = NSMenu(title: "Services")
    services.addItem(item("Send to Example", #selector(PaletteProbe.run(_:)), target: probe))
    let servicesItem = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
    servicesItem.identifier = MainMenuBuilder.ItemID.services
    servicesItem.submenu = services
    let hidden = item("Hidden", #selector(PaletteProbe.run(_:)), target: probe)
    hidden.isHidden = true
    let menu = NSMenu(title: "")
    menu.addItem(submenu("File", [
        item("New Message", #selector(PaletteProbe.run(_:)), key: "n", target: probe),
        .separator(),
        submenu("Open Recent", [item("Yesterday", #selector(PaletteProbe.run(_:)), target: probe)]),
        servicesItem,
    ]))
    menu.addItem(submenu("Edit", [
        item("Undo", #selector(EditUndoCommands.undo(_:)), key: "z"),
        item("Redo", #selector(EditUndoCommands.redo(_:)), key: "Z"),
        item("Cut", #selector(NSText.cut(_:)), key: "x"),
        item("Copy", #selector(NSText.copy(_:)), key: "c"),
        item("Paste", #selector(NSText.paste(_:)), key: "v"),
        item(
            "Paste as Markdown…", #selector(PaletteProbe.run(_:)), key: "v", [.option, .command],
            target: probe),
        item("Select All", #selector(NSText.selectAll(_:)), key: "a"),
        submenu("Find", [
            item(
                "Search Mail", #selector(PaletteProbe.run(_:)), key: "f", [.option, .command],
                target: probe),
            item("Find…", #selector(NSTextView.performFindPanelAction(_:)), key: "f"),
        ]),
    ]))
    menu.addItem(submenu("Message", [
        item("Reply", #selector(PaletteProbe.run(_:)), key: "r", target: probe),
        item("Reply All", #selector(PaletteProbe.run(_:)), key: "R", target: probe),
        item("Refused", #selector(PaletteProbe.refused(_:)), target: probe),
        hidden,
        item(
            "Go to or Run…", #selector(PaletteProbe.run(_:)), key: "k", target: probe,
            id: MainMenuBuilder.ItemID.goToOrRun),
        item("Quit Sweetbriar", #selector(NSApplication.terminate(_:)), key: "q"),
        // The Window menu's window list: AppKit's own item for a window.
        item("Sweetbriar", #selector(NSWindow.makeKeyAndOrderFront(_:)), target: window),
    ]))
    return menu
}

@MainActor
private func place(
    _ title: String, _ account: String
) -> CommandPaletteEntry<CommandPaletteTarget> {
    CommandPaletteEntry(kind: .place, title: title, secondaryText: account, payload: .place(title))
}

@MainActor
private func command(
    _ title: String, _ path: String, _ shortcut: String
) -> CommandPaletteEntry<CommandPaletteTarget> {
    CommandPaletteEntry(
        kind: .command, title: title, secondaryText: path, shortcut: shortcut,
        payload: .command(NSMenuItem(title: title, action: nil, keyEquivalent: "")))
}

@MainActor
private func palette() -> CommandPalette {
    CommandPalette(entries: [
        command("Reply", "Message", "⌘R"),
        place("Inbox", "Work"),
        command("Insert Image…", "Edit", ""),
        place("Archive", "Home"),
    ])
}

/// Two accounts with a saved view, as the sidebar lists them.
private struct PaletteAccounts: SidebarSource {
    func accounts() async throws -> [Account] {
        [
            Account(
                accountId: "work", kind: .proton, displayName: "Work", state: .active,
                stateReason: nil, sortOrder: 0, username: "owner@example.org"),
            Account(
                accountId: "home", kind: .local, displayName: "Home", state: .active,
                stateReason: nil, sortOrder: 1),
        ]
    }

    func mailboxes(accountId: String) async throws -> Mailboxes {
        Mailboxes(generation: 1, mailboxes: [
            Mailbox(
                mailboxId: 1, accountId: accountId, name: "Inbox", delimiter: nil, role: .inbox,
                kind: .folder, selectable: true, total: 0, unread: 0),
            Mailbox(
                mailboxId: 2, accountId: accountId, name: "Archive", delimiter: nil, role: .archive,
                kind: .folder, selectable: true, total: 0, unread: 0),
            // A mailbox that holds no messages of its own opens nothing.
            Mailbox(
                mailboxId: 3, accountId: accountId, name: "Parent", delimiter: nil, role: nil,
                kind: .folder, selectable: false, total: 0, unread: 0),
        ])
    }

    func savedViews() async throws -> [SavedView] {
        [
            SavedView(
                viewId: "view-1", name: "Unread work", queryJson: "{}", sort: .dateDesc,
                revision: 1)
        ]
    }

    func upsertSavedView(idempotencyKey: String, params: SavedViewParams) async throws -> Receipt {
        throw CoreFailure.unavailable(reason: "unused")
    }

    func deleteSavedView(idempotencyKey: String, viewId: String) async throws -> Receipt {
        throw CoreFailure.unavailable(reason: "unused")
    }
}

@MainActor
@Suite("command palette commands", .serialized)
struct CommandPaletteCommandsTests {
    @Test func listsTheEnabledLeafItemsWithTheirPathAndShortcut() throws {
        let probe = PaletteProbe()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let menu = syntheticMenu(probe, window: window)

        let commands = CommandPaletteCommands.commands(in: menu)
        #expect(commands.map(\.title) == [
            "New Message", "Paste as Markdown…", "Search Mail", "Reply", "Reply All",
        ])
        #expect(
            commands.map(\.secondaryText) == ["File", "Edit", "Edit > Find", "Message", "Message"])
        #expect(commands.map(\.shortcut) == ["⌘N", "⌥⌘V", "⌥⌘F", "⌘R", "⇧⌘R"])
        #expect(commands.allSatisfy { $0.kind == .command })
        // Each entry keeps the item the menu would send.
        #expect(commands.allSatisfy { $0.payload.target === probe })
        #expect(commands.map { $0.payload.action } == [
            #selector(PaletteProbe.run(_:)), #selector(PaletteProbe.run(_:)),
            #selector(PaletteProbe.run(_:)), #selector(PaletteProbe.run(_:)),
            #selector(PaletteProbe.run(_:)),
        ])
    }

    @Test func anItemTheMenuShowsDisabledIsLeftOut() {
        let probe = PaletteProbe()
        let menu = NSMenu(title: "")
        menu.addItem(item("Reply", #selector(PaletteProbe.run(_:)), target: probe))
        menu.addItem(item("Refused", #selector(PaletteProbe.refused(_:)), target: probe))
        #expect(CommandPaletteCommands.commands(in: menu).map(\.title) == ["Reply"])
    }

    @Test func aMenuThatEnablesItsOwnItemsIsTakenAtItsWord() {
        let probe = PaletteProbe()
        let menu = NSMenu(title: "")
        menu.autoenablesItems = false
        let disabled = item("Refused", #selector(PaletteProbe.run(_:)), target: probe)
        disabled.isEnabled = false
        menu.addItem(disabled)
        menu.addItem(item("Reply", #selector(PaletteProbe.run(_:)), target: probe))
        #expect(CommandPaletteCommands.commands(in: menu).map(\.title) == ["Reply"])
    }

    @Test func shortcutTextNamesTheModifiersAndTheKey() {
        #expect(
            CommandPaletteCommands.shortcutText(
                of: item("Reply All", #selector(PaletteProbe.run(_:)), key: "R")) == "⇧⌘R")
        #expect(
            CommandPaletteCommands.shortcutText(
                of: item(
                    "Archive", #selector(PaletteProbe.run(_:)), key: "a", [.control, .command]))
                == "⌃⌘A")
        #expect(
            CommandPaletteCommands.shortcutText(
                of: item("Trash", #selector(PaletteProbe.run(_:)), key: "\u{8}")) == "⌘⌫")
        #expect(
            CommandPaletteCommands.shortcutText(
                of: item("Complete", #selector(PaletteProbe.run(_:)), key: "\u{1b}", [.option]))
                == "⌥⎋")
        #expect(
            CommandPaletteCommands.shortcutText(
                of: item("Mark All as Read", #selector(PaletteProbe.run(_:)))) == "")
    }

    @Test func theViewMenuOffersThePaletteWhileAWindowIsOpen() throws {
        let probe = PaletteProbe()
        let builder = MainMenuBuilder(
            onFillSynthetic: {}, onShowPrototype: {}, onImplementationChanged: { _ in },
            onRunBenchmark: {}, onRunStoreBenchmark: {}, onRunSearchBenchmark: {},
            isBenchmarkEnabled: { false }, onShowComposerProbe: {}, onImport: {},
            onShowCommandPalette: { probe.note("palette") },
            isCommandPaletteEnabled: { probe.open })
        let view = try #require(
            builder.makeMainMenu().items.compactMap(\.submenu).first { $0.title == "View" })
        let palette = try #require(view.items.first { $0.title == "Go to or Run…" })
        #expect(palette.keyEquivalent == "k")
        #expect(palette.keyEquivalentModifierMask == .command)
        #expect(palette.identifier == MainMenuBuilder.ItemID.goToOrRun)
        #expect(!builder.validateMenuItem(palette))
        probe.open = true
        #expect(builder.validateMenuItem(palette))
        #expect(NSApp.sendAction(try #require(palette.action), to: palette.target, from: palette))
        #expect(probe.ran == ["palette"])
    }
}

@MainActor
@Suite("command palette", .serialized)
struct CommandPaletteTests {
    @Test func listsPlacesBeforeCommandsWithTheFirstChosen() {
        let palette = palette()
        #expect(palette.shown.map(\.title) == ["Inbox", "Archive", "Reply", "Insert Image…"])
        #expect(palette.table.selectedRow == 0)
    }

    @Test func typingFiltersAndTheArrowsStayInRange() {
        let palette = palette()
        palette.field.stringValue = "in"
        palette.filter()
        #expect(palette.shown.map(\.title) == ["Inbox", "Insert Image…"])

        let editor = NSTextView()
        let down = #selector(NSResponder.moveDown(_:))
        #expect(palette.control(palette.field, textView: editor, doCommandBy: down))
        #expect(palette.control(palette.field, textView: editor, doCommandBy: down))
        #expect(palette.table.selectedRow == 1)

        let up = #selector(NSResponder.moveUp(_:))
        #expect(palette.control(palette.field, textView: editor, doCommandBy: up))
        #expect(palette.control(palette.field, textView: editor, doCommandBy: up))
        #expect(palette.table.selectedRow == 0)
    }

    @Test func nothingMatchingSaysSo() {
        let palette = palette()
        palette.field.stringValue = "zzz"
        palette.filter()
        #expect(palette.shown.isEmpty)
        #expect(palette.table.selectedRow == -1)
        #expect(!palette.emptyLabel.isHidden)
        #expect(palette.emptyLabel.stringValue == "No matches")
    }

    @Test func aRowReadsItsTitleSecondaryTextAndShortcut() throws {
        let palette = palette()
        #expect(palette.field.accessibilityLabel() == "Search places and commands")
        let place = try #require(
            palette.tableView(palette.table, viewFor: nil, row: 0) as? CommandPaletteCell)
        #expect(place.accessibilityLabel() == "Inbox, Work")
        let command = try #require(
            palette.tableView(palette.table, viewFor: nil, row: 2) as? CommandPaletteCell)
        #expect(command.accessibilityLabel() == "Reply, Message, ⌘R")
    }

    @Test func aLongCommandPathKeepsItsFullValue() throws {
        let path = "Message > Move > Projects > 2026 > Client correspondence"
        let palette = CommandPalette(entries: [command("Move Message…", path, "⌘M")])
        let cell = try #require(
            palette.tableView(palette.table, viewFor: nil, row: 0) as? CommandPaletteCell)
        let pathLabel = try #require(
            cell.subviews.compactMap { $0 as? NSTextField }
                .first { $0.stringValue == path })

        #expect(pathLabel.lineBreakMode == .byTruncatingMiddle)
        #expect(pathLabel.toolTip == path)
        #expect(cell.accessibilityLabel()?.contains(path) == true)
    }

    /// Return and Escape end the sheet with the chosen row and with none.
    @Test func returnChoosesAndEscapeDoesNot() async throws {
        for (command, expected) in [
            (#selector(NSResponder.insertNewline(_:)), 0 as Int?),
            (#selector(NSResponder.cancelOperation(_:)), nil),
        ] {
            let parent = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 500, height: 420),
                styleMask: [.titled], backing: .buffered, defer: false)
            parent.isReleasedWhenClosed = false
            defer { parent.close() }
            let palette = palette()
            var ended = false
            var chosen: Int?
            palette.begin(on: parent) { row in
                ended = true
                chosen = row
            }

            #expect(palette.control(palette.field, textView: NSTextView(), doCommandBy: command))
            let deadline = ContinuousClock.now + .seconds(5)
            while !ended, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(ended)
            #expect(chosen == expected)
        }
    }

    @Test func escapeStillCancelsWhenTheTableHasFocus() async throws {
        let parent = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 420),
            styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        defer { parent.close() }
        let palette = palette()
        var ended = false
        var chosen = -1
        palette.begin(on: parent) { row in
            ended = true
            chosen = row ?? -1
        }

        #expect(palette.panel.makeFirstResponder(palette.table))
        #expect(palette.panel.firstResponder === palette.table)
        #expect(palette.panel.tryToPerform(#selector(NSResponder.cancelOperation(_:)), with: nil))
        let deadline = ContinuousClock.now + .seconds(5)
        while !ended, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(ended)
        #expect(chosen == -1)
    }
}

@MainActor
@Suite("command palette on a main window", .serialized)
struct CommandPaletteControllerTests {
    /// A window with a sidebar, an open palette's controller and the
    /// focus the window had before.
    private struct Stage {
        let window: NSWindow
        let controller: CommandPaletteController
        let sidebar: SidebarViewController
        let probe: PaletteProbe
        let focus: NSResponder
    }

    private func stage() async throws -> Stage {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        let note = NSTextField(frame: NSRect(x: 20, y: 20, width: 200, height: 24))
        content.addSubview(note)
        window.contentView = content
        window.makeKeyAndOrderFront(nil)
        #expect(window.makeFirstResponder(note))
        let focus = try #require(window.firstResponder)

        let model = SidebarModel(source: PaletteAccounts())
        await model.reload()
        let suite = "Sweetbriar.CommandPalette.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let sidebar = SidebarViewController(
            model: model, appearance: AppearanceModel(source: SidebarAppearanceSource()),
            defaults: defaults)
        _ = sidebar.view
        sidebar.reloadSections()
        let probe = PaletteProbe()
        let controller = CommandPaletteController(window: window, sidebar: sidebar, model: model)
        return Stage(
            window: window, controller: controller, sidebar: sidebar, probe: probe, focus: focus)
    }

    /// Open the palette over the stage's window, with the synthetic menu.
    private func open(_ stage: Stage) throws -> CommandPalette {
        stage.controller.show(menu: syntheticMenu(stage.probe, window: stage.window))
        return try #require(stage.controller.palette)
    }

    private func run(
        _ palette: CommandPalette, _ text: String,
        command: Selector = #selector(NSResponder.insertNewline(_:))
    ) {
        palette.field.stringValue = text
        palette.filter()
        #expect(palette.control(palette.field, textView: NSTextView(), doCommandBy: command))
    }

    private func wait(until done: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !done(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(done())
    }

    @Test func listsTheSidebarsPlacesThenTheMenusCommands() async throws {
        let stage = try await stage()
        defer { stage.window.close() }
        let palette = try open(stage)

        #expect(palette.shown.prefix(9).map { "\($0.title), \($0.secondaryText)" } == [
            "Inbox, Unified", "Flagged, Unified", "Drafts (local), Unified", "Out Box, Unified",
            "Unread work, Unified", "Inbox, Work", "Archive, Work", "Inbox, Home", "Archive, Home",
        ])
        #expect(palette.shown.suffix(5).map(\.title) == [
            "New Message", "Paste as Markdown…", "Search Mail", "Reply", "Reply All",
        ])
        #expect(palette.shown.allSatisfy { $0.shortcut.isEmpty == ($0.kind == .place) })
    }

    @Test func returnRunsTheCommandWithTheWindowKeyAgain() async throws {
        let stage = try await stage()
        defer { stage.window.close() }
        let palette = try open(stage)

        run(palette, "all")
        #expect(palette.shown.map(\.title) == ["Reply All"])
        try await wait(until: { !stage.probe.ran.isEmpty })

        #expect(stage.probe.ran == ["Reply All"])
        // No window is key while another app is in front.
        if NSApp.isActive { #expect(stage.window.isKeyWindow) }
        #expect(stage.window.firstResponder === stage.focus)
        #expect(stage.controller.palette == nil)
    }

    @Test func returnChoosesThePlaceAsAClickWould() async throws {
        let stage = try await stage()
        defer { stage.window.close() }
        let chosen = PaletteChosen()
        stage.sidebar.onChoose = { chosen.specs.append($0) }
        let palette = try open(stage)

        run(palette, "archive")
        // Both accounts keep an Archive; the sidebar's order picks one.
        #expect(palette.shown.map(\.secondaryText) == ["Work", "Home"])
        try await wait(until: { !chosen.specs.isEmpty })

        #expect(chosen.specs == [.mailbox(2)])
        #expect(stage.probe.ran.isEmpty)
        #expect(stage.window.firstResponder === stage.focus)
    }

    @Test func escapeRunsNothingAndGivesTheFocusBack() async throws {
        let stage = try await stage()
        defer { stage.window.close() }
        let palette = try open(stage)

        run(palette, "reply", command: #selector(NSResponder.cancelOperation(_:)))
        try await wait(until: { stage.controller.palette == nil })

        #expect(stage.probe.ran.isEmpty)
        #expect(stage.window.firstResponder === stage.focus)
    }

    @Test func aSecondOpenWhileOneIsUpChangesNothing() async throws {
        let stage = try await stage()
        defer { stage.window.close() }
        let palette = try open(stage)

        stage.controller.show(menu: syntheticMenu(stage.probe, window: stage.window))
        #expect(stage.controller.palette === palette)
        stage.controller.dismiss()
        #expect(stage.controller.palette == nil)
    }
}
#endif
