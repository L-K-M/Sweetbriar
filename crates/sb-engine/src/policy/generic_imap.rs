//! The generic IMAP dialect (spec/04; Dovecot in CI) for servers the
//! engine knows nothing about: roles come from LIST special-use
//! attributes and the INBOX name, then from the names mail apps give
//! those folders, and the pilot fetches no OBJECTID/EMAILID, so no
//! evidence groups occurrences.

use super::{INBOX_NAME, ListedMailbox, MailboxMapping, attribute_role};
use crate::{MailboxKind, MailboxRole};

/// A generic server has no provider identity header (spec/04).
pub(super) const IDENTITY_HEADER: Option<&'static str> = None;

/// RFC 6154's virtual collections: `\All` and `\Flagged` name
/// search-style collections, not real folders.
const VIRTUAL_ATTRIBUTES: &[&str] = &["\\All", "\\Flagged"];

/// spec/04 defines no generic kinds beyond folders; the RFC 6154
/// virtual collections map to `virtual`, everything else a folder.
pub(super) fn kind(listed: &ListedMailbox<'_>) -> MailboxKind {
    let virtual_collection = listed.attributes.iter().any(|attribute| {
        VIRTUAL_ATTRIBUTES
            .iter()
            .any(|&spelling| attribute.eq_ignore_ascii_case(spelling))
    });
    if virtual_collection {
        MailboxKind::Virtual
    } else {
        MailboxKind::Folder
    }
}

/// The folder names mail apps and providers use for a role, the most
/// specific first: many servers advertise no SPECIAL-USE (RFC 6154), and
/// without a role Archive and Move to Trash have nowhere to file.
const ROLE_NAMES: &[(MailboxRole, &[&str])] = &[
    (MailboxRole::Archive, &["Archive", "Archives", "Archiv"]),
    (
        MailboxRole::Trash,
        &[
            "Trash",
            "Deleted Items",
            "Deleted Messages",
            "Papierkorb",
            "Gelöschte Elemente",
            "Gelöschte Objekte",
            "Gelöscht",
            "Corbeille",
            "Cestino",
            "Papelera",
        ],
    ),
    (
        MailboxRole::Sent,
        &[
            "Sent",
            "Sent Items",
            "Sent Messages",
            "Sent Mail",
            "Gesendet",
            "Gesendete Elemente",
            "Gesendete Objekte",
        ],
    ),
    (MailboxRole::Drafts, &["Drafts", "Entwürfe"]),
    (
        MailboxRole::Junk,
        &["Junk", "Spam", "Junk E-mail", "Junk-E-Mail", "Spamverdacht"],
    ),
];

/// Give each role no mailbox is marked for to the first folder, in
/// `ROLE_NAMES` order, that carries one of its names. Only a folder at
/// the top level or directly below INBOX counts: a "Trash" inside a
/// project folder is the user's own.
pub(super) fn roles_from_names(listing: &[ListedMailbox<'_>], mappings: &mut [MailboxMapping]) {
    for (role, names) in ROLE_NAMES {
        if mappings.iter().any(|mapping| mapping.role == Some(*role)) {
            continue;
        }
        let found = names.iter().find_map(|name| {
            listing
                .iter()
                .zip(mappings.iter())
                .position(|(row, mapping)| {
                    mapping.role.is_none()
                        && mapping.selectable
                        && mapping.kind == MailboxKind::Folder
                        && system_name(row)
                            .is_some_and(|leaf| leaf.to_lowercase() == name.to_lowercase())
                })
        });
        if let Some(index) = found {
            mappings[index].role = Some(*role);
        }
    }
}

/// What Gmail's servers advertise, and `UID MOVE`, without which nothing
/// files into All Mail safely.
const GMAIL_ARCHIVING: &[&str] = &["X-GM-EXT-1", "MOVE"];

/// Gmail has no Archive folder: a message is archived by moving it from
/// the Inbox to All Mail, which holds every message (spec/04 "Gmail").
/// Another server's `\All` mailbox is a search that takes no messages.
pub(super) fn takes_archived(mapping: &MailboxMapping, capabilities: &[String]) -> bool {
    mapping.role == Some(MailboxRole::All)
        && mapping.selectable
        && GMAIL_ARCHIVING.iter().all(|&needed| {
            capabilities
                .iter()
                .any(|capability| capability.eq_ignore_ascii_case(needed))
        })
}

/// The name of a folder at the top level or directly below INBOX, where
/// servers that nest everything under INBOX keep theirs.
fn system_name<'a>(row: &ListedMailbox<'a>) -> Option<&'a str> {
    let Some(delimiter) = row.delimiter else {
        return Some(row.name);
    };
    match row.name.split_once(delimiter) {
        None => Some(row.name),
        Some((parent, leaf)) => {
            (parent.eq_ignore_ascii_case(INBOX_NAME) && !leaf.contains(delimiter)).then_some(leaf)
        }
    }
}

