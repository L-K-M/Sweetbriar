import AppKit
import Testing

#if canImport(Sweetbriar)
    @testable import Sweetbriar
#endif

@MainActor
private final class BackupsMenuProbe {
    var writable = false
    var created = 0
    var imported = 0
}

@Suite
@MainActor
struct BackupsMenuTests {
    @Test func writeMenusFollowHealthWhileReadAndRecoveryNavigationStayAvailable() throws {
        let probe = BackupsMenuProbe()
        let oldWindowMenu = NSApp.windowsMenu
        defer { NSApp.windowsMenu = oldWindowMenu }
        let builder = MainMenuBuilder(
            onFillSynthetic: {}, onShowPrototype: {}, onImplementationChanged: { _ in },
            onRunBenchmark: {}, onRunStoreBenchmark: {}, onRunSearchBenchmark: {},
            isBenchmarkEnabled: { false }, onShowComposerProbe: {}, onImport: {},
            isWriteEnabled: { probe.writable }
        )
        func descendants(_ menu: NSMenu) -> [NSMenuItem] {
            menu.items.flatMap { [$0] + ($0.submenu.map(descendants) ?? []) }
        }
        let items = descendants(builder.makeMainMenu())
        let names = [
            "Import…", "Add Proton Account…", "Add Microsoft 365 Account…", "Add IMAP Account…", "Import Accounts…",
            "Fill 500,000 Synthetic Rows",
            "New Message",
        ]
        let writes = items.filter { names.contains($0.title) }
        #expect(writes.count == names.count)
        for item in writes { #expect(!builder.validateMenuItem(item)) }
        for name in ["Settings…", "List Prototype"] {
            let item = try #require(items.first { $0.title == name })
            #expect(builder.validateMenuItem(item))
        }
        probe.writable = true
        for item in writes { #expect(builder.validateMenuItem(item)) }
        let benchmark = try #require(items.first { $0.title == "Run List Benchmark" })
        #expect(!builder.validateMenuItem(benchmark), "diagnostic admission remains a separate contract")
    }

    @Test func newMessageUsesItsSeparateComposeAdmissionAndNativeAction() throws {
        let probe = BackupsMenuProbe()
        let oldWindowMenu = NSApp.windowsMenu
        defer { NSApp.windowsMenu = oldWindowMenu }
        let builder = MainMenuBuilder(
            onFillSynthetic: {}, onShowPrototype: {}, onImplementationChanged: { _ in },
            onRunBenchmark: {}, onRunStoreBenchmark: {}, onRunSearchBenchmark: {},
            isBenchmarkEnabled: { true }, onShowComposerProbe: {}, onImport: {},
            onNewMessage: { probe.created += 1 }, isComposeEnabled: { probe.writable }
        )
        let file = try #require(builder.makeMainMenu().items.compactMap(\.submenu).first { $0.title == "File" })
        let item = try #require(file.items.first { $0.title == "New Message" })
        #expect(item.keyEquivalent == "n" && !builder.validateMenuItem(item))
        probe.writable = true
        #expect(builder.validateMenuItem(item))
        let action = try #require(item.action)
        #expect(NSApp.sendAction(action, to: item.target, from: item))
        #expect(probe.created == 1)
    }

    @Test func importAccountsUsesTheWriteAdmissionAndItsOwnAction() throws {
        let probe = BackupsMenuProbe()
        let oldWindowMenu = NSApp.windowsMenu
        defer { NSApp.windowsMenu = oldWindowMenu }
        let builder = MainMenuBuilder(
            onFillSynthetic: {}, onShowPrototype: {}, onImplementationChanged: { _ in },
            onRunBenchmark: {}, onRunStoreBenchmark: {}, onRunSearchBenchmark: {},
            isBenchmarkEnabled: { false }, onShowComposerProbe: {}, onImport: {},
            onImportAccounts: { probe.imported += 1 },
            isWriteEnabled: { probe.writable }
        )
        let file = try #require(builder.makeMainMenu().items.compactMap(\.submenu).first { $0.title == "File" })
        let item = try #require(file.items.first { $0.title == "Import Accounts…" })
        #expect(item.identifier == MainMenuBuilder.ItemID.importAccounts)
        #expect(item.keyEquivalent.isEmpty, "Import Accounts… has no shortcut of its own")
        #expect(!builder.validateMenuItem(item), "it follows the same write admission as Add IMAP Account…")
        probe.writable = true
        #expect(builder.validateMenuItem(item))
        let action = try #require(item.action)
        #expect(NSApp.sendAction(action, to: item.target, from: item))
        #expect(probe.imported == 1)
    }
}
