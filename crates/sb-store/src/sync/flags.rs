//! Flag sweeps (spec/04 "Sync loop" step 5): the flags one mailbox's
//! `UID FETCH 1:* (UID FLAGS)` reported, applied to the mailbox's
//! current occurrences in the epoch they were read in. A flag a
//! pending or in-flight local `set_flags` intent covers is left alone
//! (spec/04 "Flag conflicts"): the local effect is not confirmed by
//! the server yet, and the first sweep after the intent is `done`
//! wins. A row whose UID has no current occurrence changes nothing:
//! step 3 fetches those headers, flags included. Nothing here decides
//! that a message is gone; that is the inventory's (step 6).

use std::collections::{BTreeMap, BTreeSet};

use rusqlite::{OptionalExtension, Transaction, params};

use super::headers::{MAX_HEADER_BATCH, MAX_HEADER_BATCH_BYTES, SyncedFlags, keywords_json};
use crate::schema::classify;
use crate::{StoreError, Timestamp, list_rows};

/// spec/03: one sweep batch holds at most 250 rows ...
pub const MAX_FLAG_SWEEP_ROWS: usize = MAX_HEADER_BATCH;
/// ... and at most 2 MB of changes per transaction, the same
/// background-write budget header batches use.
pub const MAX_FLAG_SWEEP_BYTES: usize = MAX_HEADER_BATCH_BYTES;
/// A conservative charge per swept row for its occurrence and list
/// rows, besides its own keywords.
const FLAG_ROW_OVERHEAD: usize = 512;

/// One swept row: a UID and the flags the server reported for it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SweptFlags {
    /// The occurrence's UID within the sweep's epoch; never zero.
    pub uid: u32,
    /// The flags as the server spelled them, mapped to the columns.
    pub flags: SyncedFlags,
}

/// What one sweep batch wrote.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct FlagSweepStats {
    /// Current occurrences whose flags changed.
    pub updated: usize,
    /// Current occurrences whose flags already matched the server's.
    pub unchanged: usize,
    /// Rows whose UID has no current occurrence: step 3 fetches them.
    pub unknown: usize,
    /// Flag columns a pending or in-flight local intent held back.
    pub held: usize,
}

/// The mailbox states a sweep may write into; `new` has no occurrence
/// yet, `epoch_changed` waits for the epoch-change step and `gone` is
/// not selectable.
const SYNCING_STATES: [&str; 2] = ["backfilling", "synced"];

/// One current occurrence's flags as stored.
struct Stored {
    occurrence_id: i64,
    seen: bool,
    flagged: bool,
    answered: bool,
    draft: bool,
    deleted: bool,
    keywords: String,
}

/// Apply one mailbox's swept flags to its current occurrences
/// (spec/04 step 5), in the caller's writer transaction. Any failure
/// leaves nothing: returning `Err` from the writer closure rolls the
/// batch back.
///
/// `NotFound` for a mailbox not of `account_id`; `Conflict` when the
/// mailbox is not syncing (`new`, `epoch_changed`, `gone`) or its epoch
/// is not the sweep's; `InvalidInput` for a zero UIDVALIDITY, an
/// oversized batch, or a zero or repeated UID.
pub fn apply_flag_sweep(
    tx: &Transaction,
    account_id: &str,
    mailbox_id: i64,
    uidvalidity: u32,
    rows: &[SweptFlags],
    now: Timestamp,
) -> Result<FlagSweepStats, StoreError> {
    let mut remaining = preflight(rows)?;
    if uidvalidity == 0 {
        return Err(invalid("UIDVALIDITY is never zero"));
    }
    guard_mailbox(tx, account_id, mailbox_id, uidvalidity)?;
    let held = held_flags(tx, account_id)?;

    let mut stats = FlagSweepStats::default();
    let mut changed = BTreeSet::new();
    for row in rows {
        let Some(stored) = current_occurrence(tx, mailbox_id, uidvalidity, row.uid)? else {
            stats.unknown += 1;
            continue;
        };
        let covers = held.get(&stored.occurrence_id);
        let swept = &row.flags;
        let (mut seen, mut flagged, mut answered, mut draft, mut deleted) = (
            swept.seen,
            swept.flagged,
            swept.answered,
            swept.draft,
            swept.deleted,
        );
        // A covered flag keeps what the local intent wrote; the sweep
        // counts the columns it held back from a server change.
        let mut held_columns = 0;
        for (name, stored_value, next) in [
            ("\\seen", stored.seen, &mut seen),
            ("\\flagged", stored.flagged, &mut flagged),
            ("\\answered", stored.answered, &mut answered),
            ("\\draft", stored.draft, &mut draft),
            ("\\deleted", stored.deleted, &mut deleted),
        ] {
            if covers.is_some_and(|names| names.contains(name)) {
                held_columns += usize::from(*next != stored_value);
                *next = stored_value;
            }
        }
        stats.held += held_columns;
        let keywords = keywords_json(&swept.keywords);
        let differs = seen != stored.seen
            || flagged != stored.flagged
            || answered != stored.answered
            || draft != stored.draft
            || deleted != stored.deleted
            || keywords != stored.keywords;
        if !differs {
            stats.unchanged += 1;
            continue;
        }
        tx.execute(
            "UPDATE occurrences
             SET f_seen = ?2, f_flagged = ?3, f_answered = ?4, f_draft = ?5, f_deleted = ?6,
                 keywords = ?7, last_seen_at = ?8
             WHERE occurrence_id = ?1",
            params![
                stored.occurrence_id,
                seen,
                flagged,
                answered,
                draft,
                deleted,
                keywords,
                now.as_millis(),
            ],
        )
        .map_err(|e| classify(e, "apply a swept flag row"))?;
        changed.insert(stored.occurrence_id);
        stats.updated += 1;
    }

    // One generation per batch that changed what lists show (spec/02).
    if list_rows::refresh_priced(tx, &changed, &mut |bytes| {
        remaining = remaining
            .checked_sub(bytes)
            .ok_or_else(|| invalid("a flag sweep's list rows exceed the write budget"))?;
        Ok(())
    })? {
        list_rows::advance_generation(tx)?;
    }
    Ok(stats)
}

