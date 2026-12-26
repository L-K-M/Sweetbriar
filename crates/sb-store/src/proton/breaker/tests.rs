//! Proton's breaker (plan M2.15c2): retention and small deletes apply,
//! a mass delete or an emptied folder opens an event that holds its
//! messages and pauses the account, Keep and Accept resolve it, and
//! messages that reappear clear it.

use rusqlite::params;
use sb_test_support::{ScratchDir, block_on, real_fs};
use sb_types::time::Timestamp;

use super::*;
use crate::lists::MailboxRole;
use crate::proton::{
    AppliedEvents, EventChunk, ListedMessage, NewProtonAccount, ObservedLabel, ProtonChange,
    ProtonPasswordMode, apply_event_chunk, begin_listing, commit_listed_page, finish_listing,
    insert_proton_account, proton_account, reconcile_proton_labels,
};
use crate::sidebar::MailboxKind;
use crate::sync::{HeaderColumns, SyncedFlags};
use crate::testing::{reading, scratch_paths, test_seams};
use crate::{ListedPage, Store, WritePriority, open};

const ACCOUNT: &str = "00000000-0000-4000-8000-0000000000e2";
/// A user label: a message only in it and All Mail is in no folder.
const WORK: &str = "label-work";

fn now() -> Timestamp {
    Timestamp::from_millis(1_735_689_600_000)
}

fn write<T: Send + 'static>(
    store: &Store,
    f: impl FnOnce(&Transaction) -> Result<T, StoreError> + Send + 'static,
) -> Result<T, StoreError> {
    block_on(store.write(WritePriority::Sync, f))
}

fn folder(key: &str, name: &str, role: MailboxRole) -> ObservedLabel {
    ObservedLabel {
        provider_key: key.to_owned(),
        remote_name: name.to_owned(),
        delimiter: None,
        kind: MailboxKind::Folder,
        role: Some(role),
        selectable: true,
    }
}

fn labels() -> Vec<ObservedLabel> {
    let mut all_mail = folder("5", "All Mail", MailboxRole::All);
    all_mail.kind = MailboxKind::Virtual;
    vec![
        folder("0", "Inbox", MailboxRole::Inbox),
        folder("6", "Archive", MailboxRole::Archive),
        folder("3", "Trash", MailboxRole::Trash),
        folder("4", "Spam", MailboxRole::Junk),
        all_mail,
        ObservedLabel {
            provider_key: WORK.to_owned(),
            remote_name: "Work".to_owned(),
            delimiter: None,
            kind: MailboxKind::Label,
            role: None,
            selectable: true,
        },
    ]
}

