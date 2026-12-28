//! Mailbox discovery, the epoch check and the pass's reads (spec/04
//! steps 1 to 3) over a real store: new rows, `gone` with occurrences
//! kept, returning rows, changed roles, the generation advancing only
//! on change, the local archive refused, epoch adoption and changes,
//! the sync targets and the fetch cursor, and the schema's refusal of
//! an occurrence that mixes two accounts (plan M2.4 acceptance).

use rusqlite::params;

use super::*;
use crate::accounts::{
    EndpointSecurity, IdentitySendable, NewBridgeAccount, NewIdentity, NewImapEndpoint,
    insert_bridge_account,
};
use crate::intents::{FlagChange, IntentFlag, IntentOrigin, MOVED_ELSEWHERE};
use crate::objects::ObjectStore;
use crate::testing::{reading, scratch_paths, test_seams, writing};
use crate::{BreakerResolution, Classified, Store, Timestamp, open};
use std::collections::VecDeque;

const NOW_MS: i64 = 1_735_689_600_000;

fn bridge_account(account_id: &str) -> NewBridgeAccount {
    NewBridgeAccount {
        account_id: account_id.to_owned(),
        display_name: format!("Bridge {account_id}"),
        endpoint: NewImapEndpoint {
            imap_port: 1143,
            imap_security: EndpointSecurity::StartTls,
            smtp_port: 1025,
            smtp_security: EndpointSecurity::StartTls,
            username: "owner@example.org".to_owned(),
            credential_ref: format!("account/{account_id}/bridge-password"),
            trusted_cert_sha256: "00".repeat(32),
            address_mode: None,
            capabilities_json: "{}".to_owned(),
        },
        identities: vec![NewIdentity {
            identity_id: format!("identity-{account_id}"),
            email: "owner@example.org".to_owned(),
            display_name: "Owner".to_owned(),
            is_default: true,
            sendable: IdentitySendable::Provisional,
        }],
    }
}

/// A store with two Bridge accounts, `a` and `b`.
fn scratch() -> (sb_test_support::ScratchDir, Store) {
    let (scratch, paths) = scratch_paths("sync-mailboxes");
    let store = open(&paths, &test_seams(sb_test_support::real_fs())).unwrap();
    for id in ["a", "b"] {
        let account = bridge_account(id);
        writing(&store, move |tx| {
            insert_bridge_account(tx, &account, Timestamp::from_millis(NOW_MS))
        });
    }
    (scratch, store)
}

fn mailbox(name: &str, kind: MailboxKind, role: Option<MailboxRole>) -> ObservedMailbox {
    ObservedMailbox {
        remote_name: name.to_owned(),
        delimiter: Some('/'),
        kind,
        role,
        selectable: true,
        takes_archived: false,
    }
}

fn bridge_listing() -> Vec<ObservedMailbox> {
    vec![
        mailbox("INBOX", MailboxKind::Folder, Some(MailboxRole::Inbox)),
        mailbox("Sent", MailboxKind::Folder, Some(MailboxRole::Sent)),
        mailbox("All Mail", MailboxKind::Virtual, Some(MailboxRole::All)),
        mailbox("Labels/Work", MailboxKind::Label, None),
        ObservedMailbox {
            selectable: false,
            takes_archived: false,
            ..mailbox("Labels", MailboxKind::Label, None)
        },
    ]
}

fn reconcile(store: &Store, account: &str, listing: Vec<ObservedMailbox>) -> Reconciled {
    let account = account.to_owned();
    writing(store, move |tx| reconcile_mailboxes(tx, &account, &listing))
}

/// `(remote_name, kind, role, selectable, sync_state)` for `account`.
fn rows(store: &Store, account: &str) -> Vec<(String, String, Option<String>, bool, String)> {
    let account = account.to_owned();
    writing(store, move |tx| {
        let mut statement = tx
            .prepare(
                "SELECT remote_name, kind, role, selectable, sync_state FROM mailboxes
                 WHERE account_id = ?1 ORDER BY remote_name",
            )
            .unwrap();
        let rows = statement
            .query_map(params![account], |row| {
                Ok((
                    row.get(0)?,
                    row.get(1)?,
                    row.get(2)?,
                    row.get(3)?,
                    row.get(4)?,
                ))
            })
            .unwrap()
            .map(Result::unwrap)
            .collect();
        Ok(rows)
    })
}

fn generation(store: &Store) -> u64 {
    writing(store, |tx| crate::list_rows::generation(tx))
}

fn mailbox_id(store: &Store, account: &str, name: &str) -> i64 {
    let (account, name) = (account.to_owned(), name.to_owned());
    writing(store, move |tx| {
        Ok(tx
            .query_row(
                "SELECT mailbox_id FROM mailboxes WHERE account_id = ?1 AND remote_name = ?2",
                params![account, name],
                |row| row.get(0),
            )
            .unwrap())
    })
}

/// A present occurrence of a new logical message of `message_account`
/// in `mailbox_id`, recorded as `occurrence_account`.
fn insert_occurrence(
    store: &Store,
    occurrence_account: &str,
    message_account: &str,
    mailbox_id: i64,
) -> Result<(), StoreError> {
    let (occurrence_account, message_account) =
        (occurrence_account.to_owned(), message_account.to_owned());
    sb_test_support::block_on(store.write(crate::WritePriority::User, move |tx| {
        tx.execute(
            "INSERT INTO logical_messages (account_id, created_at) VALUES (?1, ?2)",
            params![message_account, NOW_MS],
        )
        .map_err(|e| classify(e, "insert a test message"))?;
        let message_id = tx.last_insert_rowid();
        tx.execute(
            "INSERT INTO occurrences
             (account_id, mailbox_id, uidvalidity, uid, message_id, state,
              first_seen_at, last_seen_at)
             VALUES (?1, ?2, 7, 1, ?3, 'present', ?4, ?4)",
            params![occurrence_account, mailbox_id, message_id, NOW_MS],
        )
        .map_err(|e| classify(e, "insert a test occurrence"))?;
        Ok(())
    }))
}

#[test]
fn a_first_listing_inserts_every_mailbox_new() {
    let (_scratch, store) = scratch();
    let before = generation(&store);

    let reconciled = reconcile(&store, "a", bridge_listing());

    assert_eq!(reconciled.added.len(), 5);
    assert!(reconciled.changed.is_empty() && reconciled.gone.is_empty());
    assert_eq!(
        rows(&store, "a"),
        vec![
            (
                "All Mail".into(),
                "virtual".into(),
                Some("all".into()),
                true,
                "new".into()
            ),
            (
                "INBOX".into(),
                "folder".into(),
                Some("inbox".into()),
                true,
                "new".into()
            ),
            ("Labels".into(), "label".into(), None, false, "new".into()),
            (
                "Labels/Work".into(),
                "label".into(),
                None,
                true,
                "new".into()
            ),
            (
                "Sent".into(),
                "folder".into(),
                Some("sent".into()),
                true,
                "new".into()
            ),
        ]
    );
    assert!(rows(&store, "b").is_empty(), "another account is untouched");
    assert_eq!(generation(&store), before + 1, "the sidebar re-reads");
}

#[test]
fn an_unchanged_listing_writes_nothing() {
    let (_scratch, store) = scratch();
    reconcile(&store, "a", bridge_listing());
    let before = generation(&store);

    let reconciled = reconcile(&store, "a", bridge_listing());

    assert!(reconciled.is_empty());
    assert_eq!(generation(&store), before);
}

#[test]
fn a_missing_mailbox_goes_gone_with_its_occurrences_and_returns() {
    let (_scratch, store) = scratch();
    reconcile(&store, "a", bridge_listing());
    let work = mailbox_id(&store, "a", "Labels/Work");
    insert_occurrence(&store, "a", "a", work).unwrap();

    let without_work: Vec<_> = bridge_listing()
        .into_iter()
        .filter(|mailbox| mailbox.remote_name != "Labels/Work")
        .collect();
    let reconciled = reconcile(&store, "a", without_work);
    assert_eq!(reconciled.gone, vec![work]);
    let state = rows(&store, "a")
        .into_iter()
        .find(|row| row.0 == "Labels/Work")
        .unwrap()
        .4;
    assert_eq!(state, "gone");
    let kept: i64 = writing(&store, move |tx| {
        Ok(tx
            .query_row(
                "SELECT COUNT(*) FROM occurrences WHERE mailbox_id = ?1",
                params![work],
                |row| row.get(0),
            )
            .unwrap())
    });
    assert_eq!(kept, 1, "a gone mailbox keeps its occurrences");

    // Listed again: back to `new`, having never adopted an epoch.
    let reconciled = reconcile(&store, "a", bridge_listing());
    assert_eq!(reconciled.returned, vec![work]);
    assert!(reconciled.changed.is_empty());
    let state = rows(&store, "a")
        .into_iter()
        .find(|row| row.0 == "Labels/Work")
        .unwrap()
        .4;
    assert_eq!(state, "new");
}

#[test]
fn a_changed_role_or_selectability_is_reported() {
    let (_scratch, store) = scratch();
    reconcile(&store, "a", bridge_listing());
    let sent = mailbox_id(&store, "a", "Sent");

    let mut listing = bridge_listing();
    for mailbox in &mut listing {
        if mailbox.remote_name == "Sent" {
            mailbox.role = None;
        }
    }
    let reconciled = reconcile(&store, "a", listing);

    assert_eq!(reconciled.changed, vec![sent]);
    let role = rows(&store, "a")
        .into_iter()
        .find(|row| row.0 == "Sent")
        .unwrap()
        .2;
    assert_eq!(role, None);
}

#[test]
fn bad_listings_and_the_local_archive_are_refused() {
    let (_scratch, store) = scratch();
    let local: String = writing(&store, |tx| {
        Ok(tx
            .query_row(
                "SELECT account_id FROM accounts WHERE kind = 'local'",
                [],
                |row| row.get(0),
            )
            .unwrap())
    });
    let refused = |account: String, listing: Vec<ObservedMailbox>| {
        sb_test_support::block_on(store.write(crate::WritePriority::User, move |tx| {
            reconcile_mailboxes(tx, &account, &listing)
        }))
    };
    let before = generation(&store);
    assert!(matches!(
        refused(local, bridge_listing()),
        Err(StoreError::InvalidInput { .. })
    ));
    assert!(matches!(
        refused("missing".into(), bridge_listing()),
        Err(StoreError::NotFound { .. })
    ));
    let mut twice = bridge_listing();
    twice.push(mailbox("INBOX", MailboxKind::Folder, None));
    assert!(matches!(
        refused("a".into(), twice),
        Err(StoreError::InvalidInput { .. })
    ));
    assert!(matches!(
        refused("a".into(), vec![mailbox("", MailboxKind::Folder, None)]),
        Err(StoreError::InvalidInput { .. })
    ));
    assert!(
        rows(&store, "a").is_empty(),
        "a refused listing writes nothing"
    );
    assert_eq!(
        generation(&store),
        before,
        "a refused listing advances no generation"
    );
}

#[test]
fn the_first_epoch_is_adopted_and_a_moved_one_is_reported() {
    let (_scratch, store) = scratch();
    reconcile(&store, "a", bridge_listing());
    let inbox = mailbox_id(&store, "a", "INBOX");
    let check =
        |uidvalidity: u32| writing(&store, move |tx| check_epoch(tx, "a", inbox, uidvalidity));
    let state = || {
        rows(&store, "a")
            .into_iter()
            .find(|row| row.0 == "INBOX")
            .unwrap()
            .4
    };

    assert_eq!(check(7), EpochCheck::Adopted);
    assert_eq!(state(), "backfilling");
    assert_eq!(check(7), EpochCheck::Unchanged);
    assert_eq!(check(8), EpochCheck::Changed);
    assert_eq!(state(), "epoch_changed");
    assert_eq!(
        check(8),
        EpochCheck::Changed,
        "stays changed until resolved"
    );
    // The server back on the stored epoch before the change was
    // resolved: no change after all, and sync resumes.
    assert_eq!(check(7), EpochCheck::Unchanged);
    assert_eq!(state(), "backfilling");

    let refused = sb_test_support::block_on(store.write(crate::WritePriority::User, move |tx| {
        check_epoch(tx, "b", inbox, 7)
    }));
    assert!(
        matches!(refused, Err(StoreError::NotFound { .. })),
        "another account's mailbox"
    );
    let zero = sb_test_support::block_on(store.write(crate::WritePriority::User, move |tx| {
        check_epoch(tx, "a", inbox, 0)
    }));
    assert!(matches!(zero, Err(StoreError::InvalidInput { .. })));
}

#[test]
fn a_null_epoch_with_occurrences_is_a_change() {
    // After a restore (spec/03), a mailbox may keep occurrences while
    // its epoch is NULL: spec/04 counts that as an epoch change.
    let (_scratch, store) = scratch();
    reconcile(&store, "a", bridge_listing());
    let inbox = mailbox_id(&store, "a", "INBOX");
    insert_occurrence(&store, "a", "a", inbox).unwrap();

    let check = writing(&store, move |tx| check_epoch(tx, "a", inbox, 7));

    assert_eq!(check, EpochCheck::Changed);
}

#[test]
fn an_occurrence_mixing_two_accounts_is_refused_by_the_schema() {
    // plan M2.4: schema-level cross-account rejection. The composite
    // keys tie an occurrence's account to its mailbox's and message's.
    let (_scratch, store) = scratch();
    reconcile(&store, "a", bridge_listing());
    reconcile(&store, "b", bridge_listing());
    let inbox_a = mailbox_id(&store, "a", "INBOX");

    assert!(
        insert_occurrence(&store, "a", "b", inbox_a).is_err(),
        "a message of another account"
    );
    assert!(
        insert_occurrence(&store, "b", "b", inbox_a).is_err(),
        "a mailbox of another account"
    );
    insert_occurrence(&store, "a", "a", inbox_a).expect("one account throughout");
}

// Header batches (spec/04 step 3).

