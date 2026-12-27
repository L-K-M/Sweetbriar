// Which accounts admit manual flags, which admit automatic mark-read,
// and which account "Mark All as Read" acts on (spec/07 "Flags";
// spec/08 "Message list" Keyboard and "Reader" Marking read).
//
// A flag change needs one account: the core's `set_flags` plans one
// intent per message for the account that owns it, so a selection that
// spans accounts is refused. The command therefore needs a shown list
// that holds one account's mail: a mailbox window names its account,
// and the Unified Inbox holds every account's inbox, so it needs
// exactly one.

import Foundation
import SweetbriarBridge

/// Which accounts the manual flag commands and the reader's automatic
/// mark-read timer may act on.
enum FlagAdmission {
    /// Manual Mark as Read/Unread, Star/Unstar and Mark All as Read.
    static func allowsManualFlags(_ account: Account) -> Bool {
        switch account.kind {
        case .proton, .imap: true
        case .graph: account.graphCanFile
        case .local: false
        }
    }

    /// Automatic mark-read when the reader shows a message. Generic
    /// IMAP stays manual until spec/08 adopts automatic marking.
    static func allowsAutomaticMarkRead(_ account: Account) -> Bool {
        switch account.kind {
        case .proton: true
        case .graph: account.graphCanFile
        case .imap, .local: false
        }
    }
}

/// The account a whole-list flag change acts on.
enum MarkAllRead {
    /// The list the command is offered for.
    enum Shown: Equatable {
        /// One mailbox, and the account that owns it.
        case mailbox(account: String)
        /// The Unified Inbox, and the accounts whose inboxes it gathers.
        case unified(accounts: [String])
    }

    /// The account the command acts on, or nil when the shown list
    /// holds more than one account's mail, or an account whose manual
    /// flags are not admitted.
    static func account(shown: Shown, allowsFlags: (String) -> Bool) -> String? {
        switch shown {
        case .mailbox(let account):
            return allowsFlags(account) ? account : nil
        case .unified(let accounts):
            guard accounts.count == 1, let only = accounts.first else { return nil }
            return allowsFlags(only) ? only : nil
        }
    }
}
