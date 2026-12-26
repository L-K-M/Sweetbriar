//! The user's Archive and Trash folders over a real store: a choice
//! outlasts listings, rests while its folder is gone, gives way to the
//! server's again, and refuses folders it doesn't fit.

use super::*;
use crate::accounts::{IdentitySendable, NewIdentity, NewImapAccount, insert_imap_account};
use crate::lists::MailboxRole;
use crate::sidebar::{MailboxKind, mailboxes};
use crate::sync::{ObservedMailbox, reconcile_mailboxes};
use crate::testing::{reading, scratch_paths, test_seams, writing};
use crate::{Store, Timestamp, open};

fn scratch() -> (sb_test_support::ScratchDir, Store) {
    let (scratch, paths) = scratch_paths("sync-roles");
    let store = open(&paths, &test_seams(sb_test_support::real_fs())).unwrap();
    let new = NewImapAccount {
        account_id: "g".to_owned(),
        display_name: "Work".to_owned(),
        host: "imap.example.org".to_owned(),
        port: 993,
        security: crate::accounts::EndpointSecurity::Tls,
        username: "owner@example.org".to_owned(),
        credential_ref: "account/g/imap-password".to_owned(),
        capabilities_json: "{}".to_owned(),
        identities: vec![NewIdentity {
            identity_id: "identity-g".to_owned(),
            email: "owner@example.org".to_owned(),
            display_name: "Owner".to_owned(),
            is_default: true,
            sendable: IdentitySendable::Provisional,
        }],
    };
    writing(&store, move |tx| {
        insert_imap_account(tx, &new, Timestamp::from_millis(0))
    });
    list(&store, LISTING);
    (scratch, store)
}