const EPOCH: u32 = 7;

/// Account `a` listed and its INBOX and All Mail on epoch 7.
fn syncing(store: &Store) -> (i64, i64) {
    reconcile(store, "a", bridge_listing());
    let inbox = mailbox_id(store, "a", "INBOX");
    let all = mailbox_id(store, "a", "All Mail");
    for mailbox in [inbox, all] {
        writing(store, move |tx| check_epoch(tx, "a", mailbox, EPOCH));
    }
    (inbox, all)
}

fn header(uid: u32, key: Option<&str>, subject: &str) -> SyncedHeader {
    let raw = format!(
        "Subject: {subject}\r\nDelivered-To: owner@example.org\r\nX-Pm-Internal-Id: {}\r\n\r\n",
        key.unwrap_or("-")
    );
    SyncedHeader {
        uid,
        flags: SyncedFlags::default(),
        internal_date: Some(Timestamp::from_millis(NOW_MS - i64::from(uid))),
        rfc822_size: Some(1000),
        provider_key: key.map(str::to_owned),
        raw_fields: raw.into_bytes(),
        columns: HeaderColumns {
            subject: Some(subject.to_owned()),
            from_json: Some(r#"[{"address":"sender@example.org","name":"Sender"}]"#.to_owned()),
            delivered_to_json: Some(r#"["owner@example.org"]"#.to_owned()),
            ..HeaderColumns::default()
        },
    }
}

fn commit(
    store: &Store,
    mailbox: i64,
    expected: Option<u32>,
    next: u32,
    headers: Vec<SyncedHeader>,
) -> Result<HeaderBatchStats, StoreError> {
    sb_test_support::block_on(store.write(crate::WritePriority::Sync, move |tx| {
        commit_header_batch(
            tx,
            &HeaderBatch {
                account_id: "a",
                mailbox_id: mailbox,
                uidvalidity: EPOCH,
                expected_uidnext: expected,
                next_uidnext: next,
                caught_up: true,
                headers: &headers,
            },
            Timestamp::from_millis(NOW_MS),
        )
    }))
}

/// `(uid, state, provider_key)` of a mailbox's occurrences by id.
fn occurrences(store: &Store, mailbox: i64) -> Vec<(i64, String, Option<String>)> {
    writing(store, move |tx| {
        let mut statement = tx
            .prepare(
                "SELECT o.uid, o.state, lm.provider_key FROM occurrences o
                 JOIN logical_messages lm ON lm.message_id = o.message_id
                 WHERE o.mailbox_id = ?1 ORDER BY o.occurrence_id",
            )
            .unwrap();
        let rows = statement
            .query_map(params![mailbox], |row| {
                Ok((row.get(0)?, row.get(1)?, row.get(2)?))
            })
            .unwrap()
            .map(Result::unwrap)
            .collect();
        Ok(rows)
    })
}

fn checkpoint(store: &Store, mailbox: i64) -> (Option<i64>, String) {
    writing(store, move |tx| {
        Ok(tx
            .query_row(
                "SELECT uidnext, sync_state FROM mailboxes WHERE mailbox_id = ?1",
                params![mailbox],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .unwrap())
    })
}

fn count(store: &Store, sql: &'static str) -> i64 {
    writing(store, move |tx| {
        Ok(tx.query_row(sql, [], |row| row.get(0)).unwrap())
    })
}

#[test]
fn a_batch_lands_headers_occurrences_and_its_checkpoint_together() {
    let (_scratch, store) = scratch();
    let (inbox, _) = syncing(&store);
    let before = generation(&store);

    let stats = commit(
        &store,
        inbox,
        None,
        3,
        vec![
            header(1, Some("pm-1"), "First"),
            header(2, Some("pm-2"), "Second"),
        ],
    )
    .unwrap();

    assert_eq!(
        stats,
        HeaderBatchStats {
            inserted: 2,
            refreshed: 0,
            superseded: 0,
            new_messages: 2
        }
    );
    assert_eq!(checkpoint(&store, inbox), (Some(3), "synced".to_owned()));
    let (raw, delivered): (Vec<u8>, String) = writing(&store, |tx| {
        Ok(tx
            .query_row(
                "SELECT h.raw_fields, h.delivered_to_json FROM message_headers h
                 JOIN logical_messages lm ON lm.message_id = h.message_id
                 WHERE lm.provider_key = 'pm-1'",
                [],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .unwrap())
    });
    assert!(
        String::from_utf8(raw)
            .unwrap()
            .starts_with("Subject: First")
    );
    assert_eq!(delivered, r#"["owner@example.org"]"#);
    assert_eq!(
        count(
            &store,
            "SELECT COUNT(*) FROM d_list_rows WHERE subject IN ('First', 'Second')"
        ),
        2,
        "the lists show the header-only rows"
    );
    assert!(generation(&store) > before);
}

#[test]
fn one_provider_key_groups_occurrences_across_mailboxes() {
    let (_scratch, store) = scratch();
    let (inbox, all) = syncing(&store);

    commit(
        &store,
        inbox,
        None,
        2,
        vec![header(1, Some("pm-1"), "Shared")],
    )
    .unwrap();
    let stats = commit(
        &store,
        all,
        None,
        10,
        vec![header(9, Some("pm-1"), "Shared")],
    )
    .unwrap();

    assert_eq!(stats.new_messages, 0, "the same Proton message");
    assert_eq!(
        count(
            &store,
            "SELECT COUNT(*) FROM logical_messages WHERE provider_key = 'pm-1'"
        ),
        1
    );
    assert_eq!(count(&store, "SELECT COUNT(*) FROM message_headers"), 1);
    assert_eq!(occurrences(&store, all).len(), 1);
}

#[test]
fn a_reused_uid_supersedes_the_old_binding() {
    // plan M2.4: UID reuse marks the old occurrence superseded and
    // inserts the new one.
    let (_scratch, store) = scratch();
    let (inbox, _) = syncing(&store);
    commit(&store, inbox, None, 2, vec![header(1, Some("pm-1"), "Old")]).unwrap();

    let stats = commit(
        &store,
        inbox,
        Some(2),
        2,
        vec![header(1, Some("pm-9"), "New")],
    )
    .unwrap();

    assert_eq!((stats.superseded, stats.inserted), (1, 1));
    assert_eq!(
        occurrences(&store, inbox),
        vec![
            (1, "superseded".to_owned(), Some("pm-1".to_owned())),
            (1, "present".to_owned(), Some("pm-9".to_owned())),
        ]
    );
    assert_eq!(
        count(
            &store,
            "SELECT COUNT(*) FROM d_list_rows WHERE subject = 'Old'"
        ),
        0,
        "the superseded row leaves the lists"
    );
}

#[test]
fn the_same_message_at_its_locator_only_refreshes_flags() {
    let (_scratch, store) = scratch();
    let (inbox, _) = syncing(&store);
    commit(
        &store,
        inbox,
        None,
        2,
        vec![header(1, Some("pm-1"), "Mail")],
    )
    .unwrap();

    let mut seen = header(1, Some("pm-1"), "Mail");
    seen.flags = SyncedFlags {
        seen: true,
        keywords: vec![
            "$Forwarded".to_owned(),
            "$Archived".to_owned(),
            "$Forwarded".to_owned(),
        ],
        ..SyncedFlags::default()
    };
    let stats = commit(&store, inbox, Some(2), 2, vec![seen]).unwrap();

    assert_eq!(
        (stats.refreshed, stats.inserted, stats.new_messages),
        (1, 0, 0)
    );
    let (f_seen, keywords): (bool, String) = writing(&store, move |tx| {
        Ok(tx
            .query_row(
                "SELECT f_seen, keywords FROM occurrences WHERE mailbox_id = ?1",
                params![inbox],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .unwrap())
    });
    assert!(f_seen);
    assert_eq!(
        keywords, r#"["$Archived","$Forwarded"]"#,
        "sorted and deduplicated"
    );
}

#[test]
fn headers_without_a_provider_key_group_nothing() {
    let (_scratch, store) = scratch();
    let (inbox, _) = syncing(&store);

    let stats = commit(
        &store,
        inbox,
        None,
        3,
        vec![header(1, None, "A"), header(2, None, "B")],
    )
    .unwrap();

    assert_eq!(stats.new_messages, 2);
}

#[test]
fn a_stale_or_misplaced_batch_is_refused_and_writes_nothing() {
    let (_scratch, store) = scratch();
    let (inbox, _) = syncing(&store);
    commit(
        &store,
        inbox,
        None,
        2,
        vec![header(1, Some("pm-1"), "Mail")],
    )
    .unwrap();

    // The checkpoint moved to 2 since this fetch was planned at NULL.
    let stale = commit(
        &store,
        inbox,
        None,
        3,
        vec![header(2, Some("pm-2"), "Late")],
    );
    assert!(
        matches!(stale, Err(StoreError::Conflict { .. })),
        "{stale:?}"
    );

    // A listed mailbox whose epoch was never adopted is not syncing.
    let sent = mailbox_id(&store, "a", "Sent");
    let unsynced = commit(&store, sent, None, 2, vec![header(1, Some("pm-3"), "Sent")]);
    assert!(
        matches!(unsynced, Err(StoreError::Conflict { .. })),
        "{unsynced:?}"
    );

    // Another epoch's headers.
    let epoch = sb_test_support::block_on(store.write(crate::WritePriority::Sync, move |tx| {
        commit_header_batch(
            tx,
            &HeaderBatch {
                account_id: "a",
                mailbox_id: inbox,
                uidvalidity: EPOCH + 1,
                expected_uidnext: Some(2),
                next_uidnext: 3,
                caught_up: true,
                headers: &[header(2, Some("pm-2"), "Other epoch")],
            },
            Timestamp::from_millis(NOW_MS),
        )
    }));
    assert!(
        matches!(epoch, Err(StoreError::Conflict { .. })),
        "{epoch:?}"
    );

    assert_eq!(checkpoint(&store, inbox), (Some(2), "synced".to_owned()));
    assert_eq!(occurrences(&store, inbox).len(), 1);
}

#[test]
fn a_failure_mid_batch_rolls_the_whole_batch_back() {
    // plan M2.4: a cut batch resumes without gaps or duplicates. The
    // second header fails after the first was written; the
    // transaction leaves neither it nor the checkpoint.
    let (_scratch, store) = scratch();
    let (inbox, _) = syncing(&store);
    let mut broken = header(2, Some("pm-2"), "Broken");
    broken.rfc822_size = Some(u64::MAX);

    let failed = commit(
        &store,
        inbox,
        None,
        3,
        vec![header(1, Some("pm-1"), "Fine"), broken],
    );

    assert!(
        matches!(failed, Err(StoreError::InvalidInput { .. })),
        "{failed:?}"
    );
    assert!(occurrences(&store, inbox).is_empty());
    assert_eq!(
        count(
            &store,
            "SELECT COUNT(*) FROM logical_messages WHERE provider_key IS NOT NULL"
        ),
        0
    );
    assert_eq!(checkpoint(&store, inbox), (None, "backfilling".to_owned()));

    // The retried batch then lands once.
    commit(
        &store,
        inbox,
        None,
        3,
        vec![
            header(1, Some("pm-1"), "Fine"),
            header(2, Some("pm-2"), "Fixed"),
        ],
    )
    .unwrap();
    assert_eq!(occurrences(&store, inbox).len(), 2);
}

#[test]
fn malformed_batches_are_refused_before_any_write() {
    let (_scratch, store) = scratch();
    let (inbox, _) = syncing(&store);
    let refused = |headers: Vec<SyncedHeader>, next: u32| {
        matches!(
            commit(&store, inbox, None, next, headers),
            Err(StoreError::InvalidInput { .. })
        )
    };

    let too_many: Vec<_> = (1..=251).map(|uid| header(uid, None, "Bulk")).collect();
    assert!(refused(too_many, 300), "more than 250 headers");
    assert!(refused(vec![header(0, None, "Zero")], 2), "UID 0");
    assert!(
        refused(vec![header(1, None, "A"), header(1, None, "B")], 2),
        "a repeated UID"
    );
    assert!(
        refused(vec![header(5, None, "High")], 5),
        "a UID at the checkpoint"
    );
    let mut huge = header(1, None, "Huge");
    huge.raw_fields = vec![b'x'; MAX_HEADER_BATCH_BYTES];
    assert!(refused(vec![huge], 2), "over the write budget");
    assert!(occurrences(&store, inbox).is_empty());
}

#[test]
fn a_backfill_below_the_checkpoint_keeps_it_and_it_never_moves_back() {
    // spec/04: the fetch also backfills UIDs below `uidnext` that have
    // no occurrence; the checkpoint stays where it is.
    let (_scratch, store) = scratch();
    let (inbox, _) = syncing(&store);
    commit(
        &store,
        inbox,
        None,
        5,
        vec![header(4, Some("pm-4"), "Four")],
    )
    .unwrap();

    commit(
        &store,
        inbox,
        Some(5),
        5,
        vec![header(2, Some("pm-2"), "Late")],
    )
    .unwrap();
    assert_eq!(checkpoint(&store, inbox).0, Some(5));
    assert_eq!(occurrences(&store, inbox).len(), 2);

    let back = commit(
        &store,
        inbox,
        Some(5),
        3,
        vec![header(1, Some("pm-1"), "Back")],
    );
    assert!(
        matches!(back, Err(StoreError::InvalidInput { .. })),
        "{back:?}"
    );
    assert_eq!(checkpoint(&store, inbox).0, Some(5));
}

// The pass's reads (spec/04 steps 2 and 3): which mailboxes a pass
// works through, and one mailbox's cursor for the header fetch.

/// One occurrence of `mailbox_id` on account `a`, of any epoch, UID
/// and state — the rows `insert_occurrence` cannot write.
fn occurrence(store: &Store, mailbox_id: i64, uidvalidity: u32, uid: u32, state: &str) {
    let state = state.to_owned();
    sb_test_support::block_on(store.write(crate::WritePriority::User, move |tx| {
        tx.execute(
            "INSERT INTO logical_messages (account_id, created_at) VALUES ('a', ?1)",
            params![NOW_MS],
        )
        .map_err(|e| classify(e, "insert a test message"))?;
        let message_id = tx.last_insert_rowid();
        tx.execute(
            "INSERT INTO occurrences
             (account_id, mailbox_id, uidvalidity, uid, message_id, state,
              first_seen_at, last_seen_at)
             VALUES ('a', ?1, ?2, ?3, ?4, ?5, ?6, ?6)",
            params![
                mailbox_id,
                i64::from(uidvalidity),
                i64::from(uid),
                message_id,
                state,
                NOW_MS
            ],
        )
        .map_err(|e| classify(e, "insert a test occurrence"))?;
        Ok(())
    }))
    .unwrap();
}

fn targets(store: &Store, account: &str) -> Vec<SyncTarget> {
    let account = account.to_owned();
    reading(store, move |tx| sync_targets(tx, &account))
}

fn cursor(store: &Store, account: &str, mailbox: i64, uidvalidity: u32) -> MailboxCursor {
    let account = account.to_owned();
    reading(store, move |tx| {
        mailbox_cursor(tx, &account, mailbox, uidvalidity)
    })
}

#[test]
fn the_pass_targets_the_inbox_first_then_each_selectable_by_name() {
    // spec/04: "Sync every selectable mailbox", the pass starting at
    // the INBOX. "Labels" is unselectable and never a target; a `gone`
    // mailbox is none either.
    let (_scratch, store) = scratch();
    reconcile(&store, "a", bridge_listing());

    let names = |store: &Store| {
        targets(store, "a")
            .into_iter()
            .map(|target| target.remote_name)
            .collect::<Vec<_>>()
    };
    assert_eq!(names(&store), ["INBOX", "All Mail", "Labels/Work", "Sent"]);
    for target in targets(&store, "a") {
        assert_eq!(
            target.mailbox_id,
            mailbox_id(&store, "a", &target.remote_name)
        );
    }

    // A mailbox missing from the next LIST is `gone` and leaves the pass.
    let without_sent: Vec<_> = bridge_listing()
        .into_iter()
        .filter(|mailbox| mailbox.remote_name != "Sent")
        .collect();
    reconcile(&store, "a", without_sent);
    assert_eq!(names(&store), ["INBOX", "All Mail", "Labels/Work"]);
}

#[test]
fn the_pass_refuses_a_non_imap_or_unknown_account() {
    let (_scratch, store) = scratch();
    let local: String = reading(&store, |tx| {
        Ok(tx
            .query_row(
                "SELECT account_id FROM accounts WHERE kind = 'local'",
                [],
                |row| row.get(0),
            )
            .unwrap())
    });
    let refused = |account: String| {
        sb_test_support::block_on(store.write(crate::WritePriority::User, move |tx| {
            sync_targets(tx, &account)
        }))
    };

    assert!(matches!(
        refused(local),
        Err(StoreError::InvalidInput { .. })
    ));
    assert!(matches!(
        refused("missing".into()),
        Err(StoreError::NotFound { .. })
    ));
}

#[test]
fn a_fresh_mailbox_has_an_empty_unsynced_cursor() {
    let (_scratch, store) = scratch();
    reconcile(&store, "a", bridge_listing());
    let inbox = mailbox_id(&store, "a", "INBOX");

    let cursor = cursor(&store, "a", inbox, EPOCH);

    assert_eq!(
        cursor,
        MailboxCursor {
            uidnext: None,
            synced: false,
            current_uids: vec![],
        }
    );
}

#[test]
fn a_committed_batch_moves_the_cursor() {
    let (_scratch, store) = scratch();
    let (inbox, _) = syncing(&store);
    commit(
        &store,
        inbox,
        None,
        3,
        vec![
            header(2, Some("pm-2"), "Second"),
            header(1, Some("pm-1"), "First"),
        ],
    )
    .unwrap();

    let cursor = cursor(&store, "a", inbox, EPOCH);

    assert_eq!(
        cursor,
        MailboxCursor {
            uidnext: Some(3),
            synced: true,
            current_uids: vec![1, 2],
        }
    );
}

#[test]
fn the_cursor_holds_only_the_epochs_current_uids() {
    // The current set is `present` and `vanish_pending` of the
    // mailbox's epoch (the occ_current_locator index's): another
    // epoch's and the non-current UIDs stay out.
    let (_scratch, store) = scratch();
    let (inbox, _) = syncing(&store);
    commit(&store, inbox, None, 2, vec![header(1, Some("pm-1"), "Old")]).unwrap();
    // UID reuse: the first binding is superseded, the second current.
    commit(
        &store,
        inbox,
        Some(2),
        2,
        vec![header(1, Some("pm-9"), "New")],
    )
    .unwrap();
    occurrence(&store, inbox, EPOCH, 9, "vanish_pending");
    occurrence(&store, inbox, EPOCH + 1, 5, "present");
    occurrence(&store, inbox, EPOCH, 6, "vanished");
    occurrence(&store, inbox, EPOCH, 7, "epoch_stale");

    let cursor = cursor(&store, "a", inbox, EPOCH);

    assert_eq!(
        cursor,
        MailboxCursor {
            uidnext: Some(2),
            synced: true,
            current_uids: vec![1, 9],
        }
    );
}

#[test]
fn the_cursor_is_scoped_to_the_account_and_a_real_epoch() {
    let (_scratch, store) = scratch();
    let (inbox, _) = syncing(&store);

    let other = sb_test_support::block_on(store.write(crate::WritePriority::User, move |tx| {
        mailbox_cursor(tx, "b", inbox, EPOCH)
    }));
    assert!(
        matches!(other, Err(StoreError::NotFound { .. })),
        "another account's mailbox: {other:?}"
    );
    let zero = sb_test_support::block_on(store.write(crate::WritePriority::User, move |tx| {
        mailbox_cursor(tx, "a", inbox, 0)
    }));
    assert!(
        matches!(zero, Err(StoreError::InvalidInput { .. })),
        "{zero:?}"
    );
    // Another epoch than the stored one: its UIDs would pair with this
    // epoch's checkpoint.
    let stale = sb_test_support::block_on(store.write(crate::WritePriority::User, move |tx| {
        mailbox_cursor(tx, "a", inbox, EPOCH + 1)
    }));
    assert!(
        matches!(stale, Err(StoreError::InvalidInput { .. })),
        "{stale:?}"
    );
}

// Flag sweeps (spec/04 step 5).

/// One sweep batch over account `a`'s mailbox in its epoch.
fn sweep(store: &Store, mailbox: i64, rows: Vec<SweptFlags>) -> Result<FlagSweepStats, StoreError> {
    sb_test_support::block_on(store.write(crate::WritePriority::Sync, move |tx| {
        apply_flag_sweep(
            tx,
            "a",
            mailbox,
            EPOCH,
            &rows,
            Timestamp::from_millis(NOW_MS + 1),
        )
    }))
}

/// `(uid, f_seen, f_flagged, f_answered, f_draft, f_deleted, keywords)`
/// of a mailbox's occurrences, by UID.
#[allow(clippy::type_complexity)]
fn flags(store: &Store, mailbox: i64) -> Vec<(u32, bool, bool, bool, bool, bool, String)> {
    writing(store, move |tx| {
        let mut statement = tx
            .prepare(
                "SELECT uid, f_seen, f_flagged, f_answered, f_draft, f_deleted, keywords
                 FROM occurrences WHERE mailbox_id = ?1 ORDER BY uid",
            )
            .unwrap();
        let rows = statement
            .query_map(params![mailbox], |row| {
                Ok((
                    row.get::<_, i64>(0)? as u32,
                    row.get(1)?,
                    row.get(2)?,
                    row.get(3)?,
                    row.get(4)?,
                    row.get(5)?,
                    row.get(6)?,
                ))
            })
            .unwrap()
            .map(Result::unwrap)
            .collect();
        Ok(rows)
    })
}

fn occurrence_id(store: &Store, mailbox: i64, uid: u32) -> i64 {
    writing(store, move |tx| {
        Ok(tx
            .query_row(
                "SELECT occurrence_id FROM occurrences
                 WHERE mailbox_id = ?1 AND uidvalidity = ?2 AND uid = ?3",
                params![mailbox, i64::from(EPOCH), i64::from(uid)],
                |row| row.get(0),
            )
            .unwrap())
    })
}

/// The local effect of a read intent: the occurrence is read already.
fn mark_read(store: &Store, occurrence: i64) {
    writing(store, move |tx| {
        tx.execute(
            "UPDATE occurrences SET f_seen = 1 WHERE occurrence_id = ?1",
            params![occurrence],
        )
        .unwrap();
        Ok(())
    });
}

/// A `set_flags` intent adding `\Seen`, in `state`, targeting one
/// occurrence (spec/02's Payloads).
fn flag_intent(store: &Store, occurrence: i64, state: &str) {
    let (state, target, args, intent_id) = (
        state.to_owned(),
        format!("{{\"v\":1,\"occurrence_ids\":[{occurrence}]}}"),
        "{\"v\":1,\"add\":[\"\\\\Seen\"],\"remove\":[]}".to_owned(),
        format!("intent-{occurrence}-{state}"),
    );
    writing(store, move |tx| {
        tx.execute(
            "INSERT INTO intents (intent_id, account_id, config_generation, op, target_json,
             args_json, preconditions_json, state, attempts, idempotency_key, origin,
             created_at, updated_at)
             VALUES (?1, 'a', 1, 'set_flags', ?2, ?3, '{\"v\":1}', ?4, 0, ?1, 'user', ?5, ?5)",
            params![intent_id, target, args, state, NOW_MS],
        )
        .unwrap();
        Ok(())
    });
}

#[test]
fn a_sweep_updates_changed_flags_and_counts_the_rest() {
    let (_scratch, store) = scratch();
    let (inbox, _) = syncing(&store);
    commit(
        &store,
        inbox,
        None,
        3,
        vec![header(1, Some("pm-1"), "A"), header(2, Some("pm-2"), "B")],
    )
    .unwrap();
    let before = generation(&store);

    let stats = sweep(
        &store,
        inbox,
        vec![
            SweptFlags {
                uid: 1,
                flags: SyncedFlags {
                    seen: true,
                    keywords: vec!["NonJunk".to_owned(), "$Label1".to_owned()],
                    ..SyncedFlags::default()
                },
            },
            SweptFlags {
                uid: 2,
                flags: SyncedFlags::default(),
            },
            // A UID whose headers step 3 has not fetched yet.
            SweptFlags {
                uid: 9,
                flags: SyncedFlags::default(),
            },
        ],
    )
    .unwrap();

    assert_eq!(
        stats,
        FlagSweepStats {
            updated: 1,
            unchanged: 1,
            unknown: 1,
            held: 0
        }
    );
    assert_eq!(
        flags(&store, inbox),
        vec![
            (
                1,
                true,
                false,
                false,
                false,
                false,
                r#"["$Label1","NonJunk"]"#.to_owned()
            ),
            (2, false, false, false, false, false, "[]".to_owned()),
        ]
    );
    assert_eq!(generation(&store), before + 1, "the list re-reads once");
}

#[test]
fn a_pending_flag_intent_holds_its_flag_and_a_done_one_does_not() {
    let (_scratch, store) = scratch();
    let (inbox, _) = syncing(&store);
    commit(
        &store,
        inbox,
        None,
        3,
        vec![header(1, Some("pm-1"), "A"), header(2, Some("pm-2"), "B")],
    )
    .unwrap();
    let (pending, done) = (
        occurrence_id(&store, inbox, 1),
        occurrence_id(&store, inbox, 2),
    );
    mark_read(&store, pending);
    mark_read(&store, done);
    flag_intent(&store, pending, "pending");
    flag_intent(&store, done, "done");

    // Another client unread both: the pending intent's flag is held.
    let stats = sweep(
        &store,
        inbox,
        vec![
            SweptFlags {
                uid: 1,
                flags: SyncedFlags::default(),
            },
            SweptFlags {
                uid: 2,
                flags: SyncedFlags::default(),
            },
        ],
    )
    .unwrap();

    assert_eq!(
        stats,
        FlagSweepStats {
            updated: 1,
            unchanged: 1,
            unknown: 0,
            held: 1
        }
    );
    assert!(flags(&store, inbox)[0].1, "the pending intent wins");
    assert!(!flags(&store, inbox)[1].1, "the done intent does not");
}

#[test]
fn a_sweep_of_another_epoch_account_or_mailbox_is_refused() {
    let (_scratch, store) = scratch();
    let (inbox, _) = syncing(&store);
    reconcile(&store, "b", bridge_listing());
    let other_inbox = mailbox_id(&store, "b", "INBOX");

    let refused = |account: &'static str, mailbox: i64, epoch: u32| {
        sb_test_support::block_on(store.write(crate::WritePriority::Sync, move |tx| {
            apply_flag_sweep(
                tx,
                account,
                mailbox,
                epoch,
                &[],
                Timestamp::from_millis(NOW_MS),
            )
        }))
    };

    let epoch = refused("a", inbox, EPOCH + 1);
    assert!(
        matches!(epoch, Err(StoreError::Conflict { .. })),
        "{epoch:?}"
    );
    let account = refused("b", inbox, EPOCH);
    assert!(
        matches!(account, Err(StoreError::NotFound { .. })),
        "{account:?}"
    );
    // A mailbox that never adopted an epoch has nothing to sweep.
    let new = refused("b", other_inbox, EPOCH);
    assert!(matches!(new, Err(StoreError::Conflict { .. })), "{new:?}");
}

#[test]
fn a_sweep_rejects_a_zero_or_repeated_uid_and_an_oversized_batch() {
    let (_scratch, store) = scratch();
    let (inbox, _) = syncing(&store);
    let row = |uid: u32| SweptFlags {
        uid,
        flags: SyncedFlags::default(),
    };

    let zero = sweep(&store, inbox, vec![row(0)]);
    assert!(
        matches!(zero, Err(StoreError::InvalidInput { .. })),
        "{zero:?}"
    );
    let repeated = sweep(&store, inbox, vec![row(1), row(1)]);
    assert!(
        matches!(repeated, Err(StoreError::InvalidInput { .. })),
        "{repeated:?}"
    );
    let oversized = sweep(
        &store,
        inbox,
        (1..=MAX_FLAG_SWEEP_ROWS as u32 + 1).map(row).collect(),
    );
    assert!(
        matches!(oversized, Err(StoreError::InvalidInput { .. })),
        "{oversized:?}"
    );
}

// The inventory and the breaker (spec/04 step 6).

/// One complete inventory of account `a`'s mailbox in its epoch.
fn inventory(store: &Store, mailbox: i64, uids: &[u32]) -> Result<InventoryStats, StoreError> {
    let uids = uids.to_vec();
    sb_test_support::block_on(store.write(crate::WritePriority::Sync, move |tx| {
        record_inventory(
            tx,
            "a",
            mailbox,
            EPOCH,
            &uids,
            Timestamp::from_millis(NOW_MS + 2),
        )
    }))
}

/// `(uid, state)` of a mailbox's occurrences, by UID.
fn states(store: &Store, mailbox: i64) -> Vec<(u32, String)> {
    writing(store, move |tx| {
        let mut statement = tx
            .prepare("SELECT uid, state FROM occurrences WHERE mailbox_id = ?1 ORDER BY uid")
            .unwrap();
        let rows = statement
            .query_map(params![mailbox], |row| {
                Ok((row.get::<_, i64>(0)? as u32, row.get::<_, String>(1)?))
            })
            .unwrap()
            .map(Result::unwrap)
            .collect();
        Ok(rows)
    })
}

/// `(event_id, state)` of account `a`'s breaker events, by id.
fn breaker_events(store: &Store) -> Vec<(String, String)> {
    writing(store, |tx| {
        let mut statement = tx
            .prepare("SELECT event_id, state FROM breaker_events WHERE account_id = 'a' ORDER BY event_id")
            .unwrap();
        let rows = statement
            .query_map([], |row| Ok((row.get(0)?, row.get(1)?)))
            .unwrap()
            .map(Result::unwrap)
            .collect();
        Ok(rows)
    })
}

/// A `done` `move` intent naming one occurrence (spec/02's Payloads).
fn done_move(store: &Store, occurrence: i64) {
    let (target, intent_id) = (
        format!("{{\"v\":1,\"occurrence_ids\":[{occurrence}]}}"),
        format!("move-{occurrence}"),
    );
    writing(store, move |tx| {
        tx.execute(
            "INSERT INTO intents (intent_id, account_id, config_generation, op, target_json,
             args_json, preconditions_json, state, attempts, idempotency_key, origin,
             created_at, updated_at)
             VALUES (?1, 'a', 1, 'move', ?2, '{\"v\":1}', '{\"v\":1}', 'done', 1, ?1, 'user',
             ?3, ?3)",
            params![intent_id, target, NOW_MS],
        )
        .unwrap();
        Ok(())
    });
}

fn resolve(
    store: &Store,
    event_id: &str,
    choice: BreakerResolution,
) -> Result<Classified, StoreError> {
    let event_id = event_id.to_owned();
    sb_test_support::block_on(store.write(crate::WritePriority::User, move |tx| {
        crate::breaker::resolve_account_breaker_event(
            tx,
            &event_id,
            choice,
            Timestamp::from_millis(NOW_MS + 3),
        )
    }))
}

/// More messages than may disappear at once without a question.
const TOO_MANY: u32 = 51;

/// UIDs 1 to `count` in `mailbox`.
fn many_messages(store: &Store, mailbox: i64, count: u32) {
    let headers: Vec<SyncedHeader> = (1..=count)
        .map(|uid| header(uid, Some(&format!("pm-{uid}")), "Mail"))
        .collect();
    commit(store, mailbox, None, count + 1, headers).unwrap();
}

fn three_messages(store: &Store, mailbox: i64) {
    commit(
        store,
        mailbox,
        None,
        4,
        vec![
            header(1, Some("pm-1"), "A"),
            header(2, Some("pm-2"), "B"),
            header(3, Some("pm-3"), "C"),
        ],
    )
    .unwrap();
}

#[test]
fn one_inventory_only_withholds_and_the_second_decides() {
    let (_scratch, store) = scratch();
    let (inbox, _) = syncing(&store);
    three_messages(&store, inbox);

    let first = inventory(&store, inbox, &[1, 3]).unwrap();

    assert_eq!(
        first,
        InventoryStats {
            withheld: 1,
            ..InventoryStats::default()
        }
    );
    assert_eq!(
        states(&store, inbox),
        vec![
            (1, "present".to_owned()),
            (2, "vanish_pending".to_owned()),
            (3, "present".to_owned()),
        ],
        "one observation is not a disappearance"
    );

    // One message is below the threshold, so it applies.
    let second = inventory(&store, inbox, &[1, 3]).unwrap();

    assert_eq!(second.classified, 1);
    assert_eq!(second.opened, 0);
    assert_eq!(
        states(&store, inbox),
        vec![
            (1, "present".to_owned()),
            (2, "vanished".to_owned()),
            (3, "present".to_owned()),
        ]
    );
    assert!(breaker_events(&store).is_empty());
}

#[test]
fn a_mailbox_emptied_of_up_to_50_messages_asks_nothing() {
    for count in [1, TOO_MANY - 1] {
        let (_scratch, store) = scratch();
        let (inbox, _) = syncing(&store);
        many_messages(&store, inbox, count);
        inventory(&store, inbox, &[]).unwrap();

        let second = inventory(&store, inbox, &[]).unwrap();

        assert_eq!(second.opened, 0, "{count} messages");
        assert_eq!(second.classified, count as usize);
        assert!(
            states(&store, inbox)
                .iter()
                .all(|(_, state)| state == "vanished")
        );
        assert!(breaker_events(&store).is_empty());
    }
}

#[test]
fn a_mailbox_emptied_of_more_than_50_messages_opens_an_event_and_holds_them() {
    let (_scratch, store) = scratch();
    let (inbox, _) = syncing(&store);
    many_messages(&store, inbox, TOO_MANY);
    inventory(&store, inbox, &[]).unwrap();

    let second = inventory(&store, inbox, &[]).unwrap();

    assert_eq!(second.opened, 1);
    assert_eq!(second.classified, 0);
    assert!(
        states(&store, inbox)
            .iter()
            .all(|(_, state)| state == "vanish_pending"),
        "the event holds them"
    );
    let events = breaker_events(&store);
    assert_eq!(events.len(), 1);
    assert_eq!(events[0].1, "open");

    // Keep leaves them withheld; Accept applies them.
    resolve(&store, &events[0].0, BreakerResolution::Keep).unwrap();
    assert!(
        states(&store, inbox)
            .iter()
            .all(|(_, state)| state == "vanish_pending")
    );
    let applied = resolve(&store, &events[0].0, BreakerResolution::Accept).unwrap();

    assert_eq!(applied.applied, TOO_MANY as usize);
    assert!(
        states(&store, inbox)
            .iter()
            .all(|(_, state)| state == "vanished")
    );
    assert_eq!(breaker_events(&store)[0].1, "accepted");
}

#[test]
fn only_more_than_50_disappearances_open_an_event_in_a_mailbox_that_keeps_messages() {
    for (gone, opened) in [(TOO_MANY - 1, 0), (TOO_MANY, 1)] {
        let (_scratch, store) = scratch();
        let (inbox, _) = syncing(&store);
        many_messages(&store, inbox, gone + 4);
        let kept: Vec<u32> = (1..=4).collect();
        inventory(&store, inbox, &kept).unwrap();

        let second = inventory(&store, inbox, &kept).unwrap();

        assert_eq!(second.opened, opened, "{gone} gone");
        let state = if opened == 1 {
            "vanish_pending"
        } else {
            "vanished"
        };
        assert_eq!(
            states(&store, inbox)
                .iter()
                .filter(|(_, found)| found == state)
                .count(),
            gone as usize
        );
        assert_eq!(breaker_events(&store).len(), opened);
    }
}

#[test]
fn messages_that_come_back_are_present_again_and_clear_their_event() {
    let (_scratch, store) = scratch();
    let (inbox, _) = syncing(&store);
    many_messages(&store, inbox, TOO_MANY);
    inventory(&store, inbox, &[]).unwrap();
    inventory(&store, inbox, &[]).unwrap();
    assert_eq!(breaker_events(&store)[0].1, "open");

    let listed: Vec<u32> = (1..=TOO_MANY).collect();
    let back = inventory(&store, inbox, &listed).unwrap();

    assert_eq!(back.reappeared, TOO_MANY as usize);
    assert!(
        states(&store, inbox)
            .iter()
            .all(|(_, state)| state == "present")
    );
    assert_eq!(breaker_events(&store)[0].1, "cleared");
}

/// The subjects of the mailbox's list rows, as the message list reads
/// them.
fn listed_subjects(store: &Store, mailbox: i64) -> Vec<String> {
    writing(store, move |tx| {
        let mut statement = tx
            .prepare("SELECT subject FROM d_list_rows WHERE mailbox_id = ?1 ORDER BY subject")
            .unwrap();
        let rows = statement
            .query_map(params![mailbox], |row| row.get(0))
            .unwrap()
            .map(Result::unwrap)
            .collect();
        Ok(rows)
    })
}

/// A message read, filed or deleted in another mail app leaves the
/// message list with the first inventory that misses it, and one that
/// comes back returns to it.
#[test]
fn a_message_gone_from_the_server_leaves_the_list_until_it_returns() {
    let (_scratch, store) = scratch();
    let (inbox, _) = syncing(&store);
    three_messages(&store, inbox);
    assert_eq!(listed_subjects(&store, inbox), ["A", "B", "C"]);
    let before = generation(&store);

    inventory(&store, inbox, &[1, 3]).unwrap();
    assert_eq!(listed_subjects(&store, inbox), ["A", "C"]);
    assert!(generation(&store) > before, "open lists are told");

    inventory(&store, inbox, &[1, 2, 3]).unwrap();
    assert_eq!(listed_subjects(&store, inbox), ["A", "B", "C"]);

    let settled = generation(&store);
    inventory(&store, inbox, &[1, 2, 3]).unwrap();
    assert_eq!(generation(&store), settled, "nothing changed");
}

/// A server that lost sight of a message and lists it again: within one
/// epoch its UID still names it, so it is the same message, with the
/// tags and notes it had.
#[test]
fn a_vanished_message_listed_again_is_the_same_message() {
    let (_scratch, store) = scratch();
    let (inbox, _) = syncing(&store);
    commit(
        &store,
        inbox,
        None,
        3,
        vec![header(1, None, "A"), header(2, None, "B")],
    )
    .unwrap();
    let message = message_id_of(&store, inbox, 2);
    inventory(&store, inbox, &[1]).unwrap();
    inventory(&store, inbox, &[1]).unwrap();
    assert_eq!(states(&store, inbox)[1].1, "vanished");

    let back = inventory(&store, inbox, &[1, 2]).unwrap();

    assert_eq!(back.reappeared, 1);
    assert_eq!(
        states(&store, inbox),
        [(1, "present".to_owned()), (2, "present".to_owned())]
    );
    assert_eq!(message_id_of(&store, inbox, 2), message);
    let known = writing(&store, move |tx| {
        crate::sync::mailbox_cursor(tx, "a", inbox, EPOCH)
    })
    .current_uids;
    assert_eq!(known, [1, 2], "nothing is fetched again");
    assert_eq!(listed_subjects(&store, inbox), ["A", "B"]);
}

#[test]
fn a_done_move_explains_a_disappearance_and_never_counts() {
    let (_scratch, store) = scratch();
    let (inbox, _) = syncing(&store);
    three_messages(&store, inbox);
    done_move(&store, occurrence_id(&store, inbox, 2));
    inventory(&store, inbox, &[1, 3]).unwrap();

    let second = inventory(&store, inbox, &[1, 3]).unwrap();

    assert_eq!(second.classified, 1);
    assert_eq!(second.explained, 1);
    assert_eq!(second.opened, 0);
    assert_eq!(states(&store, inbox)[1].1, "vanished");
}

#[test]
fn a_message_present_in_another_mailbox_applies_as_a_move() {
    let (_scratch, store) = scratch();
    let (inbox, all) = syncing(&store);
    // One logical message in two mailboxes (the Bridge profile's
    // grouping), then it leaves INBOX.
    commit(
        &store,
        inbox,
        None,
        8,
        vec![header(7, Some("pm-7"), "Mail")],
    )
    .unwrap();
    commit(&store, all, None, 10, vec![header(9, Some("pm-7"), "Mail")]).unwrap();
    inventory(&store, inbox, &[]).unwrap();

    let second = inventory(&store, inbox, &[]).unwrap();

    assert_eq!(second.classified, 1);
    assert_eq!(second.opened, 0, "a move is not a disappearance");
    assert_eq!(states(&store, inbox), vec![(7, "vanished".to_owned())]);
    assert_eq!(states(&store, all), vec![(9, "present".to_owned())]);
}

#[test]
fn an_open_event_pauses_the_account_and_an_unknown_event_is_not_found() {
    let (_scratch, store) = scratch();
    let (inbox, all) = syncing(&store);
    many_messages(&store, inbox, TOO_MANY);
    inventory(&store, inbox, &[]).unwrap();
    inventory(&store, inbox, &[]).unwrap();
    let event = breaker_events(&store)[0].0.clone();
    // While INBOX's event is open, All Mail's disappearances are
    // recorded but not decided.
    let others: Vec<SyncedHeader> = (1..=TOO_MANY)
        .map(|uid| header(uid, Some(&format!("other-{uid}")), "Other"))
        .collect();
    commit(&store, all, None, TOO_MANY + 1, others).unwrap();
    inventory(&store, all, &[]).unwrap();
    let paused = inventory(&store, all, &[]).unwrap();
    assert_eq!(paused.classified, 0);
    let withheld = |state: &(u32, String)| state.1 == "vanish_pending";
    assert!(states(&store, all).iter().all(withheld));

    // Resolving INBOX's event lifts the pause: All Mail's own
    // disappearances are then decided, and open an event of their own.
    let applied = resolve(&store, &event, BreakerResolution::Accept).unwrap();
    assert_eq!(applied.applied, TOO_MANY as usize, "the event's own");
    assert_eq!(applied.opened, 1, "the paused mailbox emptied");
    assert!(states(&store, all).iter().all(withheld));
    assert_eq!(breaker_events(&store).len(), 2);

    let unknown = resolve(&store, "imap-a-99", BreakerResolution::Accept);
    assert!(
        matches!(unknown, Err(StoreError::NotFound { .. })),
        "{unknown:?}"
    );
}

#[test]
fn an_inventory_of_another_epoch_is_refused() {
    let (_scratch, store) = scratch();
    let (inbox, _) = syncing(&store);
    let refused = sb_test_support::block_on(store.write(crate::WritePriority::Sync, move |tx| {
        record_inventory(
            tx,
            "a",
            inbox,
            EPOCH + 1,
            &[],
            Timestamp::from_millis(NOW_MS),
        )
    }));
    assert!(
        matches!(refused, Err(StoreError::Conflict { .. })),
        "{refused:?}"
    );
}

// Epoch changes and the identity re-check (spec/04 "Epoch changes" and
// step 7).

/// A header batch in another epoch than the tests' default.
fn commit_in(
    store: &Store,
    mailbox: i64,
    epoch: u32,
    expected: Option<u32>,
    next: u32,
    headers: Vec<SyncedHeader>,
) -> Result<HeaderBatchStats, StoreError> {
    sb_test_support::block_on(store.write(crate::WritePriority::Sync, move |tx| {
        commit_header_batch(
            tx,
            &HeaderBatch {
                account_id: "a",
                mailbox_id: mailbox,
                uidvalidity: epoch,
                expected_uidnext: expected,
                next_uidnext: next,
                caught_up: true,
                headers: &headers,
            },
            Timestamp::from_millis(NOW_MS + 4),
        )
    }))
}

/// EXAMINE reporting `epoch` for a mailbox: the epoch check's answer.
fn examine(store: &Store, mailbox: i64, epoch: u32) -> EpochCheck {
    writing(store, move |tx| check_epoch(tx, "a", mailbox, epoch))
}

fn resolve_epoch(store: &Store, mailbox: i64, epoch: u32) -> EpochChangeStats {
    sb_test_support::block_on(store.write(crate::WritePriority::Sync, move |tx| {
        resolve_epoch_change(tx, "a", mailbox, epoch, Timestamp::from_millis(NOW_MS + 5))
    }))
    .unwrap()
}

fn identity_check(
    store: &Store,
    mailbox: i64,
    rows: Vec<(u32, Option<String>)>,
) -> IdentityCheckStats {
    sb_test_support::block_on(store.write(crate::WritePriority::Sync, move |tx| {
        apply_identity_check(
            tx,
            "a",
            mailbox,
            EPOCH,
            &rows,
            Timestamp::from_millis(NOW_MS + 6),
        )
    }))
    .unwrap()
}

/// `(logical messages, header rows)` of account `a`.
fn message_counts(store: &Store) -> (i64, i64) {
    writing(store, |tx| {
        Ok((
            tx.query_row(
                "SELECT COUNT(*) FROM logical_messages WHERE account_id = 'a'",
                [],
                |row| row.get(0),
            )
            .unwrap(),
            tx.query_row(
                "SELECT COUNT(*) FROM message_headers mh
                 JOIN logical_messages lm ON lm.message_id = mh.message_id
                 WHERE lm.account_id = 'a'",
                [],
                |row| row.get(0),
            )
            .unwrap(),
        ))
    })
}

/// `(state, quarantine_reason)` of the account's intents, by id.
fn intents(store: &Store) -> Vec<(String, String, Option<String>)> {
    writing(store, |tx| {
        let mut statement = tx
            .prepare("SELECT intent_id, state, quarantine_reason FROM intents ORDER BY intent_id")
            .unwrap();
        let rows = statement
            .query_map([], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)))
            .unwrap()
            .map(Result::unwrap)
            .collect();
        Ok(rows)
    })
}

#[test]
fn an_epoch_change_stales_the_old_occurrences_and_quarantines_their_intents() {
    let (_scratch, store) = scratch();
    let (inbox, _) = syncing(&store);
    commit(
        &store,
        inbox,
        None,
        3,
        vec![header(1, Some("pm-1"), "A"), header(2, Some("pm-2"), "B")],
    )
    .unwrap();
    done_move(&store, occurrence_id(&store, inbox, 1));
    // A live intent, planned against the old epoch.
    let pending = occurrence_id(&store, inbox, 2);
    writing(&store, move |tx| {
        tx.execute(
            "INSERT INTO intents (intent_id, account_id, config_generation, op, target_json,
             args_json, preconditions_json, state, attempts, idempotency_key, origin,
             created_at, updated_at)
             VALUES ('pending-move', 'a', 1, 'move', ?1, '{\"v\":1}', '{\"v\":1}', 'pending', 0,
             'pending-move', 'user', ?2, ?2)",
            params![
                format!("{{\"v\":1,\"occurrence_ids\":[{pending}]}}"),
                NOW_MS
            ],
        )
        .unwrap();
        Ok(())
    });

    assert_eq!(examine(&store, inbox, EPOCH + 1), EpochCheck::Changed);
    let stats = resolve_epoch(&store, inbox, EPOCH + 1);

    assert_eq!(
        stats,
        EpochChangeStats {
            stale: 2,
            quarantined: 1
        }
    );
    assert_eq!(
        states(&store, inbox),
        vec![(1, "epoch_stale".to_owned()), (2, "epoch_stale".to_owned())]
    );
    let rows = intents(&store);
    assert_eq!(rows.len(), 2);
    assert!(
        rows.iter().any(|(id, state, reason)| id == "pending-move"
            && state == "quarantined"
            && reason.as_deref() == Some("epoch_change")),
        "{rows:?}"
    );
    assert!(
        rows.iter()
            .any(|(_, state, reason)| state == "done" && reason.is_none()),
        "a done intent is left alone: {rows:?}"
    );
    // The mailbox adopts the new epoch with no checkpoint.
    let cursor = writing(&store, move |tx| mailbox_cursor(tx, "a", inbox, EPOCH + 1));
    assert_eq!(cursor.uidnext, None);
    assert!(cursor.current_uids.is_empty());
}