fn message(id: &str, location: &str) -> ListedMessage {
    ListedMessage {
        provider_key: id.to_owned(),
        label_ids: vec![location.to_owned(), "5".to_owned()],
        raw_metadata: format!(r#"{{"v":1,"proton_metadata":{{"ID":"{id}"}}}}"#).into_bytes(),
        columns: HeaderColumns::default(),
        internal_date: Some(Timestamp::from_millis(1_700_000_000_000)),
        size: Some(100),
        flags: SyncedFlags::default(),
    }
}

/// A Proton account whose listing completed with `messages` as (id,
/// location label), at cursor `c0` and revision 4.
fn listed(label_name: &str, messages: Vec<(String, &'static str)>) -> (ScratchDir, Store) {
    let (scratch, paths) = scratch_paths(label_name);
    let store = open(&paths, &test_seams(real_fs())).unwrap();
    write(&store, move |tx| {
        tx.execute(
            "INSERT INTO accounts (account_id, kind, provider, display_name, state, sort_order, created_at)
             VALUES (?1, 'proton', 'proton_api', 'Proton', 'active', 1, 0)",
            params![ACCOUNT],
        )
        .unwrap();
        insert_proton_account(
            tx,
            &NewProtonAccount {
                account_id: ACCOUNT.to_owned(),
                api_base_url: "https://mail.proton.me/api".to_owned(),
                username: "owner".to_owned(),
                proton_user_id: "user-2".to_owned(),
                credential_ref: "proton-e2".to_owned(),
                password_mode: ProtonPasswordMode::Login,
            },
        )?;
        begin_listing(tx, ACCOUNT, "c0", 1)?;
        reconcile_proton_labels(tx, ACCOUNT, &labels())?;
        let page: Vec<ListedMessage> = messages
            .iter()
            .map(|(id, location)| message(id, location))
            .collect();
        commit_listed_page(
            tx,
            &ListedPage {
                account_id: ACCOUNT,
                messages: &page,
                checkpoint: "p1",
                expected_revision: 2,
            },
            now(),
        )?;
        finish_listing(tx, ACCOUNT, &[], 3, now()).map(drop)
    })
    .unwrap();
    (scratch, store)
}

fn ids(prefix: &str, count: usize, location: &'static str) -> Vec<(String, &'static str)> {
    (1..=count)
        .map(|n| (format!("{prefix}{n}"), location))
        .collect()
}

/// The ids `{prefix}{from}` to `{prefix}{to}`.
fn names(prefix: &str, from: usize, to: usize) -> Vec<String> {
    (from..=to).map(|n| format!("{prefix}{n}")).collect()
}

/// Deletes of the messages `{prefix}{from}` to `{prefix}{to}`.
fn deletes_of(prefix: &str, from: usize, to: usize) -> Vec<ProtonChange> {
    let names = names(prefix, from, to);
    deletes(&names.iter().map(String::as_str).collect::<Vec<_>>())
}

/// Apply one chunk at the account's cursor and revision; `last` moves
/// the cursor and runs the breaker.
fn apply(store: &Store, changes: Vec<ProtonChange>, last: bool) -> AppliedEvents {
    write(store, move |tx| {
        let account = proton_account(tx, ACCOUNT)?.unwrap();
        let from = account.event_cursor.unwrap();
        let next = format!("{from}+");
        apply_event_chunk(
            tx,
            &EventChunk {
                account_id: ACCOUNT,
                from_cursor: &from,
                labels: None,
                changes: &changes,
                next_cursor: last.then_some(next.as_str()),
                expected_revision: account.revision,
            },
            now(),
        )
    })
    .unwrap()
}

fn deletes(ids: &[&str]) -> Vec<ProtonChange> {
    ids.iter()
        .map(|id| ProtonChange::Delete((*id).to_owned()))
        .collect()
}

fn resolve(
    store: &Store,
    event_id: &str,
    choice: BreakerResolution,
) -> Result<Classified, StoreError> {
    let event_id = event_id.to_owned();
    write(store, move |tx| {
        resolve_breaker_event(tx, &event_id, choice, now())
    })
}

/// The states of `id`'s occurrences, sorted.
fn states(store: &Store, id: &str) -> Vec<String> {
    let id = id.to_owned();
    reading(store, move |tx| {
        let mut statement = tx
            .prepare(
                "SELECT o.state FROM occurrences o
                 JOIN logical_messages l ON l.message_id = o.message_id
                 WHERE l.provider_key = ?1 ORDER BY o.state",
            )
            .unwrap();
        let rows = statement.query_map(params![id], |row| row.get(0)).unwrap();
        Ok(rows.map(Result::unwrap).collect())
    })
}

/// (kind, state, details) of every breaker event, by id.
fn events(store: &Store) -> Vec<(String, String, String, String)> {
    reading(store, |tx| {
        let mut statement = tx
            .prepare(
                "SELECT event_id, kind, state, details_json FROM breaker_events ORDER BY event_id",
            )
            .unwrap();
        let rows = statement
            .query_map([], |row| {
                Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?))
            })
            .unwrap();
        Ok(rows.map(Result::unwrap).collect())
    })
}

fn recorded(store: &Store) -> i64 {
    reading(store, |tx| {
        Ok(tx
            .query_row("SELECT COUNT(*) FROM proton_disappearances", [], |row| {
                row.get(0)
            })
            .unwrap())
    })
}

fn vanished() -> Vec<String> {
    vec!["vanished".to_owned(); 2]
}

fn pending() -> Vec<String> {
    vec!["vanish_pending".to_owned(); 2]
}

#[test]
fn retention_and_a_few_deletes_apply_at_once() {
    let mut messages = ids("m", 10, "0");
    messages.push(("t1".to_owned(), "3"));
    messages.push(("s1".to_owned(), "4"));
    let (_scratch, store) = listed("proton-breaker-apply", messages);

    // Trash and Spam empty themselves (retention), even entirely; one
    // Inbox message is below the threshold.
    let applied = apply(&store, deletes(&["t1", "s1", "m1"]), true);
    assert_eq!(
        (applied.withheld, applied.breaker),
        (
            6,
            Classified {
                applied: 3,
                explained: 0,
                opened: 0
            }
        )
    );
    for id in ["t1", "s1", "m1"] {
        assert_eq!(states(&store, id), vanished(), "{id}");
    }
    assert_eq!(states(&store, "m2"), vec!["present"; 2]);
    assert!(events(&store).is_empty());
    assert_eq!(recorded(&store), 0);
}

