//! The inventory and the breaker (spec/04 "Sync loop" step 6 and "The
//! breaker"): one mailbox's complete UID list, compared with its
//! stored occurrences. A `present` occurrence the server no longer
//! lists becomes `vanish_pending`; only a second complete inventory
//! decides it, through the breaker. An incomplete observation decides
//! nothing.
//!
//! The breaker classes are spec/04's: a disappearance this client's
//! `done` `move` or `delete_to_trash` explains applies without counting
//! (Explained); one whose message reappeared in another mailbox applies
//! as a move; any other is unexplained and meets the thresholds. While
//! an account has an `open` event its disappearances are recorded but
//! not classified, and the user resolves the event with Accept or Keep.

use std::collections::{BTreeMap, BTreeSet, HashSet};

use rusqlite::{OptionalExtension, Transaction, params};

use crate::proton::breaker::{BreakerResolution, Classified, breach, explaining_occurrences};
use crate::schema::classify;
use crate::{StoreError, Timestamp, list_rows};

/// The mailbox states an inventory may write into; a `new`,
/// `epoch_changed` or `gone` mailbox has no current occurrences to
/// compare.
const SYNCING_STATES: [&str; 2] = ["backfilling", "synced"];

/// What one inventory did.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct InventoryStats {
    /// `present` occurrences the server no longer lists, now
    /// `vanish_pending`.
    pub withheld: usize,
    /// `vanish_pending` occurrences the server lists again, back to
    /// `present`, and the `vanished` ones `revive` brought back.
    pub reappeared: usize,
    /// Occurrences a second inventory decided and applied: now
    /// `vanished`.
    pub classified: usize,
    /// Of those, the ones a `done` intent explained.
    pub explained: usize,
    /// Breaker events opened.
    pub opened: usize,
}

/// One stored occurrence of the mailbox, as the inventory compares it.
struct Stored {
    occurrence_id: i64,
    uid: u32,
    state: String,
    message_id: i64,
}