#[test]
fn a_resync_under_the_new_epoch_groups_onto_the_same_logical_messages() {
    let (_scratch, store) = scratch();
    let (inbox, _) = syncing(&store);
    commit(&store, inbox, None, 3, vec![header(1, Some("pm-1"), "A")]).unwrap();
    assert_eq!(message_counts(&store), (1, 1));
    examine(&store, inbox, EPOCH + 1);
    resolve_epoch(&store, inbox, EPOCH + 1);

    // The same provider message at a new UID under the new epoch.
    let stats = commit_in(
        &store,
        inbox,
        EPOCH + 1,
        None,
        5,
        vec![header(4, Some("pm-1"), "A")],
    )
    .unwrap();

    assert_eq!(stats.new_messages, 0, "the logical message is the same");
    assert_eq!(message_counts(&store), (1, 1));
    assert_eq!(
        states(&store, inbox),
        vec![(1, "epoch_stale".to_owned()), (4, "present".to_owned())]
    );
}

#[test]
fn a_uid_reused_below_the_checkpoint_is_superseded_and_its_intents_quarantined() {
    let (_scratch, store) = scratch();
    let (inbox, _) = syncing(&store);
    commit(
        &store,
        inbox,
        None,
        3,
        vec![header(1, Some("pm-1"), "A"), header(2, Some("pm-2"), "B")],
    )
    .unwrap();
    let target = occurrence_id(&store, inbox, 1);
    writing(&store, move |tx| {
        tx.execute(
            "INSERT INTO intents (intent_id, account_id, config_generation, op, target_json,
             args_json, preconditions_json, state, attempts, idempotency_key, origin,
             created_at, updated_at)
             VALUES ('pending-move', 'a', 1, 'move', ?1, '{\"v\":1}', '{\"v\":1}', 'pending', 0,
             'pending-move', 'user', ?2, ?2)",
            params![format!("{{\"v\":1,\"occurrence_ids\":[{target}]}}"), NOW_MS],
        )
        .unwrap();
        Ok(())
    });

    // The same id at UID 1: nothing changes.
    let same = identity_check(&store, inbox, vec![(1, Some("pm-1".to_owned()))]);
    assert_eq!(same, IdentityCheckStats::default());

    // Another provider message at UID 1: the old binding is superseded.
    let reused = identity_check(&store, inbox, vec![(1, Some("pm-9".to_owned()))]);

    assert_eq!(
        reused,
        IdentityCheckStats {
            mismatched: 1,
            superseded: 1,
            quarantined: 1
        }
    );
    assert_eq!(states(&store, inbox)[0].1, "superseded");
    assert_eq!(
        intents(&store),
        vec![(
            "pending-move".to_owned(),
            "quarantined".to_owned(),
            Some("ambiguous_match".to_owned())
        )]
    );
}