/// Check the batch's shape and charge it against the budget before
/// any write; the rest is left for list rows.
fn preflight(rows: &[SweptFlags]) -> Result<usize, StoreError> {
    if rows.len() > MAX_FLAG_SWEEP_ROWS {
        return Err(invalid(&format!(
            "a flag sweep batch holds at most {MAX_FLAG_SWEEP_ROWS} rows"
        )));
    }
    let mut uids = BTreeSet::new();
    let mut charged: usize = 0;
    for row in rows {
        if row.uid == 0 || !uids.insert(row.uid) {
            return Err(invalid(
                "a flag sweep batch's UIDs are nonzero and distinct",
            ));
        }
        let keywords: usize = row.flags.keywords.iter().map(String::len).sum();
        charged = charged
            .saturating_add(FLAG_ROW_OVERHEAD)
            .saturating_add(keywords);
    }
    MAX_FLAG_SWEEP_BYTES
        .checked_sub(charged)
        .ok_or_else(|| invalid("a flag sweep batch exceeds the write budget"))
}

/// The mailbox must be the account's, syncing, and in the sweep's
/// epoch: flags read under another epoch belong to other occurrences.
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
        .map_err(|e| classify(e, "read a swept mailbox"))?
        .ok_or_else(|| StoreError::not_found(format!("mailbox {mailbox_id}")))?;
    let (stored, state) = row;
    if !SYNCING_STATES.contains(&state.as_str()) {
        return Err(StoreError::conflict(format!(
            "mailbox {mailbox_id} is {state}, not syncing"
        )));
    }
    if stored != Some(i64::from(uidvalidity)) {
        return Err(StoreError::conflict(
            "the sweep's epoch is not the mailbox's",
        ));
    }
    Ok(())
}

/// The current occurrence at a locator in the epoch, with its flags.
fn current_occurrence(
    tx: &Transaction,
    mailbox_id: i64,
    uidvalidity: u32,
    uid: u32,
) -> Result<Option<Stored>, StoreError> {
    tx.query_row(
        "SELECT occurrence_id, f_seen, f_flagged, f_answered, f_draft, f_deleted, keywords
         FROM occurrences
         WHERE mailbox_id = ?1 AND uidvalidity = ?2 AND uid = ?3
           AND state IN ('present', 'vanish_pending')",
        params![mailbox_id, i64::from(uidvalidity), i64::from(uid)],
        |row| {
            Ok(Stored {
                occurrence_id: row.get(0)?,
                seen: row.get(1)?,
                flagged: row.get(2)?,
                answered: row.get(3)?,
                draft: row.get(4)?,
                deleted: row.get(5)?,
                keywords: row.get(6)?,
            })
        },
    )
    .optional()
    .map_err(|e| classify(e, "read a swept occurrence"))
}

/// The flags the account's pending and in-flight `set_flags` intents
/// cover, by occurrence (spec/04 "Flag conflicts"). Names are compared
/// case-insensitively, as IMAP compares system flags.
fn held_flags(
    tx: &Transaction,
    account_id: &str,
) -> Result<BTreeMap<i64, BTreeSet<String>>, StoreError> {
    let read = |e| classify(e, "read the account's pending flag intents");
    let mut statement = tx
        .prepare(
            "SELECT j.value, i.args_json FROM intents i,
             json_each(i.target_json, '$.occurrence_ids') j
             WHERE i.account_id = ?1 AND i.op = 'set_flags'
               AND i.state IN ('pending', 'in_flight')",
        )
        .map_err(read)?;
    let rows = statement
        .query_map(params![account_id], |row| {
            Ok((row.get::<_, i64>(0)?, row.get::<_, String>(1)?))
        })
        .map_err(read)?;
    let mut held: BTreeMap<i64, BTreeSet<String>> = BTreeMap::new();
    for row in rows {
        let (occurrence_id, args) = row.map_err(read)?;
        for name in flag_names(&args) {
            held.entry(occurrence_id).or_default().insert(name);
        }
    }
    Ok(held)
}

/// The flag names one intent's `args_json` changes, lowercased
/// (spec/02's Payloads: `{"v":1,"add":[…],"remove":[…]}`). A payload
/// that is not that shape covers nothing.
fn flag_names(args: &str) -> Vec<String> {
    let Ok(value) = serde_json::from_str::<serde_json::Value>(args) else {
        return Vec::new();
    };
    ["add", "remove"]
        .into_iter()
        .filter_map(|key| value.get(key)?.as_array().cloned())
        .flatten()
        .filter_map(|name| Some(name.as_str()?.to_ascii_lowercase()))
        .collect()
}

fn invalid(message: &str) -> StoreError {
    StoreError::InvalidInput {
        message: message.to_owned(),
    }
}