/// Compare one mailbox's complete UID list with its stored occurrences
/// (spec/04 step 6), in the caller's writer transaction. The caller
/// passes the list of a **complete** sweep only: an incomplete
/// observation must never count as a disappearance.
///
/// `NotFound` for a mailbox not of `account_id`; `Conflict` when the
/// mailbox is not syncing or its epoch is not the inventory's;
/// `InvalidInput` for a zero UIDVALIDITY.
pub fn record_inventory(
    tx: &Transaction,
    account_id: &str,
    mailbox_id: i64,
    uidvalidity: u32,
    server_uids: &[u32],
    now: Timestamp,
) -> Result<InventoryStats, StoreError> {
    if uidvalidity == 0 {
        return Err(invalid("UIDVALIDITY is never zero"));
    }
    guard_mailbox(tx, account_id, mailbox_id, uidvalidity)?;
    let server: HashSet<u32> = server_uids.iter().copied().collect();
    let stored = stored_occurrences(tx, mailbox_id, uidvalidity)?;
    let uidnext: Option<i64> = tx
        .query_row(
            "SELECT uidnext FROM mailboxes WHERE mailbox_id = ?1",
            params![mailbox_id],
            |row| row.get(0),
        )
        .map_err(|e| classify(e, "read a mailbox's checkpoint"))?;

    let mut stats = InventoryStats::default();
    let mut unknown = server.clone();
    for row in &stored {
        unknown.remove(&row.uid);
    }
    // A UID from the checkpoint on is new, and no mailbox held it yet.
    unknown.retain(|uid| uidnext.is_some_and(|next| i64::from(*uid) < next));
    // What the message list has to follow (spec/02): only `present`
    // occurrences have a row.
    let mut changed = BTreeSet::new();
    if !unknown.is_empty() {
        changed = revive(tx, mailbox_id, uidvalidity, unknown)?;
        stats.reappeared += changed.len();
    }
    let mut undecided: Vec<(i64, i64)> = Vec::new();
    let mut touched_events: BTreeSet<String> = BTreeSet::new();
    for row in stored {
        if server.contains(&row.uid) {
            if row.state == "vanish_pending" {
                // The message is back: the disappearance is forgotten
                // (spec/04 "The breaker").
                reappear(tx, row.occurrence_id, &mut touched_events)?;
                changed.insert(row.occurrence_id);
                stats.reappeared += 1;
            }
            continue;
        }
        if row.state == "present" {
            tx.execute(
                "UPDATE occurrences SET state = 'vanish_pending' WHERE occurrence_id = ?1",
                params![row.occurrence_id],
            )
            .map_err(|e| classify(e, "withhold a disappeared occurrence"))?;
            tx.execute(
                "INSERT INTO imap_disappearances (occurrence_id, account_id, mailbox_id)
                 VALUES (?1, ?2, ?3) ON CONFLICT (occurrence_id) DO NOTHING",
                params![row.occurrence_id, account_id, mailbox_id],
            )
            .map_err(|e| classify(e, "record a disappeared occurrence"))?;
            changed.insert(row.occurrence_id);
            stats.withheld += 1;
            continue;
        }
        // Already `vanish_pending` and still missing: a second complete
        // inventory, which the breaker decides.
        undecided.push((row.occurrence_id, row.message_id));
    }
    for event_id in &touched_events {
        clear_event(tx, event_id, now)?;
    }
    if list_rows::refresh_priced(tx, &changed, &mut |_| Ok(()))? {
        list_rows::advance_generation(tx)?;
    }
    // Coverage (spec/04): the UIDs this complete inventory reported
    // below the checkpoint, which the next one compares with what is
    // stored.
    let listed = server
        .iter()
        .filter(|uid| uidnext.is_none_or(|next| i64::from(**uid) < next))
        .count();
    tx.execute(
        "UPDATE mailboxes SET listed_uids = ?2 WHERE mailbox_id = ?1",
        params![mailbox_id, i64::try_from(listed).unwrap_or(i64::MAX)],
    )
    .map_err(|e| classify(e, "record a mailbox's listed UIDs"))?;

    if undecided.is_empty() || paused(tx, account_id)? {
        return Ok(stats);
    }
    let classified = decide(tx, account_id, &undecided, now)?;
    stats.classified = classified.applied;
    stats.explained = classified.explained;
    stats.opened = classified.opened;
    Ok(stats)
}