#[test]
fn an_epoch_change_on_more_than_one_mailbox_opens_one_event() {
    let (_scratch, store) = scratch();
    let (inbox, all) = syncing(&store);

    let one = sb_test_support::block_on(store.write(crate::WritePriority::Sync, move |tx| {
        open_epoch_change_event(tx, "a", &[inbox], Timestamp::from_millis(NOW_MS))
    }))
    .unwrap();
    assert_eq!(one, None, "one mailbox opens no event");

    let two = sb_test_support::block_on(store.write(crate::WritePriority::Sync, move |tx| {
        open_epoch_change_event(tx, "a", &[inbox, all], Timestamp::from_millis(NOW_MS))
    }))
    .unwrap();

    assert!(two.is_some());
    let kinds: Vec<String> = writing(&store, |tx| {
        let mut statement = tx
            .prepare("SELECT kind FROM breaker_events WHERE account_id = 'a'")
            .unwrap();
        let rows = statement
            .query_map([], |row| row.get(0))
            .unwrap()
            .map(Result::unwrap)
            .collect();
        Ok(rows)
    });
    assert_eq!(kinds, vec!["epoch_change".to_owned()]);
}

// Body acquisition and coverage (spec/04 "Sync loop" step 4 and
// "Coverage").

/// A committed body for the message at `message_id`, fetched from the
/// locator `source_ref`.
fn commit_body(
    store: &Store,
    message_id: i64,
    source_ref: &str,
    bytes: &[u8],
) -> Result<ImapBodyCommit, StoreError> {
    let object = store.objects().publish(bytes).unwrap();
    let body = ImapBody {
        account_id: "a".to_owned(),
        message_id,
        object,
        source_ref: source_ref.to_owned(),
        raw_header: b"Subject: A\r\nX-Pm-Internal-Id: pm-1\r\n".to_vec(),
        columns: HeaderColumns {
            subject: Some("A".to_owned()),
            ..HeaderColumns::default()
        },
        summary: crate::imports::ImportSummary::default(),
    };
    sb_test_support::block_on(store.write(crate::WritePriority::Sync, move |tx| {
        commit_imap_body(tx, &body, Timestamp::from_millis(NOW_MS + 7))
    }))
}