/// The role one row states by itself: its LIST attributes, or INBOX's
/// name, matched case-insensitively as IMAP requires.
pub(super) fn role(listed: &ListedMailbox<'_>) -> Option<MailboxRole> {
    if let Some(role) = attribute_role(listed.attributes) {
        return Some(role);
    }
    if listed.name.eq_ignore_ascii_case(INBOX_NAME) {
        return Some(MailboxRole::Inbox);
    }
    None
}

/// The pilot fetches no OBJECTID/EMAILID (RFC 8474) from generic
/// servers, so no provider evidence ever groups occurrences (spec/02).
pub(super) fn grouping_key(_header_literal: &[u8]) -> Option<String> {
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::policy::{MailboxMapping, Policy, attribute_list, listed};

    /// A mapping table row: the listing's name and attribute
    /// spellings, and the expected `kind`, `role` and `selectable`.
    type Case<'a> = (
        &'a str,
        &'a [&'a str],
        MailboxKind,
        Option<MailboxRole>,
        bool,
    );

    #[test]
    fn dovecot_listings_map_from_attributes() {
        // A Dovecot-shaped listing: roles ride on the special-use
        // attributes, INBOX on its name.
        let cases: &[Case] = &[
            (
                "INBOX",
                &[],
                MailboxKind::Folder,
                Some(MailboxRole::Inbox),
                true,
            ),
            (
                "Sent",
                &["\\Sent"],
                MailboxKind::Folder,
                Some(MailboxRole::Sent),
                true,
            ),
            (
                "Trash",
                &["\\Trash"],
                MailboxKind::Folder,
                Some(MailboxRole::Trash),
                true,
            ),
            ("Archive", &[], MailboxKind::Folder, None, true),
            (
                "All",
                &["\\All"],
                MailboxKind::Virtual,
                Some(MailboxRole::All),
                true,
            ),
            (
                "Starred",
                &["\\Flagged"],
                MailboxKind::Virtual,
                Some(MailboxRole::Flagged),
                true,
            ),
            ("Lists", &["\\Noselect"], MailboxKind::Folder, None, false),
        ];
        for &(name, spellings, kind, role, selectable) in cases {
            let attributes = attribute_list(spellings);
            let mapping = Policy::GenericImap.map_mailbox(&listed(name, &attributes));
            assert_eq!(
                mapping,
                MailboxMapping {
                    kind,
                    role,
                    selectable
                },
                "mailbox {name}"
            );
        }
    }

    /// The roles `Policy::map_listing` finds, by mailbox name.
    fn roles(rows: &[(&str, &[&str])]) -> Vec<(String, MailboxRole)> {
        let attributes: Vec<Vec<String>> = rows
            .iter()
            .map(|(_, spellings)| attribute_list(spellings))
            .collect();
        let listing: Vec<ListedMailbox<'_>> = rows
            .iter()
            .zip(&attributes)
            .map(|((name, _), attributes)| listed(name, attributes))
            .collect();
        let mappings = Policy::GenericImap.map_listing(&listing);
        rows.iter()
            .zip(mappings)
            .filter_map(|((name, _), mapping)| Some(((*name).to_owned(), mapping.role?)))
            .collect()
    }

    fn named(expected: &[(&str, MailboxRole)]) -> Vec<(String, MailboxRole)> {
        expected
            .iter()
            .map(|(name, role)| ((*name).to_owned(), *role))
            .collect()
    }

    #[test]
    fn a_server_without_special_use_names_its_folders() {
        assert_eq!(
            roles(&[
                ("inbox", &[]),
                ("ARCHIVE", &[]),
                ("Entwürfe", &[]),
                ("Gesendete Objekte", &[]),
                ("Papierkorb", &[]),
                ("Spam", &[]),
                ("Projects", &[]),
            ]),
            named(&[
                ("inbox", MailboxRole::Inbox),
                ("ARCHIVE", MailboxRole::Archive),
                ("Entwürfe", MailboxRole::Drafts),
                ("Gesendete Objekte", MailboxRole::Sent),
                ("Papierkorb", MailboxRole::Trash),
                ("Spam", MailboxRole::Junk),
            ])
        );
    }

    #[test]
    fn a_marked_folder_wins_over_a_name() {
        assert_eq!(
            roles(&[
                ("INBOX", &[]),
                ("Trash", &[]),
                ("Bin", &["\\Trash"]),
                ("Archive", &["\\Sent"]),
                ("Archives", &[]),
            ]),
            named(&[
                ("INBOX", MailboxRole::Inbox),
                ("Bin", MailboxRole::Trash),
                // A folder marked for one role takes no other by name.
                ("Archive", MailboxRole::Sent),
                ("Archives", MailboxRole::Archive),
            ])
        );
    }

    #[test]
    fn one_folder_takes_a_role_and_only_near_the_top() {
        // The table's order decides, not the listing's; a nested or an
        // unselectable folder never counts.
        assert_eq!(
            roles(&[
                ("INBOX", &[]),
                ("Deleted Items", &[]),
                ("INBOX/Trash", &[]),
                ("Archive", &["\\Noselect"]),
                ("Work/Archive", &[]),
                ("INBOX/Work/Archive", &[]),
            ]),
            named(&[
                ("INBOX", MailboxRole::Inbox),
                ("INBOX/Trash", MailboxRole::Trash),
            ])
        );
    }

    #[test]
    fn no_grouping_evidence_in_the_pilot() {
        let literal = b"X-Pm-Internal-Id: pm-1\r\nMessage-ID: <a@b>\r\n";
        assert_eq!(Policy::GenericImap.grouping_key(literal), None);
    }

    /// spec/04 "Gmail": only Gmail files a moved message into its `\\All`
    /// mailbox, and only `UID MOVE` takes it out of the Inbox safely.
    #[test]
    fn only_gmails_all_mail_takes_archived_messages() {
        let map = |name: &str, attributes: &[&str]| {
            let attributes = attribute_list(attributes);
            Policy::GenericImap.map_mailbox(&listed(name, &attributes))
        };
        let takes = |policy: Policy, mapping: &MailboxMapping, capabilities: &[&str]| {
            policy.takes_archived(mapping, &attribute_list(capabilities))
        };
        let all_mail = map("[Gmail]/All Mail", &["\\All"]);
        let gmail = &["IMAP4REV1", "X-GM-EXT-1", "UIDPLUS", "MOVE"];
        assert!(takes(Policy::GenericImap, &all_mail, gmail));
        assert!(!takes(Policy::GenericImap, &all_mail, &["X-GM-EXT-1"]));
        assert!(!takes(Policy::GenericImap, &all_mail, &["MOVE", "UIDPLUS"]));
        assert!(!takes(Policy::GenericImap, &map("INBOX", &[]), gmail));
        assert!(!takes(Policy::ProtonBridge, &all_mail, gmail));
    }
}