/// Resolve an IMAP account's breaker event with the user's choice
/// (spec/04 "While paused"): Accept applies the disappearances it
/// holds, Keep leaves them `vanish_pending`. Either lifts the pause,
/// and the account's undecided disappearances are classified next. An
/// event in another state is `Conflict`; an unknown one `NotFound`.
pub fn resolve_imap_breaker_event(
    tx: &Transaction,
    event_id: &str,
    choice: BreakerResolution,
    now: Timestamp,
) -> Result<Classified, StoreError> {
    let event: Option<(String, String)> = tx
        .query_row(
            "SELECT b.account_id, b.state FROM breaker_events b
             JOIN accounts a ON a.account_id = b.account_id
             WHERE b.event_id = ?1 AND a.kind = 'imap'",
            params![event_id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()
        .map_err(|e| classify(e, "read an IMAP breaker event"))?;
    let Some((account_id, state)) = event else {
        return Err(StoreError::not_found(format!(
            "IMAP breaker event {event_id}"
        )));
    };
    let allowed = match choice {
        BreakerResolution::Accept => state == "open" || state == "kept",
        BreakerResolution::Keep => state == "open",
    };
    if !allowed {
        return Err(StoreError::conflict(format!(
            "the breaker event is {state}"
        )));
    }
    let mut classified = Classified::default();
    if choice == BreakerResolution::Accept {
        let held: Vec<i64> = {
            let read = |e| classify(e, "read a breaker event's occurrences");
            let mut statement = tx
                .prepare("SELECT occurrence_id FROM imap_disappearances WHERE event_id = ?1")
                .map_err(read)?;
            let rows = statement
                .query_map(params![event_id], |row| row.get(0))
                .map_err(read)?;
            rows.collect::<Result<_, _>>().map_err(read)?
        };
        for occurrence_id in held {
            vanish(tx, occurrence_id)?;
            classified.applied += 1;
        }
    }
    tx.execute(
        "UPDATE breaker_events SET state = ?2, resolved_at = ?3 WHERE event_id = ?1",
        params![
            event_id,
            if choice == BreakerResolution::Accept {
                "accepted"
            } else {
                "kept"
            },
            now.as_millis()
        ],
    )
    .map_err(|e| classify(e, "resolve an IMAP breaker event"))?;

    // The pause is lifted: decide what it held back, and what the
    // event's own rows left undecided.
    let undecided = undecided_occurrences(tx, &account_id)?;
    if !undecided.is_empty() {
        let more = decide(tx, &account_id, &undecided, now)?;
        classified.applied += more.applied;
        classified.explained += more.explained;
        classified.opened += more.opened;
    }
    Ok(classified)
}

/// Decide the account's undecided disappearances: Explained and
/// single-folder moves apply without counting, the rest meet the
/// thresholds and open an event when they breach one.
fn decide(
    tx: &Transaction,
    account_id: &str,
    undecided: &[(i64, i64)],
    now: Timestamp,
) -> Result<Classified, StoreError> {
    let mut classified = Classified::default();
    let explaining = explaining_occurrences(tx, account_id)?;
    let mut unexplained: BTreeMap<i64, Vec<i64>> = BTreeMap::new();
    for &(occurrence_id, message_id) in undecided {
        if explaining.contains(&occurrence_id) {
            vanish(tx, occurrence_id)?;
            classified.explained += 1;
            classified.applied += 1;
            continue;
        }
        if moved_elsewhere(tx, occurrence_id, message_id)? {
            vanish(tx, occurrence_id)?;
            classified.applied += 1;
            continue;
        }
        let mailbox_id: i64 = tx
            .query_row(
                "SELECT mailbox_id FROM occurrences WHERE occurrence_id = ?1",
                params![occurrence_id],
                |row| row.get(0),
            )
            .map_err(|e| classify(e, "read a disappeared occurrence's mailbox"))?;
        unexplained
            .entry(mailbox_id)
            .or_default()
            .push(occurrence_id);
    }

    for (mailbox_id, occurrences) in unexplained {
        match breach(tx, Some(mailbox_id), occurrences.len(), 0)? {
            None => {
                for occurrence_id in &occurrences {
                    vanish(tx, *occurrence_id)?;
                }
                classified.applied += occurrences.len();
            }
            Some((kind, before)) => {
                open_event(tx, account_id, mailbox_id, kind, before, &occurrences, now)?;
                classified.opened += 1;
            }
        }
    }
    Ok(classified)
}

/// Apply one disappearance: the occurrence becomes `vanished` and its
/// record goes.
fn vanish(tx: &Transaction, occurrence_id: i64) -> Result<(), StoreError> {
    tx.execute(
        "UPDATE occurrences SET state = 'vanished'
         WHERE occurrence_id = ?1 AND state = 'vanish_pending'",
        params![occurrence_id],
    )
    .map_err(|e| classify(e, "apply an IMAP disappearance"))?;
    tx.execute(
        "DELETE FROM imap_disappearances WHERE occurrence_id = ?1",
        params![occurrence_id],
    )
    .map_err(|e| classify(e, "forget an applied IMAP disappearance"))?;
    Ok(())
}

/// The message is listed again: the occurrence is `present` again and
/// its disappearance forgotten. The event that held it, if any, is
/// checked for clearing afterwards.
fn reappear(
    tx: &Transaction,
    occurrence_id: i64,
    events: &mut BTreeSet<String>,
) -> Result<(), StoreError> {
    let held: Option<Option<String>> = tx
        .query_row(
            "DELETE FROM imap_disappearances WHERE occurrence_id = ?1 RETURNING event_id",
            params![occurrence_id],
            |row| row.get(0),
        )
        .optional()
        .map_err(|e| classify(e, "forget a reappeared IMAP occurrence"))?;
    tx.execute(
        "UPDATE occurrences SET state = 'present'
         WHERE occurrence_id = ?1 AND state = 'vanish_pending'",
        params![occurrence_id],
    )
    .map_err(|e| classify(e, "restore a reappeared IMAP occurrence"))?;
    if let Some(Some(event_id)) = held {
        events.insert(event_id);
    }
    Ok(())
}

/// Bring back the messages whose disappearance was applied and whose
/// UIDs, `listed`, the server lists again. A UID names one message for
/// as long as the epoch lasts (RFC 9051 2.3.1.1), so a second fetch
/// would only store the same message anew, without its tags and notes.
/// Bridge reuses UIDs; its messages are matched by their provider key
/// when the UID is fetched, so they are left to that. Returns the
/// occurrences brought back.
fn revive(
    tx: &Transaction,
    mailbox_id: i64,
    uidvalidity: u32,
    mut listed: HashSet<u32>,
) -> Result<BTreeSet<i64>, StoreError> {
    let read = |e| classify(e, "read a mailbox's vanished occurrences");
    let vanished: Vec<(i64, u32)> = {
        let mut statement = tx
            .prepare(
                "SELECT o.occurrence_id, o.uid FROM occurrences o
                 JOIN logical_messages lm ON lm.message_id = o.message_id
                 WHERE o.mailbox_id = ?1 AND o.uidvalidity = ?2 AND o.state = 'vanished'
                   AND lm.provider_key IS NULL
                 ORDER BY o.occurrence_id DESC",
            )
            .map_err(read)?;
        let rows = statement
            .query_map(params![mailbox_id, i64::from(uidvalidity)], |row| {
                Ok((row.get(0)?, row.get::<_, i64>(1)? as u32))
            })
            .map_err(read)?;
        rows.collect::<Result<_, _>>().map_err(read)?
    };

    let mut revived = BTreeSet::new();
    for (occurrence_id, uid) in vanished {
        if !listed.remove(&uid) {
            continue;
        }
        tx.execute(
            "UPDATE occurrences SET state = 'present' WHERE occurrence_id = ?1",
            params![occurrence_id],
        )
        .map_err(|e| classify(e, "bring back a vanished occurrence"))?;
        revived.insert(occurrence_id);
    }
    Ok(revived)
}

/// An `open` or `kept` event that holds no disappearance any more is
/// `cleared` (spec/04 "The breaker").
fn clear_event(tx: &Transaction, event_id: &str, now: Timestamp) -> Result<(), StoreError> {
    tx.execute(
        "UPDATE breaker_events SET state = 'cleared', resolved_at = ?2
         WHERE event_id = ?1 AND state IN ('open', 'kept')
           AND NOT EXISTS (SELECT 1 FROM imap_disappearances WHERE event_id = ?1)",
        params![event_id, now.as_millis()],
    )
    .map_err(|e| classify(e, "clear an IMAP breaker event"))?;
    Ok(())
}

/// Whether the account's destructive reconciliation is paused by an
/// `open` event.
fn paused(tx: &Transaction, account_id: &str) -> Result<bool, StoreError> {
    tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM breaker_events WHERE account_id = ?1 AND state = 'open')",
        params![account_id],
        |row| row.get(0),
    )
    .map_err(|e| classify(e, "read an account's open breaker events"))
}