fn pending(store: &Store, first: &[i64], limit: usize) -> Vec<PendingImapBody> {
    let first = first.to_vec();
    writing(store, move |tx| pending_imap_bodies(tx, "a", &first, limit))
}

fn message_id_of(store: &Store, mailbox: i64, uid: u32) -> i64 {
    writing(store, move |tx| {
        Ok(tx
            .query_row(
                "SELECT message_id FROM occurrences WHERE mailbox_id = ?1 AND uid = ?2",
                params![mailbox, i64::from(uid)],
                |row| row.get(0),
            )
            .unwrap())
    })
}

#[test]
fn the_queue_orders_opened_messages_first_then_the_newest() {
    let (_scratch, store) = scratch();
    let (inbox, _) = syncing(&store);
    commit(
        &store,
        inbox,
        None,
        4,
        vec![
            header(1, Some("pm-1"), "Old"),
            header(2, Some("pm-2"), "Middle"),
            header(3, Some("pm-3"), "New"),
        ],
    )
    .unwrap();
    let opened = message_id_of(&store, inbox, 1);

    let queue = pending(&store, &[opened], 10);

    assert_eq!(queue.len(), 3);
    assert_eq!(queue[0].message_id, opened, "the opened message leads");
    // The rest are newest first: the test headers' internal dates fall
    // as their UIDs rise, so UID 2 is newer than UID 3.
    assert_eq!(
        queue[1..].iter().map(|body| body.uid).collect::<Vec<u32>>(),
        vec![2, 3]
    );
    assert_eq!(queue[0].uid, 1);
    assert_eq!(queue[0].remote_name, "INBOX");
    assert_eq!(queue[0].provider_key.as_deref(), Some("pm-1"));
}

