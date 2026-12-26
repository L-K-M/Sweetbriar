// What the command palette offers from the menu bar (spec/08 "Command
// palette"): the main menu's leaf items that have an action and would
// show enabled, each with its menu path and its shortcut.

import AppKit
import SweetbriarBridge

@MainActor
enum CommandPaletteCommands {
    /// The title AppKit gives the Open Recent submenu it adds to a
    /// document-based app's File menu; this app has none.
    private static let openRecentTitle = "Open Recent"

    /// The keys a palette leaves out, as the shortcut reference writes
    /// them.
    private static let namedKeys: [String: String] = [
        "\r": "↩", "\u{1b}": "⎋", "\u{8}": "⌫", "\u{7f}": "⌫", " ": "Space",
        "\u{f700}": "↑", "\u{f701}": "↓", "\u{f702}": "←", "\u{f703}": "→",
    ]

    /// The text-editing commands: Cut, Copy, Paste, Delete and Select
    /// All, and every item of the standard text submenus that is not
    /// one of Sweetbriar's own commands. They act on whatever text has
    /// the focus.
    private static let textEditingActions: Set<Selector> = {
        var actions: Set<Selector> = [
            #selector(NSText.cut(_:)), #selector(NSText.copy(_:)), #selector(NSText.paste(_:)),
            #selector(NSText.delete(_:)), #selector(NSText.selectAll(_:)),
        ]
        for submenu in StandardTextMenus.editSubmenus() {
            for item in submenu.submenu?.items ?? [] {
                if item.identifier == nil, let action = item.action { actions.insert(action) }
            }
        }
        return actions
    }()

    /// The commands `menu` offers, in menu order. The menu's own
    /// validation runs first, so an item the menu would show disabled
    /// is left out.
    static func commands(in menu: NSMenu) -> [CommandPaletteEntry<NSMenuItem>] {
        var commands: [CommandPaletteEntry<NSMenuItem>] = []
        collect(menu, path: [], into: &commands)
        return commands
    }

    private static func collect(
        _ menu: NSMenu, path: [String], into commands: inout [CommandPaletteEntry<NSMenuItem>]
    ) {
        menu.update()
        for item in menu.items {
            if let submenu = item.submenu {
                // Services and Open Recent hold AppKit's own items.
                guard item.identifier != MainMenuBuilder.ItemID.services,
                    submenu.title != openRecentTitle
                else { continue }
                let title = submenu.title.isEmpty ? item.title : submenu.title
                collect(submenu, path: path + [title], into: &commands)
                continue
            }
            guard let action = item.action, !item.isHidden, item.isEnabled,
                !isLeftOut(item, action: action)
            else { continue }
            commands.append(
                CommandPaletteEntry(
                    kind: .command, title: item.title,
                    secondaryText: path.joined(separator: " > "),
                    shortcut: shortcutText(of: item), payload: item))
        }
    }

    /// Whether the palette leaves `item` out: Undo and Redo, Quit, the
    /// palette's own item, the Window menu's window list, and the
    /// text-editing commands.
    private static func isLeftOut(_ item: NSMenuItem, action: Selector) -> Bool {
        if action == #selector(EditUndoCommands.undo(_:))
            || action == #selector(EditUndoCommands.redo(_:))
        {
            return true
        }
        if action == #selector(NSApplication.terminate(_:)) { return true }
        if item.identifier == MainMenuBuilder.ItemID.goToOrRun { return true }
        // A window list item only brings its own window forward.
        if item.target is NSWindow || action == #selector(NSWindow.makeKeyAndOrderFront(_:)) {
            return true
        }
        return textEditingActions.contains(action)
    }

    /// The item's keys as the shortcut reference writes them: ⌃⌥⇧⌘
    /// then the key, an uppercase letter carrying ⇧. Empty for an item
    /// without a key equivalent.
    static func shortcutText(of item: NSMenuItem) -> String {
        let key = item.keyEquivalent
        guard !key.isEmpty else { return "" }
        let mask = item.keyEquivalentModifierMask
            .intersection([.control, .option, .shift, .command])
        var text = ""
        if mask.contains(.control) { text += "⌃" }
        if mask.contains(.option) { text += "⌥" }
        if mask.contains(.shift) || key.first?.isUppercase == true { text += "⇧" }
        if mask.contains(.command) { text += "⌘" }
        if let named = namedKeys[key] { return text + named }
        return text + key.uppercased()
    }
}