/// Whether the disappeared occurrence's message is present in another
/// mailbox (spec/04's single-folder move).
fn moved_elsewhere(
    tx: &Transaction,
    occurrence_id: i64,
    message_id: i64,
) -> Result<bool, StoreError> {
    tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM occurrences o
                       WHERE o.message_id = ?1 AND o.state = 'present'
                         AND o.mailbox_id <> (SELECT mailbox_id FROM occurrences
                                              WHERE occurrence_id = ?2))",
        params![message_id, occurrence_id],
        |row| row.get(0),
    )
    .map_err(|e| classify(e, "check a message's other mailboxes"))
}

/// The account's undecided disappearances as `(occurrence_id,
/// message_id)`: recorded rows no event holds.
fn undecided_occurrences(
    tx: &Transaction,
    account_id: &str,
) -> Result<Vec<(i64, i64)>, StoreError> {
    let read = |e| classify(e, "read an account's undecided IMAP disappearances");
    let mut statement = tx
        .prepare(
            "SELECT d.occurrence_id, o.message_id FROM imap_disappearances d
             JOIN occurrences o ON o.occurrence_id = d.occurrence_id
             WHERE d.account_id = ?1 AND d.event_id IS NULL
             ORDER BY d.occurrence_id",
        )
        .map_err(read)?;
    let rows = statement
        .query_map(params![account_id], |row| Ok((row.get(0)?, row.get(1)?)))
        .map_err(read)?;
    rows.collect::<Result<Vec<_>, _>>().map_err(read)
}

