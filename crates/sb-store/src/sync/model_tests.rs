//! The proptest model of IMAP sync (plan M2.5c; spec/04 "Sync loop"
//! steps 3, 5, 6 and 7, "Epoch changes" and "The breaker"). A server
//! in memory holds two mailboxes and takes random changes: a new
//! message, a flag change, a move between the mailboxes, an expunge, a
//! rebuild that assigns a new epoch, and a dropped connection that
//! leaves the pass incomplete. A driver calls the store as the engine's
//! pass does (epoch check, flag sweep, inventory, header batches), and
//! the user accepts whatever breaker event opens.
//!
//! Whatever the history, the store converges to the server: each
//! mailbox's `present` occurrences are exactly its UIDs, with the
//! server's flags and provider keys.

use std::collections::{BTreeMap, HashSet};

use proptest::prelude::*;
use rusqlite::params;

use super::*;
use crate::accounts::{
    EndpointSecurity, IdentitySendable, NewBridgeAccount, NewIdentity, NewImapEndpoint,
    insert_bridge_account,
};
use crate::testing::{scratch_paths, test_seams, writing};
use crate::{Store, Timestamp, open};

const NOW_MS: i64 = 1_735_689_600_000;
/// The epoch the mailboxes start on.
const FIRST_EPOCH: u32 = 4100;

/// One server message in one mailbox.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Message {
    key: String,
    seen: bool,
    flagged: bool,
}

/// The server: two mailboxes sharing one epoch and one UID counter.
#[derive(Debug, Clone, Default)]
struct Server {
    epoch: u32,
    inbox: BTreeMap<u32, Message>,
    archive: BTreeMap<u32, Message>,
    next_uid: u32,
    next_key: u32,
}

impl Server {
    fn new() -> Self {
        Self {
            epoch: FIRST_EPOCH,
            next_uid: 1,
            next_key: 1,
            ..Self::default()
        }
    }

    fn uid(&mut self) -> u32 {
        let uid = self.next_uid;
        self.next_uid += 1;
        uid
    }

    fn key(&mut self) -> String {
        let key = format!("pm-{}", self.next_key);
        self.next_key += 1;
        key
    }

    /// A new message in INBOX.
    fn add(&mut self) {
        let (uid, key) = (self.uid(), self.key());
        self.inbox.insert(
            uid,
            Message {
                key,
                seen: false,
                flagged: false,
            },
        );
    }

    /// Another client reads INBOX's first message.
    fn flag(&mut self) {
        if let Some(message) = self.inbox.values_mut().next() {
            message.seen = !message.seen;
        }
    }

    /// INBOX's first message moves to Archive under a new UID.
    fn move_to_archive(&mut self) {
        let Some((_, message)) = self.inbox.pop_first() else {
            return;
        };
        let uid = self.uid();
        self.archive.insert(uid, message);
    }

    /// INBOX's first message is expunged.
    fn expunge(&mut self) {
        self.inbox.pop_first();
    }

    /// The server rebuilds both mailboxes: a new epoch and UIDs from 1.
    fn rebuild(&mut self) {
        self.epoch += 1;
        let mut uid = 1;
        for mailbox in [&mut self.inbox, &mut self.archive] {
            let messages: Vec<Message> = std::mem::take(mailbox).into_values().collect();
            for message in messages {
                mailbox.insert(uid, message);
                uid += 1;
            }
        }
        self.next_uid = self.next_uid.max(uid);
    }
}

/// One server change.
#[derive(Debug, Clone, Copy)]
enum Op {
    Add,
    Flag,
    Move,
    Expunge,
    Rebuild,
    /// A pass that never completed: it decides nothing.
    Disconnect,
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        Just(Op::Add),
        Just(Op::Flag),
        Just(Op::Move),
        Just(Op::Expunge),
        Just(Op::Rebuild),
        Just(Op::Disconnect),
    ]
}

