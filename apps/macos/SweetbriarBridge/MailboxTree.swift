// An account's mailboxes as the sidebar nests them (spec/08 "Sidebar"):
// the hierarchy is the one the names spell with the server's delimiter.

/// One mailbox's place below its account.
struct MailboxPlace: Equatable {
    var mailbox: Mailbox
    /// The name below `parent`, or the whole name at the top.
    var title: String
    /// The mailbox it is nested in.
    var parent: Int64?
}

enum MailboxTree {
    /// Every mailbox once, each parent directly before what it holds.
    /// Beside each other, the folders with a role lead, Inbox first; the
    /// rest keep the core's order. An ancestor the server doesn't list
    /// gets no row: its name stays in its descendants' titles.
    static func places(_ mailboxes: [Mailbox]) -> [MailboxPlace] {
        let byName = Dictionary(mailboxes.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        var children: [Int64?: [MailboxPlace]] = [:]
        for mailbox in mailboxes {
            let place = place(of: mailbox, among: byName)
            children[place.parent, default: []].append(place)
        }

        var places: [MailboxPlace] = []
        func append(below parent: Int64?) {
            // A sort by (rank, position) keeps the core's order in a rank.
            let siblings = (children[parent] ?? []).enumerated().sorted {
                (rank($0.element.mailbox), $0.offset) < (rank($1.element.mailbox), $1.offset)
            }
            for (_, place) in siblings {
                places.append(place)
                append(below: place.mailbox.mailboxId)
            }
        }
        append(below: nil)
        return places
    }

    /// The nearest listed ancestor's name is a proper prefix, so places
    /// never form a cycle.
    private static func place(of mailbox: Mailbox, among byName: [String: Mailbox]) -> MailboxPlace {
        if let delimiter = mailbox.delimiter, !delimiter.isEmpty {
            let parts = mailbox.name.components(separatedBy: delimiter)
            for count in stride(from: parts.count - 1, to: 0, by: -1) {
                let title = parts[count...].joined(separator: delimiter)
                if !title.isEmpty,
                    let parent = byName[parts[..<count].joined(separator: delimiter)]
                {
                    return MailboxPlace(mailbox: mailbox, title: title, parent: parent.mailboxId)
                }
            }
        }
        return MailboxPlace(mailbox: mailbox, title: mailbox.name, parent: nil)
    }

    private static let leadingRoles: [MailboxRole] = [.inbox, .drafts, .sent, .archive, .junk, .trash]

    /// spec/08: system folders, then folders, then labels.
    private static func rank(_ mailbox: Mailbox) -> Int {
        switch mailbox.kind {
        case .folder:
            mailbox.role.flatMap(leadingRoles.firstIndex(of:)) ?? leadingRoles.count
        case .label: leadingRoles.count + 1
        case .virtual: leadingRoles.count + 2
        }
    }
}
