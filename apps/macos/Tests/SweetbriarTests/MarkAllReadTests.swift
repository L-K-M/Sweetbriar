// Which account "Mark All as Read" acts on (spec/07 "Flags"; spec/08
// "Message list" Keyboard): a flag change needs one account, so
// the shown list must hold one account's mail.
//
// AppKit only: macOS CI runs it inside the app bundle.

#if canImport(Sweetbriar)
@testable import Sweetbriar
#endif
#if canImport(AppKit)
import AppKit
import Testing

@Suite("Mark All as Read")
@MainActor
struct MarkAllReadTests {
    /// An account whose mail takes flags, and one whose mail doesn't.
    private func takesFlags(_ account: String) -> Bool { account == "proton-1" }

    @Test("a mailbox window acts on its own account")
    func mailbox() {
        let account = MarkAllRead.account(
            shown: .mailbox(account: "proton-1"), takesFlags: takesFlags)
        #expect(account == "proton-1")
    }

    @Test("a mailbox of an account without flags is not offered")
    func otherAccount() {
        let account = MarkAllRead.account(
            shown: .mailbox(account: "local-1"), takesFlags: takesFlags)
        #expect(account == nil)
    }

    @Test("the Unified Inbox acts on its only account")
    func unified() {
        let account = MarkAllRead.account(
            shown: .unified(accounts: ["proton-1"]), takesFlags: takesFlags)
        #expect(account == "proton-1")
    }

    @Test("the Unified Inbox of two accounts is not offered")
    func twoAccounts() {
        let account = MarkAllRead.account(
            shown: .unified(accounts: ["proton-1", "proton-2"]), takesFlags: takesFlags)
        #expect(account == nil)
    }

    @Test("an empty Unified Inbox is not offered")
    func noAccounts() {
        let account = MarkAllRead.account(
            shown: .unified(accounts: []), takesFlags: takesFlags)
        #expect(account == nil)
    }
}
#endif