fn scratch() -> (sb_test_support::ScratchDir, Store) {
    let (scratch, paths) = scratch_paths("sync-model");
    let store = open(&paths, &test_seams(sb_test_support::real_fs())).unwrap();
    let account = NewBridgeAccount {
        account_id: "a".to_owned(),
        display_name: "Bridge a".to_owned(),
        endpoint: NewImapEndpoint {
            imap_port: 1143,
            imap_security: EndpointSecurity::StartTls,
            smtp_port: 1025,
            smtp_security: EndpointSecurity::StartTls,
            username: "owner@example.org".to_owned(),
            credential_ref: "account/a/bridge-password".to_owned(),
            trusted_cert_sha256: "00".repeat(32),
            address_mode: None,
            capabilities_json: "{}".to_owned(),
        },
        identities: vec![NewIdentity {
            identity_id: "identity-a".to_owned(),
            email: "owner@example.org".to_owned(),
            display_name: "Owner".to_owned(),
            is_default: true,
            sendable: IdentitySendable::Provisional,
        }],
    };
    writing(&store, move |tx| {
        insert_bridge_account(tx, &account, Timestamp::from_millis(NOW_MS))
    });
    let listing = vec![
        ObservedMailbox {
            remote_name: "INBOX".to_owned(),
            delimiter: Some('/'),
            kind: MailboxKind::Folder,
            role: Some(MailboxRole::Inbox),
            selectable: true,
            takes_archived: false,
        },
        ObservedMailbox {
            remote_name: "Archive".to_owned(),
            delimiter: Some('/'),
            kind: MailboxKind::Folder,
            role: Some(MailboxRole::Archive),
            selectable: true,
            takes_archived: false,
        },
    ];
    writing(&store, move |tx| reconcile_mailboxes(tx, "a", &listing));
    (scratch, store)
}

fn mailbox_ids(store: &Store) -> (i64, i64) {
    let archive = writing(store, |tx| {
        Ok(tx
            .query_row(
                "SELECT mailbox_id FROM mailboxes WHERE remote_name = 'Archive'",
                [],
                |row| row.get(0),
            )
            .unwrap())
    });
    let inbox = writing(store, |tx| {
        Ok(tx
            .query_row(
                "SELECT mailbox_id FROM mailboxes WHERE remote_name = 'INBOX'",
                [],
                |row| row.get(0),
            )
            .unwrap())
    });
    (inbox, archive)
}

fn swept(message: &Message) -> SyncedFlags {
    SyncedFlags {
        seen: message.seen,
        flagged: message.flagged,
        ..SyncedFlags::default()
    }
}

fn header(uid: u32, message: &Message) -> SyncedHeader {
    let raw = format!(
        "Subject: model\r\nMessage-ID: <{}@example.org>\r\nX-Pm-Internal-Id: {}\r\n\r\n",
        message.key, message.key
    );
    SyncedHeader {
        uid,
        flags: swept(message),
        internal_date: Some(Timestamp::from_millis(NOW_MS)),
        rfc822_size: Some(1000),
        provider_key: Some(message.key.clone()),
        raw_fields: raw.into_bytes(),
        columns: HeaderColumns {
            subject: Some("model".to_owned()),
            header_message_id: Some(format!("<{}@example.org>", message.key)),
            ..HeaderColumns::default()
        },
    }
}

/// One pass over one mailbox, as the engine's pass runs it: the epoch
/// check (resolving a change), the flag sweep, the inventory, then the
/// header batches for the UIDs without a current occurrence.
fn pass(store: &Store, mailbox_id: i64, epoch: u32, server: &BTreeMap<u32, Message>, now: i64) {
    let check = writing(store, move |tx| check_epoch(tx, "a", mailbox_id, epoch));
    if check == EpochCheck::Changed {
        writing(store, move |tx| {
            resolve_epoch_change(tx, "a", mailbox_id, epoch, Timestamp::from_millis(now))
        });
    }

    let uids: Vec<u32> = server.keys().copied().collect();
    let rows: Vec<SweptFlags> = server
        .iter()
        .map(|(uid, message)| SweptFlags {
            uid: *uid,
            flags: swept(message),
        })
        .collect();
    for chunk in rows.chunks(MAX_FLAG_SWEEP_ROWS) {
        let chunk = chunk.to_vec();
        writing(store, move |tx| {
            apply_flag_sweep(
                tx,
                "a",
                mailbox_id,
                epoch,
                &chunk,
                Timestamp::from_millis(now),
            )
        });
    }
    let listed = uids.clone();
    writing(store, move |tx| {
        record_inventory(
            tx,
            "a",
            mailbox_id,
            epoch,
            &listed,
            Timestamp::from_millis(now),
        )
    });

    let cursor = writing(store, move |tx| mailbox_cursor(tx, "a", mailbox_id, epoch));
    let known: HashSet<u32> = cursor.current_uids.into_iter().collect();
    let wanted: Vec<u32> = uids
        .iter()
        .copied()
        .filter(|uid| !known.contains(uid))
        .collect();
    let mut expected = cursor.uidnext;
    for chunk in wanted.chunks(MAX_HEADER_BATCH) {
        let headers: Vec<SyncedHeader> =
            chunk.iter().map(|uid| header(*uid, &server[uid])).collect();
        let next = chunk
            .iter()
            .map(|uid| uid.saturating_add(1))
            .max()
            .unwrap_or(1)
            .max(expected.unwrap_or(1));
        writing(store, move |tx| {
            commit_header_batch(
                tx,
                &HeaderBatch {
                    account_id: "a",
                    mailbox_id,
                    uidvalidity: epoch,
                    expected_uidnext: expected,
                    next_uidnext: next,
                    caught_up: true,
                    headers: &headers,
                },
                Timestamp::from_millis(now),
            )
        });
        expected = Some(next);
    }
}

