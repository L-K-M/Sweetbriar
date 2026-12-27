// Help → Keyboard Shortcuts…: the catalog carries the workflows users
// look up, and the Help menu carries the command.

#if canImport(Sweetbriar)
@testable import Sweetbriar
#endif
#if canImport(AppKit)
import AppKit
import Testing

@Suite("the keyboard shortcut reference")
@MainActor
struct ShortcutHelpTests {
    @Test func coversTheCoreWorkflows() throws {
        let rows = ShortcutCatalog.sections.flatMap(\.rows)
        let actions = rows.map(\.action)
        for expected in [
            "New Message", "Reply", "Reply All", "Forward",
            "Archive", "Move to Trash", "Move to…",
            "Mark as Read or Unread", "Star or Unstar",
            "Search Mail", "Message Source", "Reading View",
        ] {
            #expect(actions.contains(expected), "missing \(expected)")
        }
        #expect(rows.allSatisfy { !$0.action.isEmpty })
        for accountSetup in [
            "Add Proton Account…", "Add Microsoft 365 Account…",
            "Add IMAP Account…", "Import Accounts…",
        ] {
            let row = try #require(rows.first { $0.action == accountSetup })
            #expect(row.keys.isEmpty, "\(accountSetup) has no shortcut of its own")
        }
        for section in ShortcutCatalog.sections {
            let titles = section.rows.map(\.action)
            #expect(Set(titles).count == titles.count, "\(section.title) repeats an action")
        }
    }

    @Test func everySectionHasRowsAndATitle() {
        #expect(ShortcutCatalog.sections.count >= 8)
        for section in ShortcutCatalog.sections {
            #expect(!section.title.isEmpty)
            #expect(!section.rows.isEmpty)
        }
    }

    @Test func theHelpMenuOffersIt() throws {
        let builder = MainMenuBuilder(
            onFillSynthetic: {}, onShowPrototype: {}, onImplementationChanged: { _ in },
            onRunBenchmark: {}, onRunStoreBenchmark: {}, onRunSearchBenchmark: {},
            isBenchmarkEnabled: { false }, onShowComposerProbe: {}, onImport: {}
        )
        let help = try #require(
            builder.makeMainMenu().items.compactMap(\.submenu).first { $0.title == "Help" })
        let item = try #require(help.items.first { $0.title == "Keyboard Shortcuts…" })
        #expect(item.identifier == MainMenuBuilder.ItemID.showShortcuts)
        #expect(item.action == #selector(MainMenuBuilder.showShortcuts(_:)))
    }

    /// Every item the menu bar gives a key to appears in the catalog with
    /// that key, and the catalog names no key the menu bar lacks, so
    /// neither can change alone. A few titles are AppKit's own
    /// retitlings, mapped here.
    @Test func theCatalogAndTheMenuBarGiveTheSameKeys() throws {
        let builder = MainMenuBuilder(
            onFillSynthetic: {}, onShowPrototype: {}, onImplementationChanged: { _ in },
            onRunBenchmark: {}, onRunStoreBenchmark: {}, onRunSearchBenchmark: {},
            isBenchmarkEnabled: { false }, onShowComposerProbe: {}, onImport: {}
        )
        let menu = builder.makeMainMenu()
        let rows = ShortcutCatalog.sections.filter { $0.title != "Reader and lists" }.flatMap(\.rows)
        var unmet = Dictionary(uniqueKeysWithValues: rows.map { ($0.action, $0.keys) })
            .filter { !$0.value.isEmpty }
        let aliases = [
            "Show Sidebar": "Show or Hide Sidebar",
            "Make Plain Text": "Make Plain Text or Markdown",
            "Mark as Read": "Mark as Read or Unread",
            "Star": "Star or Unstar",
        ]
        func walk(_ menu: NSMenu) {
            for item in menu.items {
                if let submenu = item.submenu {
                    walk(submenu)
                    continue
                }
                guard !item.keyEquivalent.isEmpty else { continue }
                let title = aliases[item.title] ?? item.title
                let keys = CommandPaletteCommands.shortcutText(of: item)
                #expect(unmet[title] == keys, "the catalog and the menu bar differ on \(item.title)")
                unmet[title] = nil
            }
        }
        walk(menu)
        #expect(unmet.isEmpty, "the menu bar lacks what the catalog lists")
    }
}
#endif