#[test]
fn a_mass_delete_over_two_chunks_opens_an_event_that_pauses_the_account() {
    let (_scratch, store) = listed("proton-breaker-mass", ids("m", 100, "0"));

    // 51 messages, across the two chunks of one response: one pass.
    let first = apply(&store, deletes_of("m", 1, 30), false);
    assert_eq!(first.breaker, Classified::default());
    let last = apply(&store, deletes_of("m", 31, 51), true);
    assert_eq!(last.breaker.opened, 1);
    let event_id = format!("proton-{ACCOUNT}-1");
    assert_eq!(
        events(&store),
        [(
            event_id.clone(),
            "bulk_disappearance".to_owned(),
            "open".to_owned(),
            r#"{"disappeared":51,"mailbox_messages":100}"#.to_owned()
        )]
    );
    assert_eq!(states(&store, "m1"), pending());

    // While the event is open a single delete waits too.
    let paused = apply(&store, deletes(&["m52"]), true);
    assert_eq!(paused.breaker, Classified::default());
    assert_eq!(states(&store, "m52"), pending());
    assert_eq!(recorded(&store), 52);

    // Keep leaves the 51 withheld and lifts the pause: m52 applies.
    let kept = resolve(&store, &event_id, BreakerResolution::Keep).unwrap();
    assert_eq!(
        kept,
        Classified {
            applied: 1,
            explained: 0,
            opened: 0
        }
    );
    assert_eq!(states(&store, "m52"), vanished());
    assert_eq!(states(&store, "m1"), pending());
    assert_eq!(events(&store)[0].2, "kept");

    // A kept event can still be accepted.
    resolve(&store, &event_id, BreakerResolution::Accept).unwrap();
    for id in names("m", 1, 51) {
        assert_eq!(states(&store, &id), vanished());
    }
    assert_eq!(events(&store)[0].2, "accepted");
    assert_eq!(recorded(&store), 0);
}

/// 50 messages gone at once ask nothing, even when they were the whole
/// folder or most of it; 51 do.
#[test]
fn only_more_than_50_deletes_from_a_folder_open_an_event() {
    for held in [50, 60] {
        let (_scratch, store) = listed("proton-breaker-below", ids("m", held, "0"));
        let applied = apply(&store, deletes_of("m", 1, 50), true);
        assert_eq!(
            applied.breaker,
            Classified {
                applied: 50,
                explained: 0,
                opened: 0
            },
            "{held} held"
        );
        assert!(events(&store).is_empty());
    }

    let (_scratch, store) = listed("proton-breaker-count", ids("m", 100, "0"));
    let applied = apply(&store, deletes_of("m", 1, 51), true);
    assert_eq!(applied.breaker.opened, 1);
    assert_eq!(
        events(&store)[0].3,
        r#"{"disappeared":51,"mailbox_messages":100}"#
    );
}

#[test]
fn an_emptied_folder_opens_an_event_that_messages_reappearing_clear() {
    let mut messages = ids("a", 51, "6");
    messages.extend(ids("m", 3, "0"));
    let (_scratch, store) = listed("proton-breaker-emptied", messages);

    let applied = apply(&store, deletes_of("a", 1, 51), true);
    assert_eq!(applied.breaker.opened, 1);
    assert_eq!(events(&store)[0].1, "folder_emptied");

    // A replayed delete changes nothing; one message back is not all.
    apply(&store, deletes(&["a1"]), true);
    assert_eq!(recorded(&store), 51);
    let back = |id: &str| ProtonChange::Upsert(Box::new(message(id, "6")));
    apply(&store, vec![back("a1")], true);
    assert_eq!(events(&store)[0].2, "open");
    let rest = names("a", 2, 51).iter().map(|id| back(id)).collect();
    apply(&store, rest, true);
    assert_eq!(events(&store)[0].2, "cleared");
    assert_eq!(states(&store, "a2"), vec!["present"; 2]);
    assert_eq!(recorded(&store), 0);

    // The pause is lifted: a delete applies again.
    let after = apply(&store, deletes(&["m1"]), true);
    assert_eq!(after.breaker.applied, 1);
}

