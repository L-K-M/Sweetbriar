// Which account "Mark All as Read" acts on (spec/07 "Flags"; spec/08
// "Message list" Keyboard).
//
// A flag change needs one Proton account: the core's `set_flags` plans
// one intent per message for the account that owns it, so a selection
// that spans accounts is refused. The command therefore needs a shown
// list that holds one account's mail: a mailbox window names its
// account, and the Unified Inbox holds every account's inbox, so it
// needs exactly one.

import Foundation

/// The account a whole-list flag change acts on.
enum MarkAllRead {
    /// The list the command is offered for.
    enum Shown: Equatable {
        /// One mailbox, and the account that owns it.
        case mailbox(account: String)
        /// The Unified Inbox, and the accounts whose inboxes it gathers.
        case unified(accounts: [String])
    }

    /// The Proton account the command acts on, or nil when the shown
    /// list holds more than one account's mail, or an account that is
    /// not a Proton one.
    static func account(shown: Shown, isProton: (String) -> Bool) -> String? {
        switch shown {
        case .mailbox(let account):
            return isProton(account) ? account : nil
        case .unified(let accounts):
            guard accounts.count == 1, let only = accounts.first else { return nil }
            return isProton(only) ? only : nil
        }
    }
}