/// The mailbox's current occurrences in the epoch.
fn stored_occurrences(
    tx: &Transaction,
    mailbox_id: i64,
    uidvalidity: u32,
) -> Result<Vec<Stored>, StoreError> {
    let read = |e| classify(e, "read a mailbox's current occurrences");
    let mut statement = tx
        .prepare(
            "SELECT occurrence_id, uid, state, message_id FROM occurrences
             WHERE mailbox_id = ?1 AND uidvalidity = ?2
               AND state IN ('present', 'vanish_pending')
             ORDER BY uid",
        )
        .map_err(read)?;
    let rows = statement
        .query_map(params![mailbox_id, i64::from(uidvalidity)], |row| {
            Ok(Stored {
                occurrence_id: row.get(0)?,
                uid: row.get::<_, i64>(1)? as u32,
                state: row.get(2)?,
                message_id: row.get(3)?,
            })
        })
        .map_err(read)?;
    rows.collect::<Result<Vec<_>, _>>().map_err(read)
}

/// The mailbox must be the account's, syncing, and in the inventory's
/// epoch.
fn guard_mailbox(
    tx: &Transaction,
    account_id: &str,
    mailbox_id: i64,
    uidvalidity: u32,
) -> Result<(), StoreError> {
    let row: (Option<i64>, String) = tx
        .query_row(
            "SELECT uidvalidity, sync_state FROM mailboxes
             WHERE mailbox_id = ?1 AND account_id = ?2",
            params![mailbox_id, account_id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()
        .map_err(|e| classify(e, "read an inventoried mailbox"))?
        .ok_or_else(|| StoreError::not_found(format!("mailbox {mailbox_id}")))?;
    let (stored, state) = row;
    if !SYNCING_STATES.contains(&state.as_str()) {
        return Err(StoreError::conflict(format!(
            "mailbox {mailbox_id} is {state}, not syncing"
        )));
    }
    if stored != Some(i64::from(uidvalidity)) {
        return Err(StoreError::conflict(
            "the inventory's epoch is not the mailbox's",
        ));
    }
    Ok(())
}

/// Open one event for a mailbox's disappearances and link them to it.
fn open_event(
    tx: &Transaction,
    account_id: &str,
    mailbox_id: i64,
    kind: &str,
    before: Option<usize>,
    occurrences: &[i64],
    now: Timestamp,
) -> Result<(), StoreError> {
    let write = |e| classify(e, "open an IMAP breaker event");
    let opened: i64 = tx
        .query_row(
            "SELECT COUNT(*) FROM breaker_events WHERE account_id = ?1",
            params![account_id],
            |row| row.get(0),
        )
        .map_err(write)?;
    let event_id = format!("imap-{account_id}-{}", opened + 1);
    let details = serde_json::json!({
        "disappeared": occurrences.len(),
        "mailbox_messages": before,
    });
    tx.execute(
        "INSERT INTO breaker_events (event_id, account_id, mailbox_id, kind, details_json, state, created_at)
         VALUES (?1, ?2, ?3, ?4, ?5, 'open', ?6)",
        params![
            event_id,
            account_id,
            mailbox_id,
            kind,
            details.to_string(),
            now.as_millis()
        ],
    )
    .map_err(write)?;
    for occurrence_id in occurrences {
        tx.execute(
            "UPDATE imap_disappearances SET event_id = ?1 WHERE occurrence_id = ?2",
            params![event_id, occurrence_id],
        )
        .map_err(write)?;
    }
    Ok(())
}

fn invalid(message: &str) -> StoreError {
    StoreError::InvalidInput {
        message: message.to_owned(),
    }
}