#[test]
fn only_an_open_event_is_kept_and_an_open_or_kept_one_accepted() {
    let (_scratch, store) = listed("proton-breaker-refused", ids("a", 51, "6"));
    apply(&store, deletes_of("a", 1, 51), true);
    let event_id = format!("proton-{ACCOUNT}-1");

    assert!(matches!(
        resolve(&store, "proton-unknown", BreakerResolution::Accept),
        Err(StoreError::NotFound { .. })
    ));
    resolve(&store, &event_id, BreakerResolution::Keep).unwrap();
    assert!(matches!(
        resolve(&store, &event_id, BreakerResolution::Keep),
        Err(StoreError::Conflict { .. })
    ));
    resolve(&store, &event_id, BreakerResolution::Accept).unwrap();
    for choice in [BreakerResolution::Keep, BreakerResolution::Accept] {
        assert!(matches!(
            resolve(&store, &event_id, choice),
            Err(StoreError::Conflict { .. })
        ));
    }
    assert_eq!(states(&store, "a1"), vanished());
}

#[test]
fn resolving_between_a_responses_chunks_leaves_its_pass_whole() {
    let mut messages = ids("a", 51, "6");
    messages.extend(ids("m", 90, "0"));
    let (_scratch, store) = listed("proton-breaker-mid-response", messages);
    apply(&store, deletes_of("a", 1, 51), true);
    let emptied = format!("proton-{ACCOUNT}-1");

    // The user keeps the first event between the two chunks of a
    // response deleting 51 Inbox messages: the 30 already recorded are
    // not a pass of their own.
    apply(&store, deletes_of("m", 1, 30), false);
    let kept = resolve(&store, &emptied, BreakerResolution::Keep).unwrap();
    assert_eq!(kept, Classified::default());
    assert_eq!(states(&store, "m1"), pending());

    let last = apply(&store, deletes_of("m", 31, 51), true);
    assert_eq!(last.breaker.opened, 1);
    assert_eq!(
        events(&store)[1].3,
        r#"{"disappeared":51,"mailbox_messages":90}"#
    );
}

#[test]
fn deletes_in_no_folder_open_an_event_without_a_mailbox() {
    let (_scratch, store) = listed("proton-breaker-no-folder", ids("n", 50, WORK));
    let applied = apply(&store, deletes_of("n", 1, 50), true);
    assert_eq!(
        applied.breaker,
        Classified {
            applied: 50,
            explained: 0,
            opened: 0
        }
    );
    assert_eq!(states(&store, "n40"), vanished());
    assert!(events(&store).is_empty());

    // Above the threshold, an event opens with no mailbox and no size.
    let (_scratch, store) = listed("proton-breaker-no-folder-cap", ids("n", 51, WORK));
    let applied = apply(&store, deletes_of("n", 1, 51), true);
    assert_eq!(applied.breaker.opened, 1);
    assert_eq!(
        events(&store),
        [(
            format!("proton-{ACCOUNT}-1"),
            "bulk_disappearance".to_owned(),
            "open".to_owned(),
            r#"{"disappeared":51,"mailbox_messages":null}"#.to_owned()
        )]
    );
    let no_mailbox: i64 = reading(&store, |tx| {
        Ok(tx
            .query_row(
                "SELECT COUNT(*) FROM breaker_events WHERE mailbox_id IS NULL",
                [],
                |row| row.get(0),
            )
            .unwrap())
    });
    assert_eq!(no_mailbox, 1);
    assert_eq!(states(&store, "n1"), pending());
}

/// The current occurrence ids of `id`'s message, ascending.
fn occurrence_ids(store: &Store, id: &str) -> Vec<i64> {
    let id = id.to_owned();
    reading(store, move |tx| {
        let mut statement = tx
            .prepare(
                "SELECT o.occurrence_id FROM occurrences o
                 JOIN logical_messages l ON l.message_id = o.message_id
                 WHERE l.provider_key = ?1 AND o.state IN ('present', 'vanish_pending')
                 ORDER BY o.occurrence_id",
            )
            .unwrap();
        let rows = statement.query_map(params![id], |row| row.get(0)).unwrap();
        Ok(rows.map(Result::unwrap).collect())
    })
}