#[test]
fn a_committed_body_links_its_message_and_a_replay_changes_nothing() {
    let (_scratch, store) = scratch();
    let (inbox, _) = syncing(&store);
    commit(&store, inbox, None, 2, vec![header(1, Some("pm-1"), "A")]).unwrap();
    let message_id = message_id_of(&store, inbox, 1);

    let committed = commit_body(&store, message_id, "1/7/1", b"body bytes").unwrap();

    assert_eq!(committed.message_id, message_id);
    assert!(committed.new_object);
    assert!(pending(&store, &[], 10).is_empty(), "the queue drops it");
    let linked: Option<i64> = writing(&store, move |tx| {
        Ok(tx
            .query_row(
                "SELECT acquisition_id FROM logical_messages WHERE message_id = ?1",
                params![message_id],
                |row| row.get(0),
            )
            .unwrap())
    });
    assert_eq!(linked, Some(committed.acquisition_id));

    // The same source with the same bytes replays; other bytes conflict.
    let replay = commit_body(&store, message_id, "1/7/1", b"body bytes").unwrap();
    assert_eq!(replay.acquisition_id, committed.acquisition_id);
    assert!(!replay.new_object);
    let other = commit_body(&store, message_id, "1/7/1", b"other bytes");
    assert!(
        matches!(other, Err(StoreError::Conflict { .. })),
        "{other:?}"
    );
}

#[test]
fn coverage_counts_bodies_and_header_completeness() {
    let (_scratch, store) = scratch();
    let (inbox, _) = syncing(&store);
    commit(
        &store,
        inbox,
        None,
        3,
        vec![header(1, Some("pm-1"), "A"), header(2, Some("pm-2"), "B")],
    )
    .unwrap();
    // Before any complete inventory, headers are not known complete.
    let before = writing(&store, |tx| imap_coverage(tx, "a"));
    assert!(!before.mailboxes[0].headers_complete);
    assert_eq!((before.messages, before.with_bodies), (2, 0));

    // A complete inventory that lists both UIDs: headers complete.
    inventory(&store, inbox, &[1, 2]).unwrap();
    commit_body(&store, message_id_of(&store, inbox, 1), "1/7/1", b"one").unwrap();

    let after = writing(&store, |tx| imap_coverage(tx, "a"));

    assert!(after.mailboxes[0].headers_complete);
    assert_eq!(after.mailboxes[0].messages, 2);
    assert_eq!(after.mailboxes[0].with_bodies, 1);
    assert_eq!((after.messages, after.with_bodies), (2, 1));
}

#[test]
fn a_planned_imap_flag_intent_is_claimed_once() {
    let (_scratch, store) = scratch();
    let (inbox, _) = syncing(&store);
    commit(&store, inbox, None, 2, vec![header(1, Some("pm-1"), "A")]).unwrap();
    let occurrence = occurrence_id(&store, inbox, 1);
    let mut ids = vec!["intent-1".to_owned()].into_iter();
    let planned = writing(&store, move |tx| {
        plan_imap_flag_intents(
            tx,
            "a",
            &[occurrence],
            FlagChange {
                flag: IntentFlag::Seen,
                set: true,
            },
            IntentOrigin::User,
            NOW_MS,
            &mut || ids.next().expect("one id"),
        )
    });
    assert_eq!(planned.len(), 1);

    let claimed = writing(&store, |tx| claim_next_imap_intent(tx, "a", NOW_MS))
        .expect("the intent is claimable");

    assert_eq!(claimed.intent_id, "intent-1");
    assert_eq!(
        claimed.action,
        ImapIntentAction::Flags(FlagChange {
            flag: IntentFlag::Seen,
            set: true
        })
    );
    assert!(
        writing(&store, |tx| claim_next_imap_intent(tx, "a", NOW_MS)).is_none(),
        "an in-flight intent is not claimed again"
    );
    // The local effect stands.
    assert!(flags(&store, inbox)[0].1);
}

// Filing (spec/04 "Intents and the mutation matrix": Generic IMAP
// policy).

fn plan_filing(
    store: &Store,
    occurrences: Vec<i64>,
    destination: Option<i64>,
    op: ImapFilingOp,
) -> Result<Vec<String>, StoreError> {
    let mut ids = (0..occurrences.len())
        .map(|index| format!("filing-{index}"))
        .collect::<VecDeque<String>>();
    sb_test_support::block_on(store.write(crate::WritePriority::User, move |tx| {
        plan_imap_filing(
            tx,
            "a",
            &occurrences,
            destination,
            op,
            IntentOrigin::User,
            NOW_MS,
            &mut || ids.pop_front().expect("one id per occurrence"),
        )
    }))
}

#[test]
fn filing_refuses_a_virtual_destination_and_a_same_folder_move() {
    let (_scratch, store) = scratch();
    let (inbox, all) = syncing(&store);
    commit(&store, inbox, None, 2, vec![header(1, Some("pm-1"), "A")]).unwrap();
    commit(&store, all, None, 10, vec![header(9, Some("pm-1"), "A")]).unwrap();
    let inbox_occurrence = occurrence_id(&store, inbox, 1);

    // All Mail is a view, not a folder a message can be filed into.
    let virtual_destination = plan_filing(
        &store,
        vec![inbox_occurrence],
        Some(all),
        ImapFilingOp::Move,
    );
    assert!(
        matches!(virtual_destination, Err(StoreError::InvalidInput { .. })),
        "{virtual_destination:?}"
    );
    // Already there.
    let same = plan_filing(
        &store,
        vec![inbox_occurrence],
        Some(inbox),
        ImapFilingOp::Move,
    );
    assert!(
        matches!(same, Err(StoreError::InvalidInput { .. })),
        "{same:?}"
    );
    // No Trash role in this listing.
    let trash = plan_filing(
        &store,
        vec![inbox_occurrence],
        None,
        ImapFilingOp::DeleteToTrash,
    );
    assert!(
        matches!(trash, Err(StoreError::InvalidInput { .. })),
        "{trash:?}"
    );
}

#[test]
fn a_move_from_a_view_resolves_to_the_folder_occurrence() {
    let (_scratch, store) = scratch();
    let (inbox, all) = syncing(&store);
    let archive = mailbox_id(&store, "a", "Sent");
    commit(&store, inbox, None, 2, vec![header(1, Some("pm-1"), "A")]).unwrap();
    commit(&store, all, None, 10, vec![header(9, Some("pm-1"), "A")]).unwrap();
    let view = occurrence_id(&store, all, 9);

    // The user acts in All Mail; the intent files INBOX's occurrence.
    let planned = plan_filing(&store, vec![view], Some(archive), ImapFilingOp::Move).unwrap();

    assert_eq!(planned.len(), 1);
    let claimed = writing(&store, |tx| claim_next_imap_intent(tx, "a", NOW_MS))
        .expect("the move is claimable");
    assert_eq!(
        claimed.action,
        ImapIntentAction::Move {
            source: inbox,
            destination: archive
        }
    );
    assert_eq!(claimed.occurrence_id, occurrence_id(&store, inbox, 1));
}

// Generic IMAP account setup (plan M2.18).

#[test]
fn a_generic_account_keeps_its_host_and_no_pin_or_secret() {
    let (_scratch, store) = scratch();
    let new = crate::accounts::NewImapAccount {
        account_id: "g".to_owned(),
        display_name: "Work".to_owned(),
        host: "imap.example.org".to_owned(),
        port: 993,
        security: EndpointSecurity::Tls,
        username: "owner@example.org".to_owned(),
        credential_ref: "account/g/imap-password".to_owned(),
        capabilities_json: "{}".to_owned(),
        identities: vec![crate::accounts::NewIdentity {
            identity_id: "identity-g".to_owned(),
            email: "owner@example.org".to_owned(),
            display_name: "Owner".to_owned(),
            is_default: true,
            sendable: IdentitySendable::Provisional,
        }],
    };
    writing(&store, move |tx| {
        crate::accounts::insert_imap_account(tx, &new, Timestamp::from_millis(NOW_MS))
    });

    let row: (String, String, Option<String>, String) = writing(&store, |tx| {
        Ok(tx
            .query_row(
                "SELECT a.provider, e.imap_host, e.trusted_cert_sha256, e.credential_ref
                 FROM accounts a JOIN imap_endpoints e USING(account_id)
                 WHERE a.account_id = 'g'",
                [],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
            )
            .unwrap())
    });
    assert_eq!(row.0, "generic_imap");
    assert_eq!(row.1, "imap.example.org");
    assert_eq!(row.2, None, "the platform verifier needs no pin");
    assert_eq!(
        row.3, "account/g/imap-password",
        "a reference, never the secret"
    );
    // No column anywhere holds a password.
    let secret_columns: i64 = writing(&store, |tx| {
        Ok(tx
            .query_row(
                "SELECT COUNT(*) FROM imap_endpoints WHERE credential_ref LIKE '%password%'
                 AND length(credential_ref) > 64",
                [],
                |row| row.get(0),
            )
            .unwrap())
    });
    assert_eq!(secret_columns, 0);
}

// Undo (spec/04-sync-imap "Intents and the mutation matrix", Undo).

/// Account `a` listed with INBOX and an Archive folder, both on `EPOCH`.
fn filing_account(store: &Store) -> (i64, i64) {
    reconcile(
        store,
        "a",
        vec![
            mailbox("INBOX", MailboxKind::Folder, Some(MailboxRole::Inbox)),
            mailbox("Archive", MailboxKind::Folder, None),
        ],
    );
    let inbox = mailbox_id(store, "a", "INBOX");
    let archive = mailbox_id(store, "a", "Archive");
    for mailbox in [inbox, archive] {
        writing(store, move |tx| check_epoch(tx, "a", mailbox, EPOCH));
    }
    (inbox, archive)
}

fn set_occurrence_state(store: &Store, occurrence: i64, state: &str) {
    let state = state.to_owned();
    writing(store, move |tx| {
        tx.execute(
            "UPDATE occurrences SET state = ?2 WHERE occurrence_id = ?1",
            params![occurrence, state],
        )
        .map_err(|e| classify(e, "set a test occurrence's state"))?;
        Ok(())
    })
}

fn set_intent_state(store: &Store, intent_id: &str, state: &str) {
    let (intent_id, state) = (intent_id.to_owned(), state.to_owned());
    writing(store, move |tx| {
        tx.execute(
            "UPDATE intents SET state = ?2 WHERE intent_id = ?1",
            params![intent_id, state],
        )
        .map_err(|e| classify(e, "set a test intent's state"))?;
        Ok(())
    })
}

/// `(op, target_json, args_json, origin, state)` of one intent.
fn intent(store: &Store, intent_id: &str) -> (String, String, String, String, String) {
    let intent_id = intent_id.to_owned();
    writing(store, move |tx| {
        Ok(tx
            .query_row(
                "SELECT op, target_json, args_json, origin, state FROM intents
                 WHERE intent_id = ?1",
                params![intent_id],
                |row| {
                    Ok((
                        row.get(0)?,
                        row.get(1)?,
                        row.get(2)?,
                        row.get(3)?,
                        row.get(4)?,
                    ))
                },
            )
            .unwrap())
    })
}

fn plan_undo(store: &Store, intent_id: &str) -> Result<Option<Vec<String>>, StoreError> {
    let intent_id = intent_id.to_owned();
    let mut ids = VecDeque::from([format!("undo-{intent_id}")]);
    sb_test_support::block_on(store.write(crate::WritePriority::User, move |tx| {
        plan_imap_move_undo(tx, "a", &intent_id, NOW_MS, &mut || {
            ids.pop_front().expect("one id per undo")
        })
    }))
}

/// Record the evidence the account worker writes once COPYUID proves
/// a filing intent's copy: `destination_uid` at `EPOCH`.
fn set_copy_receipt(store: &Store, intent_id: &str, destination_uid: u32) {
    let intent_id = intent_id.to_owned();
    let evidence = serde_json::json!({
        "v": 1,
        "copied": { "uid_validity": EPOCH, "destination_uid": destination_uid },
        "flagged": false,
        "expunged": false,
    })
    .to_string();
    writing(store, move |tx| {
        tx.execute(
            "UPDATE intents SET evidence_json = ?2 WHERE intent_id = ?1",
            params![intent_id, evidence],
        )
        .map_err(|e| classify(e, "record a test copy receipt"))?;
        Ok(())
    })
}

/// A message filed from INBOX into Archive and finished there, as a
/// generic IMAP server and the next sync leave it: the server answered
/// COPYUID with UID 5, the sync found UID 5 in Archive with no
/// provider key, so under a new logical message, the source occurrence
/// is gone, and the intent is `done`. Answers `(source occurrence,
/// destination occurrence)`.
fn filed_move(store: &Store) -> (i64, i64) {
    let (inbox, archive) = filing_account(store);
    commit(store, inbox, None, 2, vec![header(1, None, "A")]).unwrap();
    let source = occurrence_id(store, inbox, 1);
    plan_filing(store, vec![source], Some(archive), ImapFilingOp::Move).unwrap();
    set_copy_receipt(store, "filing-0", 5);
    commit(store, archive, None, 6, vec![header(5, None, "A")]).unwrap();
    set_occurrence_state(store, source, "vanished");
    set_intent_state(store, "filing-0", "done");
    (source, occurrence_id(store, archive, 5))
}

fn assert_conflict(refused: &Result<Option<Vec<String>>, StoreError>, words: &str) {
    assert!(
        matches!(refused, Err(StoreError::Conflict { detail }) if detail.contains(words)),
        "expected a conflict naming {words:?}: {refused:?}"
    );
}

#[test]
fn imap_move_undo_plans_the_inverse_from_the_destination() {
    let (_scratch, store) = scratch();
    let (inbox, archive) = filing_account(&store);
    let (_source, destination_occurrence) = filed_move(&store);

    let planned = plan_undo(&store, "filing-0")
        .unwrap()
        .expect("an IMAP move intent");
    assert_eq!(planned, vec!["undo-filing-0".to_owned()]);

    let (op, target, args, origin, state) = intent(&store, "undo-filing-0");
    assert_eq!(op, "move");
    assert_eq!(origin, "undo");
    assert_eq!(state, "pending");
    assert_eq!(
        target,
        format!("{{\"v\":1,\"occurrence_ids\":[{destination_occurrence}]}}"),
        "the inverse targets where the message is now"
    );
    let args: serde_json::Value = serde_json::from_str(&args).unwrap();
    assert_eq!(args["source_mailbox_id"], archive);
    assert_eq!(args["destination_mailbox_id"], inbox);
}

