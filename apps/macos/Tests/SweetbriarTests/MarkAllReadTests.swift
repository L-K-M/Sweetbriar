// Which account "Mark All as Read" acts on (spec/07 "Flags"; spec/08
// "Message list" Keyboard): a flag change needs one Proton account, so
// the shown list must hold one account's mail.
//
// AppKit only: macOS CI runs it inside the app bundle.

#if canImport(Sweetbriar)
@testable import Sweetbriar
#endif
#if canImport(AppKit)
import AppKit
import SweetbriarBridge
import Testing

@Suite("Mark All as Read")
@MainActor
struct MarkAllReadTests {
    /// An account whose manual flags are supported.
    private func allowsFlags(_ account: String) -> Bool { account != "local-1" }

    @Test("a mailbox window acts on its own account")
    func mailbox() {
        let account = MarkAllRead.account(
            shown: .mailbox(account: "proton-1"), allowsFlags: allowsFlags)
        #expect(account == "proton-1")
        let imap = MarkAllRead.account(
            shown: .mailbox(account: "imap-1"), allowsFlags: allowsFlags)
        #expect(imap == "imap-1")
    }

    @Test("a mailbox of another kind's account is not offered")
    func otherAccount() {
        let account = MarkAllRead.account(
            shown: .mailbox(account: "local-1"), allowsFlags: allowsFlags)
        #expect(account == nil)
    }

    @Test("the Unified Inbox acts on its only account")
    func unified() {
        let account = MarkAllRead.account(
            shown: .unified(accounts: ["proton-1"]), allowsFlags: allowsFlags)
        #expect(account == "proton-1")
    }

    @Test("the Unified Inbox of two accounts is not offered")
    func twoAccounts() {
        let account = MarkAllRead.account(
            shown: .unified(accounts: ["proton-1", "proton-2"]), allowsFlags: allowsFlags)
        #expect(account == nil)
    }

    @Test("an empty Unified Inbox is not offered")
    func noAccounts() {
        let account = MarkAllRead.account(
            shown: .unified(accounts: []), allowsFlags: allowsFlags)
        #expect(account == nil)
    }

    private func account(_ kind: AccountKind, graphCanFile: Bool = true) -> Account {
        Account(
            accountId: "account", kind: kind, displayName: "Account",
            state: .active, stateReason: nil, sortOrder: 1,
            graphCanFile: graphCanFile)
    }

    @Test("IMAP allows manual flags but not automatic mark-read")
    func imapAdmission() {
        #expect(FlagAdmission.allowsManualFlags(account(.imap)))
        #expect(!FlagAdmission.allowsAutomaticMarkRead(account(.imap)))
    }

    @Test("local archives never allow flags and read-only Graph never writes")
    func excludedAccounts() {
        #expect(!FlagAdmission.allowsManualFlags(account(.local)))
        #expect(!FlagAdmission.allowsAutomaticMarkRead(account(.local)))
        let readOnlyGraph = account(.graph, graphCanFile: false)
        #expect(!FlagAdmission.allowsManualFlags(readOnlyGraph))
        #expect(!FlagAdmission.allowsAutomaticMarkRead(readOnlyGraph))
    }

    @Test("Proton and writable Graph retain manual and automatic flags")
    func existingAccounts() {
        for account in [account(.proton), account(.graph, graphCanFile: true)] {
            #expect(FlagAdmission.allowsManualFlags(account))
            #expect(FlagAdmission.allowsAutomaticMarkRead(account))
        }
    }
}
#endif