/// Insert an intent directly, as M5's planner will (M3 creates only
/// read and star intents, so the breaker's Explained class is tested
/// with rows written here). `state` is `done` unless a test says
/// otherwise.
fn insert_intent(
    store: &Store,
    account_id: &str,
    intent_id: &str,
    op: &str,
    occurrence_ids: &[i64],
    args_json: &str,
    state: &str,
) {
    let target = serde_json::json!({"v": 1, "occurrence_ids": occurrence_ids}).to_string();
    let (intent_id, account_id, op, args_json, state) = (
        intent_id.to_owned(),
        account_id.to_owned(),
        op.to_owned(),
        args_json.to_owned(),
        state.to_owned(),
    );
    write(store, move |tx| {
        tx.execute(
            "INSERT INTO intents (intent_id, account_id, config_generation, op, target_json,
             args_json, preconditions_json, state, attempts, idempotency_key, origin,
             created_at, updated_at)
             VALUES (?1, ?2, (SELECT config_generation FROM accounts WHERE account_id = ?2),
                     ?3, ?4, ?5, '{\"v\":1}', ?6, 0, ?1, 'user', 0, 0)",
            params![intent_id, account_id, op, target, args_json, state],
        )
        .unwrap();
        Ok(())
    })
    .unwrap();
}

/// A done `delete_to_trash` intent naming `id`'s current occurrences.
fn explained_delete(store: &Store, intent_id: &str, id: &str) {
    let occurrences = occurrence_ids(store, id);
    insert_intent(
        store,
        ACCOUNT,
        intent_id,
        "delete_to_trash",
        &occurrences,
        "{\"v\":1}",
        "done",
    );
}

/// A second Proton account, for the same-account rule.
fn other_account(store: &Store) -> &'static str {
    const OTHER: &str = "00000000-0000-4000-8000-0000000000e3";
    write(store, |tx| {
        tx.execute(
            "INSERT INTO accounts (account_id, kind, provider, display_name, state,
             config_generation, sort_order, created_at)
             VALUES (?1, 'proton', 'proton_api', 'Other', 'active', 1, 2, 0)",
            params![OTHER],
        )
        .unwrap();
        Ok(())
    })
    .unwrap();
    OTHER
}

/// A mailbox whose deletes are all explained opens nothing: 60 in
/// Inbox, above the threshold, apply and never count.
#[test]
fn explained_deletes_apply_without_counting_toward_the_thresholds() {
    let (_scratch, store) = listed("proton-breaker-explained", ids("m", 100, "0"));
    for n in 1..=60 {
        explained_delete(&store, &format!("d{n}"), &format!("m{n}"));
    }
    let gone: Vec<String> = (1..=60).map(|n| format!("m{n}")).collect();
    let gone: Vec<&str> = gone.iter().map(String::as_str).collect();
    let applied = apply(&store, deletes(&gone), true);
    assert_eq!(
        applied.breaker,
        Classified {
            applied: 60,
            explained: 60,
            opened: 0
        }
    );
    for n in 1..=60 {
        assert_eq!(states(&store, &format!("m{n}")), vanished());
    }
    assert_eq!(states(&store, "m61"), vec!["present"; 2]);
    assert!(events(&store).is_empty());
    assert_eq!(recorded(&store), 0);
}

/// A `pending` intent explains nothing: 51 deletes in Inbox still open
/// an event, and the intent's message waits with the rest.
#[test]
fn a_pending_intent_explains_nothing() {
    let (_scratch, store) = listed("proton-breaker-pending", ids("m", 100, "0"));
    let occurrences = occurrence_ids(&store, "m1");
    insert_intent(
        &store,
        ACCOUNT,
        "move-1",
        "move",
        &occurrences,
        "{\"v\":1,\"to_mailbox_id\":6}",
        "pending",
    );
    let gone: Vec<String> = (1..=51).map(|n| format!("m{n}")).collect();
    let gone: Vec<&str> = gone.iter().map(String::as_str).collect();
    let applied = apply(&store, deletes(&gone), true);
    assert_eq!(
        applied.breaker,
        Classified {
            applied: 0,
            explained: 0,
            opened: 1
        }
    );
    assert_eq!(states(&store, "m1"), pending());
    assert_eq!(
        events(&store)[0].3,
        r#"{"disappeared":51,"mailbox_messages":100}"#
    );
}