#[test]
fn imap_move_undo_refuses_when_the_message_moved_on() {
    let (_scratch, store) = scratch();
    let (_source, destination_occurrence) = filed_move(&store);
    // Another client moved it out of the destination.
    set_occurrence_state(&store, destination_occurrence, "vanished");

    let refused = plan_undo(&store, "filing-0");
    assert!(
        matches!(&refused, Err(StoreError::Conflict { detail }) if detail == MOVED_ELSEWHERE),
        "{refused:?}"
    );
}

#[test]
fn imap_move_undo_refuses_before_the_destination_is_seen() {
    let (_scratch, store) = scratch();
    let (inbox, archive) = filing_account(&store);
    commit(&store, inbox, None, 2, vec![header(1, None, "A")]).unwrap();
    let source = occurrence_id(&store, inbox, 1);
    plan_filing(&store, vec![source], Some(archive), ImapFilingOp::Move).unwrap();
    set_copy_receipt(&store, "filing-0", 5);
    set_intent_state(&store, "filing-0", "done");

    assert_conflict(
        &plan_undo(&store, "filing-0"),
        "not been seen in its destination",
    );
}

/// The undo moves back the copy this move made, named by its receipt,
/// not another copy of the same message already in the destination.
#[test]
fn imap_move_undo_targets_the_copy_the_move_made() {
    let (_scratch, store) = scratch();
    let (inbox, archive) = filing_account(&store);
    // Bridge-style keys group both copies under one logical message.
    commit(&store, archive, None, 4, vec![header(3, Some("pm-1"), "A")]).unwrap();
    commit(&store, inbox, None, 2, vec![header(1, Some("pm-1"), "A")]).unwrap();
    let source = occurrence_id(&store, inbox, 1);
    plan_filing(&store, vec![source], Some(archive), ImapFilingOp::Move).unwrap();
    set_copy_receipt(&store, "filing-0", 5);
    commit(
        &store,
        archive,
        Some(4),
        6,
        vec![header(5, Some("pm-1"), "A")],
    )
    .unwrap();
    set_intent_state(&store, "filing-0", "done");

    plan_undo(&store, "filing-0").unwrap().unwrap();
    let moved = occurrence_id(&store, archive, 5);
    assert_eq!(
        intent(&store, "undo-filing-0").1,
        format!("{{\"v\":1,\"occurrence_ids\":[{moved}]}}"),
        "the copy UID 5, not the copy already there at UID 3"
    );
}

/// Two copies of one message filed together get one inverse each, and
/// each moves back its own copy.
#[test]
fn imap_move_undo_moves_each_copy_back() {
    let (_scratch, store) = scratch();
    let (inbox, archive) = filing_account(&store);
    commit(
        &store,
        inbox,
        None,
        3,
        vec![header(1, Some("pm-1"), "A"), header(2, Some("pm-1"), "A")],
    )
    .unwrap();
    let sources = vec![
        occurrence_id(&store, inbox, 1),
        occurrence_id(&store, inbox, 2),
    ];
    let filed = plan_filing(&store, sources, Some(archive), ImapFilingOp::Move).unwrap();
    assert_eq!(filed, vec!["filing-0".to_owned(), "filing-1".to_owned()]);
    set_copy_receipt(&store, "filing-0", 5);
    set_copy_receipt(&store, "filing-1", 6);
    commit(
        &store,
        archive,
        None,
        7,
        vec![header(5, Some("pm-1"), "A"), header(6, Some("pm-1"), "A")],
    )
    .unwrap();
    for id in &filed {
        set_intent_state(&store, id, "done");
        plan_undo(&store, id).unwrap().unwrap();
    }

    let targets = [
        intent(&store, "undo-filing-0").1,
        intent(&store, "undo-filing-1").1,
    ];
    let expected = [5, 6].map(|uid| {
        format!(
            "{{\"v\":1,\"occurrence_ids\":[{}]}}",
            occurrence_id(&store, archive, uid)
        )
    });
    assert_eq!(targets, expected);
}

#[test]
fn imap_move_undo_refuses_a_move_with_no_receipt_or_a_renumbered_destination() {
    let (_scratch, store) = scratch();
    let (_inbox, archive) = filing_account(&store);
    let (_source, _destination) = filed_move(&store);

    writing(&store, move |tx| {
        tx.execute(
            "UPDATE mailboxes SET uidvalidity = ?2 WHERE mailbox_id = ?1",
            params![archive, EPOCH + 1],
        )
        .map_err(|e| classify(e, "renumber the test destination"))?;
        Ok(())
    });
    assert_conflict(&plan_undo(&store, "filing-0"), "renumbered");

    writing(&store, |tx| {
        tx.execute(
            "UPDATE intents SET evidence_json = NULL WHERE intent_id = 'filing-0'",
            [],
        )
        .map_err(|e| classify(e, "drop the test receipt"))?;
        Ok(())
    });
    assert_conflict(&plan_undo(&store, "filing-0"), "nothing records");
}

/// The folder the message left has to still be one a message can be
/// filed back into.
#[test]
fn imap_move_undo_refuses_when_the_source_is_no_longer_a_folder() {
    let (_scratch, store) = scratch();
    let (inbox, _archive) = filing_account(&store);
    let (_source, _destination) = filed_move(&store);

    writing(&store, move |tx| {
        tx.execute(
            "UPDATE mailboxes SET kind = 'label' WHERE mailbox_id = ?1",
            params![inbox],
        )
        .map_err(|e| classify(e, "relabel the test source"))?;
        Ok(())
    });
    assert_conflict(&plan_undo(&store, "filing-0"), "no longer a folder");

    writing(&store, move |tx| {
        tx.execute(
            "UPDATE mailboxes SET kind = 'folder', sync_state = 'gone' WHERE mailbox_id = ?1",
            params![inbox],
        )
        .map_err(|e| classify(e, "remove the test source"))?;
        Ok(())
    });
    assert_conflict(&plan_undo(&store, "filing-0"), "no longer a folder");
    assert!(
        reading(&store, |tx| {
            tx.query_row(
                "SELECT count(*) FROM intents WHERE origin = 'undo'",
                [],
                |row| row.get::<_, i64>(0),
            )
            .map_err(|e| classify(e, "count undo intents"))
        }) == 0,
        "a refused undo plans nothing"
    );
}

/// `delete_to_trash` is a move into Trash; its undo moves the message
/// back out.
#[test]
fn imap_move_undo_takes_a_message_back_out_of_trash() {
    let (_scratch, store) = scratch();
    reconcile(
        &store,
        "a",
        vec![
            mailbox("INBOX", MailboxKind::Folder, Some(MailboxRole::Inbox)),
            mailbox("Trash", MailboxKind::Folder, Some(MailboxRole::Trash)),
        ],
    );
    let inbox = mailbox_id(&store, "a", "INBOX");
    let trash = mailbox_id(&store, "a", "Trash");
    for mailbox in [inbox, trash] {
        writing(&store, move |tx| check_epoch(tx, "a", mailbox, EPOCH));
    }
    commit(&store, inbox, None, 2, vec![header(1, None, "A")]).unwrap();
    let source = occurrence_id(&store, inbox, 1);
    plan_filing(&store, vec![source], None, ImapFilingOp::DeleteToTrash).unwrap();
    set_copy_receipt(&store, "filing-0", 9);
    commit(&store, trash, None, 10, vec![header(9, None, "A")]).unwrap();
    set_intent_state(&store, "filing-0", "done");

    plan_undo(&store, "filing-0").unwrap().unwrap();
    let (op, target, args, origin, _) = intent(&store, "undo-filing-0");
    assert_eq!((op.as_str(), origin.as_str()), ("move", "undo"));
    assert_eq!(
        target,
        format!(
            "{{\"v\":1,\"occurrence_ids\":[{}]}}",
            occurrence_id(&store, trash, 9)
        )
    );
    let args: serde_json::Value = serde_json::from_str(&args).unwrap();
    assert_eq!(args["source_mailbox_id"], trash);
    assert_eq!(args["destination_mailbox_id"], inbox);
}

#[test]
fn imap_move_undo_refuses_a_move_that_has_not_finished() {
    let (_scratch, store) = scratch();
    let (_source, _destination) = filed_move(&store);
    for state in ["in_flight", "parked", "quarantined"] {
        set_intent_state(&store, "filing-0", state);
        let refused = plan_undo(&store, "filing-0");
        assert!(
            matches!(&refused, Err(StoreError::Conflict { detail }) if detail.contains("not finished")),
            "{state}: {refused:?}"
        );
    }

    // A pending move that already proved a phase on the server is part
    // way through: cancelling it could strand the copy.
    set_intent_state(&store, "filing-0", "pending");
    writing(&store, |tx| {
        tx.execute(
            "UPDATE intents SET evidence_json = '{\"copied\":1}' WHERE intent_id = 'filing-0'",
            [],
        )
        .map_err(|e| classify(e, "record test evidence"))?;
        Ok(())
    });
    let refused = plan_undo(&store, "filing-0");
    assert!(
        matches!(&refused, Err(StoreError::Conflict { detail }) if detail.contains("not finished")),
        "{refused:?}"
    );
    assert_eq!(intent(&store, "filing-0").4, "pending");

    // The worker marks the command sent before it goes out. A move the
    // server may have run but answered without a receipt returns to
    // pending with only that mark, and is not cancelled either.
    writing(&store, |tx| {
        tx.execute(
            "UPDATE intents SET evidence_json = '{\"v\":1,\"sent\":true}'
             WHERE intent_id = 'filing-0'",
            [],
        )
        .map_err(|e| classify(e, "record test evidence"))?;
        Ok(())
    });
    assert_conflict(&plan_undo(&store, "filing-0"), "not finished");
    assert_eq!(intent(&store, "filing-0").4, "pending");
}

/// Undoing the same move again, under another idempotency key, plans
/// no second inverse while the first one stands.
#[test]
fn imap_move_undo_refuses_a_second_undo_of_the_same_move() {
    let (_scratch, store) = scratch();
    let (_source, _destination) = filed_move(&store);
    plan_undo(&store, "filing-0").unwrap().unwrap();

    for state in ["pending", "in_flight", "parked", "done"] {
        set_intent_state(&store, "undo-filing-0", state);
        assert_conflict(&plan_undo(&store, "filing-0"), "already undone");
    }

    // An inverse that could not run, and was dismissed, leaves the
    // move undoable again.
    set_intent_state(&store, "undo-filing-0", "cancelled");
    let mut ids = VecDeque::from(["undo-again".to_owned()]);
    let again = writing(&store, move |tx| {
        plan_imap_move_undo(tx, "a", "filing-0", NOW_MS, &mut || {
            ids.pop_front().unwrap()
        })
    });
    assert_eq!(again, Some(vec!["undo-again".to_owned()]));
}

#[test]
fn imap_move_undo_cancels_a_move_not_yet_started() {
    let (_scratch, store) = scratch();
    let (inbox, archive) = filing_account(&store);
    commit(&store, inbox, None, 2, vec![header(1, Some("pm-1"), "A")]).unwrap();
    let source = occurrence_id(&store, inbox, 1);
    plan_filing(&store, vec![source], Some(archive), ImapFilingOp::Move).unwrap();

    assert_eq!(plan_undo(&store, "filing-0").unwrap(), Some(Vec::new()));
    assert_eq!(intent(&store, "filing-0").4, "cancelled");
    let live: i64 = reading(&store, |tx| {
        tx.query_row(
            "SELECT count(*) FROM intents WHERE state != 'cancelled'",
            [],
            |row| row.get(0),
        )
        .map_err(|e| classify(e, "count live intents"))
    });
    assert_eq!(live, 0, "cancelling plans no inverse");
}

/// The Activity window's Cancel (spec/07 `cancel_intents`) ends a
/// generic IMAP move, copy or delete_to_trash in each cancellable
/// state: pending, parked and quarantined. A generic IMAP filing intent
/// applies no local effect (spec/02), so there is nothing to revert and
/// the message stays where the last sync saw it.
#[test]
fn cancel_ends_imap_filing_intents_without_a_local_revert() {
    let (_scratch, store) = scratch();
    reconcile(
        &store,
        "a",
        vec![
            mailbox("INBOX", MailboxKind::Folder, Some(MailboxRole::Inbox)),
            mailbox("Archive", MailboxKind::Folder, None),
            mailbox("Trash", MailboxKind::Folder, Some(MailboxRole::Trash)),
        ],
    );
    let inbox = mailbox_id(&store, "a", "INBOX");
    let archive = mailbox_id(&store, "a", "Archive");
    let trash = mailbox_id(&store, "a", "Trash");
    for mailbox in [inbox, archive, trash] {
        writing(&store, move |tx| check_epoch(tx, "a", mailbox, EPOCH));
    }
    commit(
        &store,
        inbox,
        None,
        4,
        vec![
            header(1, Some("pm-1"), "A"),
            header(2, Some("pm-2"), "B"),
            header(3, Some("pm-3"), "C"),
        ],
    )
    .unwrap();
    let first = occurrence_id(&store, inbox, 1);
    let second = occurrence_id(&store, inbox, 2);
    let third = occurrence_id(&store, inbox, 3);
    plan_filing(
        &store,
        vec![first, second],
        Some(archive),
        ImapFilingOp::Move,
    )
    .unwrap();
    set_intent_state(&store, "filing-0", "parked");
    set_intent_state(&store, "filing-1", "quarantined");
    let copy = sb_test_support::block_on(store.write(crate::WritePriority::User, move |tx| {
        plan_imap_filing(
            tx,
            "a",
            &[first],
            Some(archive),
            ImapFilingOp::Copy,
            IntentOrigin::User,
            NOW_MS,
            &mut || "filing-copy".to_owned(),
        )
    }))
    .unwrap();
    assert_eq!(copy, vec!["filing-copy".to_owned()]);
    let trashed = sb_test_support::block_on(store.write(crate::WritePriority::User, move |tx| {
        plan_imap_filing(
            tx,
            "a",
            &[third],
            None,
            ImapFilingOp::DeleteToTrash,
            IntentOrigin::User,
            NOW_MS,
            &mut || "filing-trash".to_owned(),
        )
    }))
    .unwrap();
    assert_eq!(trashed, vec!["filing-trash".to_owned()]);

    let ids = vec![
        "filing-0".to_owned(),
        "filing-1".to_owned(),
        "filing-copy".to_owned(),
        "filing-trash".to_owned(),
    ];
    writing(&store, move |tx| {
        crate::intents::cancel_intents(tx, &ids, NOW_MS + 1)
    });

    for id in ["filing-0", "filing-1", "filing-copy", "filing-trash"] {
        assert_eq!(intent(&store, id).4, "cancelled", "{id}");
    }
    let present: Vec<(i64, String)> = occurrences(&store, inbox)
        .into_iter()
        .map(|(uid, state, _)| (uid, state))
        .collect();
    assert_eq!(
        present,
        vec![
            (1, "present".to_owned()),
            (2, "present".to_owned()),
            (3, "present".to_owned())
        ]
    );
    assert!(occurrences(&store, archive).is_empty());
    assert!(occurrences(&store, trash).is_empty());
}

