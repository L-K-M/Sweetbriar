// The sidebar's Sign In Again… (spec/04-sync-graph, spec/08): offered on
// Proton and Microsoft 365 account headings and mailboxes, disabled while
// the archive takes no writes, and it hands that account to its sign-in
// sheet.

import AppKit
import Testing

@testable import SweetbriarBridge

#if canImport(Sweetbriar)
    @testable import Sweetbriar
#endif

private let proton = Account(
    accountId: "proton-1", kind: .proton, displayName: "Proton", state: .needsAttention,
    stateReason: nil, sortOrder: 1, username: "owner@example.org"
)
private let graph = Account(
    accountId: "graph-1", kind: .graph, displayName: "Microsoft 365", state: .needsAttention,
    stateReason: nil, sortOrder: 2, graphCanFile: true
)
private let imap = Account(
    accountId: "imap-1", kind: .imap, displayName: "IMAP", state: .needsAttention,
    stateReason: nil, sortOrder: 3, username: "owner@example.org"
)
private let local = Account(
    accountId: "local-1", kind: .local, displayName: "Local Archive", state: .active,
    stateReason: nil, sortOrder: 0
)

private actor SignInAccountSource: SidebarSource {
    func accounts() async throws -> [Account] { [local, proton, graph, imap] }

    func mailboxes(accountId: String) async throws -> Mailboxes {
        let id: Int64
        if accountId == proton.accountId {
            id = 2
        } else if accountId == graph.accountId {
            id = 3
        } else if accountId == imap.accountId {
            id = 4
        } else {
            id = 1
        }
        return Mailboxes(generation: 1, mailboxes: [
            Mailbox(
                mailboxId: id, accountId: accountId, name: "Inbox",
                delimiter: nil, role: .inbox, kind: .folder, selectable: true, total: 0, unread: 0
            )
        ])
    }

    func savedViews() async throws -> [SavedView] { [] }

    func upsertSavedView(idempotencyKey: String, params: SavedViewParams) async throws -> Receipt {
        throw CoreFailure.unavailable(reason: "unused")
    }

    func deleteSavedView(idempotencyKey: String, viewId: String) async throws -> Receipt {
        throw CoreFailure.unavailable(reason: "unused")
    }
}

@MainActor
@Suite("Sidebar Sign In Again")
struct SidebarSignInAgainTests {
    @Test func onlyProtonAndGraphAccountRowsOfferSignInAgain() async throws {
        let model = SidebarModel(source: SignInAccountSource())
        await model.reload()
        let sidebar = SidebarViewController(
            model: model, appearance: AppearanceModel(source: SidebarAppearanceSource())
        )
        _ = sidebar.view
        var opened: [Account] = []
        sidebar.onSignInAgain = { opened.append($0) }
        let item = sidebar.signInAgainItem

        for (account, mailboxID) in [(proton, 2), (graph, 3)] {
            for row in [account.accountId, "\(account.accountId)/\(mailboxID)"] {
                sidebar.updateMenu(viewId: nil, rowId: row)
                #expect(!item.isHidden && item.isEnabled, "\(row)")
            }
        }
        // A read-only archive takes no sign-in: shown, but disabled.
        sidebar.canWrite = { false }
        sidebar.updateMenu(viewId: nil, rowId: graph.accountId)
        #expect(!item.isHidden && !item.isEnabled)
        sidebar.canWrite = { true }

        for (account, mailboxID) in [(proton, 2), (graph, 3)] {
            sidebar.updateMenu(viewId: nil, rowId: account.accountId)
            #expect(!item.isHidden && item.isEnabled)
            let action = try #require(item.action)
            #expect(NSApp.sendAction(action, to: item.target, from: item))
            sidebar.updateMenu(viewId: nil, rowId: "\(account.accountId)/\(mailboxID)")
            #expect(NSApp.sendAction(action, to: item.target, from: item))
        }
        #expect(opened == [proton, proton, graph, graph])

        for row in [
            local.accountId, "\(local.accountId)/1",
            imap.accountId, "\(imap.accountId)/4",
            SidebarModel.unifiedInboxID, nil,
        ] {
            sidebar.updateMenu(viewId: nil, rowId: row)
            #expect(item.isHidden && !item.isEnabled, "\(String(describing: row))")
        }
    }
}