/// A done intent naming another message's occurrence, or belonging to
/// another account, explains nothing; a `set_flags` intent explains
/// nothing either.
#[test]
fn only_a_done_move_or_trash_intent_for_the_same_message_explains() {
    // m1's intent, m2..m52 deleted: 51 unexplained.
    let (_scratch, store) = listed("proton-breaker-other-occurrence", ids("m", 100, "0"));
    let occurrences = occurrence_ids(&store, "m1");
    insert_intent(
        &store,
        ACCOUNT,
        "d1",
        "delete_to_trash",
        &occurrences,
        "{\"v\":1}",
        "done",
    );
    let gone: Vec<String> = (2..=52).map(|n| format!("m{n}")).collect();
    let gone: Vec<&str> = gone.iter().map(String::as_str).collect();
    let applied = apply(&store, deletes(&gone), true);
    assert_eq!(applied.breaker.opened, 1);
    assert_eq!(applied.breaker.explained, 0);
    assert_eq!(states(&store, "m1"), vec!["present"; 2]);

    // Another account's intent names m1's occurrences.
    let (_scratch, store) = listed("proton-breaker-other-account", ids("m", 100, "0"));
    let other = other_account(&store);
    let occurrences = occurrence_ids(&store, "m1");
    insert_intent(
        &store,
        other,
        "d1",
        "move",
        &occurrences,
        "{\"v\":1,\"to_mailbox_id\":6}",
        "done",
    );
    let gone: Vec<String> = (1..=51).map(|n| format!("m{n}")).collect();
    let gone: Vec<&str> = gone.iter().map(String::as_str).collect();
    let applied = apply(&store, deletes(&gone), true);
    assert_eq!(applied.breaker.opened, 1);
    assert_eq!(applied.breaker.explained, 0);

    // A done set_flags intent is not an explanation.
    let (_scratch, store) = listed("proton-breaker-set-flags", ids("m", 100, "0"));
    let occurrences = occurrence_ids(&store, "m1");
    insert_intent(
        &store,
        ACCOUNT,
        "f1",
        "set_flags",
        &occurrences,
        "{\"v\":1,\"add\":[\"\\Seen\"],\"remove\":[]}",
        "done",
    );
    let gone: Vec<String> = (1..=51).map(|n| format!("m{n}")).collect();
    let gone: Vec<&str> = gone.iter().map(String::as_str).collect();
    let applied = apply(&store, deletes(&gone), true);
    assert_eq!(applied.breaker.opened, 1);
    assert_eq!(applied.breaker.explained, 0);
}

/// Explained and unexplained deletes in one mailbox count only the
/// unexplained toward the threshold: 30 explained plus 50 open
/// nothing; 30 explained plus 51 open one event holding 51.
#[test]
fn a_mix_counts_only_the_unexplained() {
    let (_scratch, store) = listed("proton-breaker-mix", ids("m", 100, "0"));
    for n in 1..=30 {
        explained_delete(&store, &format!("d{n}"), &format!("m{n}"));
    }
    let gone: Vec<String> = (1..=80).map(|n| format!("m{n}")).collect();
    let gone: Vec<&str> = gone.iter().map(String::as_str).collect();
    let applied = apply(&store, deletes(&gone), true);
    assert_eq!(
        applied.breaker,
        Classified {
            applied: 80,
            explained: 30,
            opened: 0
        }
    );
    for n in 1..=80 {
        assert_eq!(states(&store, &format!("m{n}")), vanished());
    }
    assert!(events(&store).is_empty());

    let (_scratch, store) = listed("proton-breaker-mix-breach", ids("m", 100, "0"));
    for n in 1..=30 {
        explained_delete(&store, &format!("d{n}"), &format!("m{n}"));
    }
    let gone: Vec<String> = (1..=81).map(|n| format!("m{n}")).collect();
    let gone: Vec<&str> = gone.iter().map(String::as_str).collect();
    let applied = apply(&store, deletes(&gone), true);
    assert_eq!(
        applied.breaker,
        Classified {
            applied: 30,
            explained: 30,
            opened: 1
        }
    );
    // The 30 explained are in the mailbox's count before the pass.
    assert_eq!(
        events(&store)[0].3,
        r#"{"disappeared":51,"mailbox_messages":100}"#
    );
    assert_eq!(states(&store, "m1"), vanished());
    assert_eq!(states(&store, "m31"), pending());
}

mod refresh;