/// The Activity window reads parked and quarantined intents through
/// `intents` (spec/07). A generic IMAP move or copy stores its source
/// and destination mailboxes (spec/02), and the page reads it as a move
/// to the destination instead of failing the whole page as `Corrupt`,
/// which left a stuck IMAP move with no Cancel to reach.
#[test]
fn the_intent_page_reads_imap_filing_intents() {
    let (_scratch, store) = scratch();
    let (inbox, archive) = filing_account(&store);
    commit(
        &store,
        inbox,
        None,
        3,
        vec![header(1, Some("pm-1"), "A"), header(2, Some("pm-2"), "B")],
    )
    .unwrap();
    let first = occurrence_id(&store, inbox, 1);
    let second = occurrence_id(&store, inbox, 2);
    plan_filing(&store, vec![first], Some(archive), ImapFilingOp::Move).unwrap();
    sb_test_support::block_on(store.write(crate::WritePriority::User, move |tx| {
        plan_imap_filing(
            tx,
            "a",
            &[second],
            Some(archive),
            ImapFilingOp::Copy,
            IntentOrigin::User,
            NOW_MS,
            &mut || "filing-copy".to_owned(),
        )
    }))
    .unwrap();
    set_intent_state(&store, "filing-0", "parked");
    set_intent_state(&store, "filing-copy", "quarantined");

    let page = reading(&store, |tx| {
        crate::intents::intents(
            tx,
            &crate::intents::IntentFilter::default(),
            crate::intents::IntentAnchor::Top,
            10,
        )
    });
    let crate::lists::PageRead::Ready(page) = page else {
        panic!("the page didn't read: {page:?}");
    };
    let read: Vec<(String, crate::intents::IntentEffect)> = page
        .rows
        .into_iter()
        .map(|row| (row.intent_id, row.effect))
        .collect();
    let to_archive = crate::intents::IntentEffect::ToMailbox {
        mailbox_id: archive,
    };
    assert_eq!(
        read,
        vec![
            ("filing-0".to_owned(), to_archive.clone()),
            ("filing-copy".to_owned(), to_archive),
        ]
    );
}

#[test]
fn imap_move_undo_plans_nothing_for_a_cancelled_move() {
    let (_scratch, store) = scratch();
    let (_source, _destination) = filed_move(&store);
    set_intent_state(&store, "filing-0", "cancelled");

    assert_eq!(
        plan_undo(&store, "filing-0").unwrap(),
        Some(Vec::new()),
        "a cancelled move has nothing to undo"
    );
}

#[test]
fn imap_move_undo_ignores_a_copy_and_another_accounts_intent() {
    let (_scratch, store) = scratch();
    let (inbox, archive) = filing_account(&store);
    commit(&store, inbox, None, 2, vec![header(1, Some("pm-1"), "A")]).unwrap();
    let source = occurrence_id(&store, inbox, 1);
    let copy = plan_filing(&store, vec![source], Some(archive), ImapFilingOp::Copy).unwrap();

    assert!(
        plan_undo(&store, &copy[0]).unwrap().is_none(),
        "a copy has no inverse without an expunge"
    );
    let copy_id = copy[0].clone();
    let other = writing(&store, move |tx| {
        plan_imap_move_undo(tx, "b", &copy_id, NOW_MS, &mut || "undo".to_owned())
    });
    assert!(other.is_none(), "another account's intent");
    assert!(plan_undo(&store, "missing").unwrap().is_none());
}

/// A selection from a view or a search spans folders: what can move
/// does, and what is already there is no reason to refuse the rest.
#[test]
fn a_mixed_selection_files_what_can_move() {
    let (_scratch, store) = scratch();
    let (inbox, archive) = filing_account(&store);
    commit(&store, inbox, None, 2, vec![header(1, None, "A")]).unwrap();
    commit(&store, archive, None, 2, vec![header(1, None, "B")]).unwrap();
    let moving = occurrence_id(&store, inbox, 1);
    let settled = occurrence_id(&store, archive, 1);
    let planned = plan_filing(
        &store,
        vec![settled, moving, moving],
        Some(archive),
        ImapFilingOp::Move,
    )
    .unwrap();
    assert_eq!(planned.len(), 1, "one intent for the one message to move");

    let nothing = plan_filing(&store, vec![settled], Some(archive), ImapFilingOp::Move);
    assert!(
        matches!(&nothing, Err(StoreError::InvalidInput { message })
            if message == "the messages are already in Archive"),
        "{nothing:?}"
    );
}

/// Tag and annotate the message of an occurrence.
fn organize(store: &Store, occurrence: i64) {
    writing(store, move |tx| {
        tx.execute_batch(&format!(
            "INSERT INTO tags (tag_id, name) VALUES ('tag-1', 'Tax');
             INSERT INTO message_tags (message_id, tag_id, added_at)
               SELECT message_id, 'tag-1', 0 FROM occurrences WHERE occurrence_id = {occurrence};
             INSERT INTO notes (note_id, message_id, body_source, created_at, updated_at)
               SELECT 'note-1', message_id, 'Ask Mira', 0, 0 FROM occurrences
               WHERE occurrence_id = {occurrence};"
        ))
        .unwrap();
        Ok(())
    });
}

/// Whether the occurrence's message carries the tag, and the note.
fn organized(store: &Store, occurrence: i64) -> (bool, bool) {
    writing(store, move |tx| {
        Ok(tx
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM message_tags t WHERE t.message_id = o.message_id),
                        EXISTS(SELECT 1 FROM notes n WHERE n.message_id = o.message_id)
                 FROM occurrences o WHERE o.occurrence_id = ?1",
                [occurrence],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .unwrap())
    })
}

/// Finish a filing intent as the worker does.
fn finish_filing(store: &Store, intent_id: &str) {
    set_intent_state(store, intent_id, "in_flight");
    let intent_id = intent_id.to_owned();
    writing(store, move |tx| finish_imap_filing(tx, &intent_id, NOW_MS));
}

/// A generic server's copy says nothing about which message it is. The
/// receipt of the user's own move does, so tags, the note and the fetched
/// body stay with the message.
#[test]
fn a_filed_message_stays_the_same_message() {
    let (_scratch, store) = scratch();
    let (inbox, archive) = filing_account(&store);
    commit(
        &store,
        inbox,
        None,
        3,
        vec![header(1, None, "A"), header(2, None, "B")],
    )
    .unwrap();
    let source = occurrence_id(&store, inbox, 1);
    let message = message_id_of(&store, inbox, 1);
    commit_body(&store, message, "1/7/1", b"body bytes").unwrap();
    organize(&store, source);

    plan_filing(&store, vec![source], Some(archive), ImapFilingOp::Move).unwrap();
    set_copy_receipt(&store, "filing-0", 12);
    finish_filing(&store, "filing-0");
    // UID 12 is the move's copy, UID 13 another client's.
    let stats = commit(
        &store,
        archive,
        None,
        14,
        vec![header(12, None, "A"), header(13, None, "A")],
    )
    .unwrap();

    assert_eq!(stats.new_messages, 1, "only UID 13 is a message of its own");
    assert_eq!(message_id_of(&store, archive, 12), message);
    assert_eq!(
        organized(&store, occurrence_id(&store, archive, 12)),
        (true, true)
    );
    assert_eq!(
        organized(&store, occurrence_id(&store, archive, 13)),
        (false, false)
    );
    assert!(
        !pending(&store, &[], 10)
            .iter()
            .any(|body| body.message_id == message),
        "its body is here already"
    );
}

/// A Gmail account as its listing shows it: the archive is All Mail, and
/// what the user made is folders to IMAP.
fn gmail(store: &Store) -> (i64, i64, i64) {
    let listing = vec![
        mailbox("INBOX", MailboxKind::Folder, Some(MailboxRole::Inbox)),
        mailbox("Work", MailboxKind::Folder, None),
        ObservedMailbox {
            takes_archived: true,
            ..mailbox(
                "[Gmail]/All Mail",
                MailboxKind::Virtual,
                Some(MailboxRole::All),
            )
        },
    ];
    reconcile(store, "a", listing);
    let [inbox, work, all] =
        ["INBOX", "Work", "[Gmail]/All Mail"].map(|name| mailbox_id(store, "a", name));
    for mailbox in [inbox, work, all] {
        writing(store, move |tx| check_epoch(tx, "a", mailbox, EPOCH));
    }
    (inbox, work, all)
}

#[test]
fn archiving_on_gmail_moves_out_of_the_inbox_into_all_mail() {
    let (_scratch, store) = scratch();
    let (inbox, work, all) = gmail(&store);
    commit(&store, inbox, None, 2, vec![header(1, None, "A")]).unwrap();
    commit(&store, work, None, 5, vec![header(4, None, "B")]).unwrap();
    commit(
        &store,
        all,
        None,
        10,
        vec![header(8, None, "A"), header(9, None, "B")],
    )
    .unwrap();
    let received = occurrence_id(&store, inbox, 1);
    let labelled = occurrence_id(&store, work, 4);
    let archived = occurrence_id(&store, all, 8);
    organize(&store, received);

    // Leaving a label is not archiving: that message is in All Mail and
    // not in the Inbox, so there is nothing to do.
    for already in [labelled, occurrence_id(&store, all, 9)] {
        let refused = plan_filing(&store, vec![already], Some(all), ImapFilingOp::Move);
        assert!(
            matches!(&refused, Err(StoreError::InvalidInput { message })
                if message.contains("already in [Gmail]/All Mail")),
            "{refused:?}"
        );
    }
    let copy = plan_filing(&store, vec![received], Some(all), ImapFilingOp::Copy);
    assert!(
        matches!(copy, Err(StoreError::InvalidInput { .. })),
        "{copy:?}"
    );
    plan_filing(
        &store,
        vec![received, labelled],
        Some(all),
        ImapFilingOp::Move,
    )
    .unwrap();
    assert_eq!(intent(&store, "filing-0").0, "move");

    // All Mail knew the message as another one: the tag and the note go
    // there with it.
    set_copy_receipt(&store, "filing-0", 8);
    finish_filing(&store, "filing-0");
    assert_eq!(organized(&store, archived), (true, true));
    assert_eq!(organized(&store, received), (false, false));

    // All Mail keeps every message, so undoing copies it back.
    plan_undo(&store, "filing-0").unwrap().unwrap();
    let (op, target, args, ..) = intent(&store, "undo-filing-0");
    assert_eq!(op, "copy");
    assert!(target.contains(&archived.to_string()), "{target}");
    assert!(
        args.contains(&format!("\"destination_mailbox_id\":{inbox}")),
        "{args}"
    );
    set_copy_receipt(&store, "undo-filing-0", 3);
    finish_filing(&store, "undo-filing-0");
    commit(&store, inbox, Some(2), 4, vec![header(3, None, "A")]).unwrap();
    assert_eq!(
        message_id_of(&store, inbox, 3),
        message_id_of(&store, all, 8),
        "one message in the Inbox and in All Mail"
    );
    let back = occurrence_id(&store, inbox, 3);
    assert_eq!(organized(&store, back), (true, true));

    // Archived again, it is the same copy in All Mail as before. Undoing
    // that is not the undo that was already done.
    writing(&store, |tx| {
        tx.execute(
            "UPDATE intents SET intent_id = 'first-' || intent_id,
                                idempotency_key = 'first-' || idempotency_key",
            [],
        )
        .unwrap();
        Ok(())
    });
    plan_filing(&store, vec![back], Some(all), ImapFilingOp::Move).unwrap();
    set_copy_receipt(&store, "filing-0", 8);
    finish_filing(&store, "filing-0");
    plan_undo(&store, "filing-0").unwrap().unwrap();
    assert_conflict(&plan_undo(&store, "filing-0"), "already undone");
    assert_conflict(&plan_undo(&store, "first-filing-0"), "already undone");
}

/// Emptied Spam and Trash go to All Mail too, and a move takes them back.
#[test]
fn archiving_out_of_gmails_trash_is_undone_by_a_move() {
    let (_scratch, store) = scratch();
    let (inbox, _, all) = gmail(&store);
    commit(&store, inbox, None, 2, vec![header(1, None, "A")]).unwrap();
    writing(&store, move |tx| {
        tx.execute(
            "UPDATE mailboxes SET role = 'trash' WHERE mailbox_id = ?1",
            [inbox],
        )
        .unwrap();
        Ok(())
    });
    let source = occurrence_id(&store, inbox, 1);
    plan_filing(&store, vec![source], Some(all), ImapFilingOp::Move).unwrap();
    set_copy_receipt(&store, "filing-0", 8);
    finish_filing(&store, "filing-0");
    commit(&store, all, None, 9, vec![header(8, None, "A")]).unwrap();
    plan_undo(&store, "filing-0").unwrap().unwrap();
    assert_eq!(intent(&store, "undo-filing-0").0, "move");
}