type Listed = (&'static str, Option<MailboxRole>);
const LISTING: &[Listed] = &[
    ("INBOX", Some(MailboxRole::Inbox)),
    ("Archive", Some(MailboxRole::Archive)),
    ("Old mail", None),
    ("Trash", Some(MailboxRole::Trash)),
];

fn list(store: &Store, listing: &'static [Listed]) {
    writing(store, move |tx| {
        let observed: Vec<ObservedMailbox> = listing
            .iter()
            .map(|(name, role)| ObservedMailbox {
                remote_name: (*name).to_owned(),
                delimiter: Some('/'),
                kind: MailboxKind::Folder,
                role: *role,
                selectable: true,
                takes_archived: false,
            })
            .collect();
        reconcile_mailboxes(tx, "g", &observed).map(drop)
    });
}

fn id(store: &Store, name: &'static str) -> i64 {
    reading(store, move |tx| {
        Ok(tx
            .query_row(
                "SELECT mailbox_id FROM mailboxes WHERE account_id = 'g' AND remote_name = ?1",
                [name],
                |row| row.get(0),
            )
            .unwrap())
    })
}

/// The folder playing `role`, and whether the user chose it.
fn holder(store: &Store, role: MailboxRole) -> Option<(String, bool)> {
    let listed = reading(store, |tx| Ok(mailboxes(tx, "g")?.unwrap().mailboxes));
    let mut holders = listed
        .into_iter()
        .filter(|mailbox| mailbox.role == Some(role));
    let found = holders
        .next()
        .map(|mailbox| (mailbox.name, mailbox.role_chosen));
    assert!(holders.next().is_none(), "one folder at most plays a role");
    found
}

fn choose(store: &Store, role: FolderRole, mailbox: Option<i64>) {
    writing(store, move |tx| choose_folder(tx, "g", role, mailbox));
}

fn refusal(store: &Store, role: FolderRole, mailbox: i64) -> StoreError {
    let refused = std::cell::RefCell::new(None);
    reading(store, |tx| {
        *refused.borrow_mut() = Some(choose_folder(tx, "g", role, Some(mailbox)).unwrap_err());
        Ok(())
    });
    refused.into_inner().unwrap()
}

#[test]
fn a_chosen_folder_outlasts_listings_and_gives_way_again() {
    let (_scratch, store) = scratch();
    let old_mail = id(&store, "Old mail");
    assert_eq!(
        holder(&store, MailboxRole::Archive),
        Some(("Archive".to_owned(), false))
    );

    choose(&store, FolderRole::Archive, Some(old_mail));
    assert_eq!(
        holder(&store, MailboxRole::Archive),
        Some(("Old mail".to_owned(), true))
    );
    list(&store, LISTING);
    assert_eq!(
        holder(&store, MailboxRole::Archive),
        Some(("Old mail".to_owned(), true))
    );
    assert_eq!(
        holder(&store, MailboxRole::Trash),
        Some(("Trash".to_owned(), false))
    );

    choose(&store, FolderRole::Archive, None);
    assert_eq!(
        holder(&store, MailboxRole::Archive),
        Some(("Archive".to_owned(), false))
    );
}

#[test]
fn a_choice_rests_while_its_folder_is_not_listed() {
    let (_scratch, store) = scratch();
    let old_mail = id(&store, "Old mail");
    choose(&store, FolderRole::Trash, Some(old_mail));
    assert_eq!(
        holder(&store, MailboxRole::Trash),
        Some(("Old mail".to_owned(), true))
    );

    const WITHOUT: &[Listed] = &[
        ("INBOX", Some(MailboxRole::Inbox)),
        ("Archive", Some(MailboxRole::Archive)),
        ("Trash", Some(MailboxRole::Trash)),
    ];
    list(&store, WITHOUT);
    let trash = id(&store, "Trash");
    let filed_into = reading(&store, |tx| super::super::intents::trash_mailbox(tx, "g"));
    assert_eq!(filed_into, trash);

    list(&store, LISTING);
    assert_eq!(
        holder(&store, MailboxRole::Trash),
        Some(("Old mail".to_owned(), true))
    );
    let filed_into = reading(&store, |tx| super::super::intents::trash_mailbox(tx, "g"));
    assert_eq!(filed_into, old_mail);
}

/// The unified views read the role each list row copies.
#[test]
fn list_rows_follow_their_mailboxs_role() {
    let (_scratch, store) = scratch();
    let old_mail = id(&store, "Old mail");
    writing(&store, move |tx| {
        tx.execute_batch(&format!(
            "INSERT INTO logical_messages (message_id, account_id, created_at) VALUES (1, 'g', 0);
             INSERT INTO occurrences (occurrence_id, account_id, mailbox_id, message_id, state,
               first_seen_at, last_seen_at) VALUES (11, 'g', {old_mail}, 1, 'present', 0, 0);"
        ))
        .unwrap();
        list_rows::refresh(tx, &std::collections::BTreeSet::from([11]))
    });
    let copied = |store: &Store| {
        reading(store, |tx| {
            Ok(tx
                .query_row(
                    "SELECT mailbox_role FROM d_list_rows WHERE occurrence_id = 11",
                    [],
                    |row| row.get::<_, Option<String>>(0),
                )
                .unwrap())
        })
    };
    assert_eq!(copied(&store), None);
    choose(&store, FolderRole::Archive, Some(old_mail));
    assert_eq!(copied(&store).as_deref(), Some("archive"));

    // A listing that changes a role moves the copies too.
    choose(&store, FolderRole::Archive, None);
    const MARKED: &[Listed] = &[
        ("INBOX", Some(MailboxRole::Inbox)),
        ("Archive", None),
        ("Old mail", Some(MailboxRole::Archive)),
        ("Trash", Some(MailboxRole::Trash)),
    ];
    list(&store, MARKED);
    assert_eq!(copied(&store).as_deref(), Some("archive"));
}

#[test]
fn a_folder_that_does_not_fit_is_refused() {
    let (_scratch, store) = scratch();
    let old_mail = id(&store, "Old mail");
    for (role, name) in [
        (FolderRole::Archive, "INBOX"),
        (FolderRole::Archive, "Trash"),
        (FolderRole::Trash, "Archive"),
    ] {
        let error = refusal(&store, role, id(&store, name));
        assert!(
            matches!(error, StoreError::InvalidInput { .. }),
            "{name}: {error:?}"
        );
    }
    assert!(matches!(
        refusal(&store, FolderRole::Archive, 999),
        StoreError::NotFound { .. }
    ));

    for change in ["kind = 'virtual'", "selectable = 0", "sync_state = 'gone'"] {
        writing(&store, move |tx| {
            tx.execute(
                &format!("UPDATE mailboxes SET {change} WHERE mailbox_id = ?1"),
                [old_mail],
            )
            .unwrap();
            Ok(())
        });
        let error = refusal(&store, FolderRole::Archive, old_mail);
        assert!(
            matches!(error, StoreError::InvalidInput { .. }),
            "{change}: {error:?}"
        );
        writing(&store, move |tx| {
            tx.execute(
                "UPDATE mailboxes SET kind = 'folder', selectable = 1, sync_state = 'new'
                 WHERE mailbox_id = ?1",
                [old_mail],
            )
            .unwrap();
            Ok(())
        });
    }

    // A provider that fixes its folders takes no choice.
    writing(&store, |tx| {
        tx.execute(
            "UPDATE accounts SET provider = 'proton_bridge' WHERE account_id = 'g'",
            [],
        )
        .unwrap();
        Ok(())
    });
    let error = refusal(&store, FolderRole::Archive, old_mail);
    assert!(
        matches!(error, StoreError::InvalidInput { .. }),
        "{error:?}"
    );
}