/// The user accepts whatever breaker event a pass opened, as the health
/// surface lets them, until none is open: accepting one can decide
/// another mailbox's disappearance and open its own event.
fn accept_events(store: &Store, now: i64) {
    for _ in 0..8 {
        let events: Vec<String> = writing(store, |tx| {
            let mut statement = tx
                .prepare(
                    "SELECT event_id FROM breaker_events
                     WHERE account_id = 'a' AND state = 'open'",
                )
                .unwrap();
            let rows = statement
                .query_map([], |row| row.get(0))
                .unwrap()
                .map(Result::unwrap)
                .collect();
            Ok(rows)
        });
        if events.is_empty() {
            return;
        }
        for event_id in events {
            writing(store, move |tx| {
                crate::breaker::resolve_account_breaker_event(
                    tx,
                    &event_id,
                    crate::BreakerResolution::Accept,
                    Timestamp::from_millis(now),
                )
            });
        }
    }
}

/// `(uid, state, provider key, seen, flagged)` of a mailbox's
/// occurrences in the epoch.
fn stored(
    store: &Store,
    mailbox_id: i64,
    epoch: u32,
) -> Vec<(u32, String, Option<String>, bool, bool)> {
    writing(store, move |tx| {
        let mut statement = tx
            .prepare(
                "SELECT o.uid, o.state, lm.provider_key, o.f_seen, o.f_flagged
                 FROM occurrences o JOIN logical_messages lm ON lm.message_id = o.message_id
                 WHERE o.mailbox_id = ?1 AND o.uidvalidity = ?2 ORDER BY o.uid, o.occurrence_id",
            )
            .unwrap();
        let rows = statement
            .query_map(params![mailbox_id, i64::from(epoch)], |row| {
                Ok((
                    row.get::<_, i64>(0)? as u32,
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

/// The mailbox's `present` occurrences are exactly the server's UIDs,
/// with its flags and provider keys; anything else the store holds is
/// a row the server no longer lists.
fn assert_converged(
    store: &Store,
    mailbox_id: i64,
    server: &Server,
    mailbox: &BTreeMap<u32, Message>,
) {
    let rows = stored(store, mailbox_id, server.epoch);
    let present: Vec<&(u32, String, Option<String>, bool, bool)> = rows
        .iter()
        .filter(|(_, state, ..)| state == "present")
        .collect();
    let expected: Vec<(u32, Option<String>, bool, bool)> = mailbox
        .iter()
        .map(|(uid, message)| {
            (
                *uid,
                Some(message.key.clone()),
                message.seen,
                message.flagged,
            )
        })
        .collect();
    let found: Vec<(u32, Option<String>, bool, bool)> = present
        .iter()
        .map(|(uid, _, key, seen, flagged)| (*uid, key.clone(), *seen, *flagged))
        .collect();
    assert_eq!(found, expected, "the mailbox converged to the server");
    for (uid, state, ..) in &rows {
        if state != "present" {
            assert!(
                !mailbox.contains_key(uid) || *state == "superseded",
                "uid {uid} is {state} while the server lists it"
            );
        }
    }
}

/// Cases for one property: `per_pr` in every pull request's run, times
/// `SB_PROPTEST_SCALE` in the nightly run (spec/11 "Model").
fn cases(per_pr: u32) -> u32 {
    let scale = std::env::var("SB_PROPTEST_SCALE").map_or(1, |scale| {
        scale
            .parse::<u32>()
            .expect("SB_PROPTEST_SCALE is a whole number")
    });
    per_pr * scale
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(cases(16)))]

    #[test]
    fn whatever_the_server_does_the_store_converges(ops in proptest::collection::vec(op(), 0..24)) {
        let (_scratch, store) = scratch();
        let (inbox, archive) = mailbox_ids(&store);
        let mut server = Server::new();
        let mut now = NOW_MS;
        for op in ops {
            match op {
                Op::Add => server.add(),
                Op::Flag => server.flag(),
                Op::Move => server.move_to_archive(),
                Op::Expunge => server.expunge(),
                Op::Rebuild => server.rebuild(),
                Op::Disconnect => continue,
            }
            now += 1;
            // Two passes: the first withholds what the server dropped,
            // the second decides it.
            for _ in 0..2 {
                pass(&store, inbox, server.epoch, &server.inbox, now);
                pass(&store, archive, server.epoch, &server.archive, now);
            }
            accept_events(&store, now);
            assert_converged(&store, inbox, &server, &server.inbox);
            assert_converged(&store, archive, &server, &server.archive);
        }
    }
}
