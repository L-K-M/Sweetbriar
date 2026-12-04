//! Epoch changes and the identity re-check (spec/04 "Epoch changes"
//! and "Sync loop" step 7).
//!
//! A mailbox whose UIDVALIDITY moved is resolved here: its old
//! occurrences become `epoch_stale`, the intents that targeted them are
//! quarantined (`epoch_change`), and the mailbox resyncs as new, so
//! step 3 re-fetches it from UID 1 and groups the new occurrences by
//! provider key onto the same logical messages. An epoch change on more
//! than one mailbox at once records one `breaker_event` of kind
//! `epoch_change`.
//!
//! The identity re-check reads each existing UID's provider id, which
//! steps 3 and 5 never do, so a UID reused below `uidnext` would
//! otherwise go unseen. A mismatch takes step 3's UID-reuse path and
//! quarantines the intents on the old occurrence (`ambiguous_match`).

use std::collections::BTreeSet;

use rusqlite::{OptionalExtension, Transaction, params};

use crate::intents::{QuarantineReason, quarantine_intent};
use crate::schema::classify;
use crate::{StoreError, Timestamp, list_rows};

/// What resolving one mailbox's epoch change did.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct EpochChangeStats {
    /// Occurrences of the old epoch, now `epoch_stale`.
    pub stale: usize,
    /// Intents targeting them, now quarantined (`epoch_change`).
    pub quarantined: usize,
}

/// What one identity re-check found.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct IdentityCheckStats {
    /// UIDs whose provider id no longer matches their occurrence; step
    /// 3 fetches their headers again.
    pub mismatched: usize,
    /// Occurrences superseded by the reuse.
    pub superseded: usize,
    /// Intents on them, now quarantined (`ambiguous_match`).
    pub quarantined: usize,
}

/// Resolve one mailbox's epoch change (spec/04 "Epoch changes" steps 1
/// and 2): every current occurrence of the old epoch becomes
/// `epoch_stale`, every pending or in-flight intent targeting one of
/// them is quarantined with `epoch_change`, and the mailbox adopts the
/// new epoch with no checkpoint, so the next pass fetches it from UID
/// 1. Quarantined intents are never resumed automatically.
///
/// `NotFound` for a mailbox not of `account_id`; `Conflict` when the
/// mailbox is not in `epoch_changed`; `InvalidInput` for a zero
/// UIDVALIDITY.
pub fn resolve_epoch_change(
    tx: &Transaction,
    account_id: &str,
    mailbox_id: i64,
    uidvalidity: u32,
    now: Timestamp,
) -> Result<EpochChangeStats, StoreError> {
    if uidvalidity == 0 {
        return Err(invalid("UIDVALIDITY is never zero"));
    }
    let state: String = tx
        .query_row(
            "SELECT sync_state FROM mailboxes WHERE mailbox_id = ?1 AND account_id = ?2",
            params![mailbox_id, account_id],
            |row| row.get(0),
        )
        .optional()
        .map_err(|e| classify(e, "read an epoch-changed mailbox"))?
        .ok_or_else(|| StoreError::not_found(format!("mailbox {mailbox_id}")))?;
    if state != "epoch_changed" {
        return Err(StoreError::conflict(format!(
            "mailbox {mailbox_id} is {state}, not epoch_changed"
        )));
    }

    let mut stats = EpochChangeStats::default();
    let mut changed = BTreeSet::new();
    let occurrences: Vec<i64> = {
        let read = |e| classify(e, "read a mailbox's old-epoch occurrences");
        let mut statement = tx
            .prepare(
                "SELECT occurrence_id FROM occurrences
                 WHERE mailbox_id = ?1 AND state IN ('present', 'vanish_pending')",
            )
            .map_err(read)?;
        let rows = statement
            .query_map(params![mailbox_id], |row| row.get(0))
            .map_err(read)?;
        rows.collect::<Result<_, _>>().map_err(read)?
    };
    for occurrence_id in &occurrences {
        tx.execute(
            "UPDATE occurrences SET state = 'epoch_stale' WHERE occurrence_id = ?1",
            params![occurrence_id],
        )
        .map_err(|e| classify(e, "mark an occurrence epoch-stale"))?;
        tx.execute(
            "DELETE FROM imap_disappearances WHERE occurrence_id = ?1",
            params![occurrence_id],
        )
        .map_err(|e| classify(e, "forget an epoch-stale disappearance"))?;
        changed.insert(*occurrence_id);
    }
    stats.stale = occurrences.len();
    stats.quarantined = quarantine_targeting(
        tx,
        account_id,
        &occurrences,
        QuarantineReason::EpochChange,
        now,
    )?;

    tx.execute(
        "UPDATE mailboxes SET uidvalidity = ?2, uidnext = NULL, sync_state = 'backfilling',
             revision = revision + 1
         WHERE mailbox_id = ?1",
        params![mailbox_id, i64::from(uidvalidity)],
    )
    .map_err(|e| classify(e, "adopt a mailbox's new epoch"))?;

    if list_rows::refresh_priced(tx, &changed, &mut |_| Ok(()))? {
        list_rows::advance_generation(tx)?;
    }
    Ok(stats)
}

/// Apply one mailbox's identity re-check (spec/04 step 7): each
/// `(uid, provider key)` pair the server reported is compared with the
/// current occurrence at that locator. A different key means the UID
/// was reused below `uidnext`: the old occurrence is superseded, its
/// intents are quarantined (`ambiguous_match`), and the caller fetches
/// that UID's headers again, which inserts the new occurrence.
/// A UID without a current occurrence is left to step 3's backfill.
///
/// `NotFound` for a mailbox not of `account_id`; `InvalidInput` for a
/// zero UIDVALIDITY or a zero UID.
pub fn apply_identity_check(
    tx: &Transaction,
    account_id: &str,
    mailbox_id: i64,
    uidvalidity: u32,
    rows: &[(u32, Option<String>)],
    now: Timestamp,
) -> Result<IdentityCheckStats, StoreError> {
    if uidvalidity == 0 {
        return Err(invalid("UIDVALIDITY is never zero"));
    }
    let mut stats = IdentityCheckStats::default();
    let mut changed = BTreeSet::new();
    for (uid, observed) in rows {
        if *uid == 0 {
            return Err(invalid("a swept UID is never zero"));
        }
        let bound: Option<(i64, Option<String>)> = tx
            .query_row(
                "SELECT o.occurrence_id, lm.provider_key
                 FROM occurrences o JOIN logical_messages lm ON lm.message_id = o.message_id
                 WHERE o.mailbox_id = ?1 AND o.uidvalidity = ?2 AND o.uid = ?3
                   AND o.state IN ('present', 'vanish_pending')",
                params![mailbox_id, i64::from(uidvalidity), i64::from(*uid)],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()
            .map_err(|e| classify(e, "read a re-checked occurrence"))?;
        let Some((occurrence_id, stored)) = bound else {
            continue;
        };
        if stored == *observed {
            continue;
        }
        tx.execute(
            "UPDATE occurrences SET state = 'superseded', last_seen_at = ?2
             WHERE occurrence_id = ?1",
            params![occurrence_id, now.as_millis()],
        )
        .map_err(|e| classify(e, "supersede a reused UID"))?;
        tx.execute(
            "DELETE FROM imap_disappearances WHERE occurrence_id = ?1",
            params![occurrence_id],
        )
        .map_err(|e| classify(e, "forget a superseded disappearance"))?;
        stats.quarantined += quarantine_targeting(
            tx,
            account_id,
            &[occurrence_id],
            QuarantineReason::AmbiguousMatch,
            now,
        )?;
        changed.insert(occurrence_id);
        stats.superseded += 1;
        stats.mismatched += 1;
    }
    if list_rows::refresh_priced(tx, &changed, &mut |_| Ok(()))? {
        list_rows::advance_generation(tx)?;
    }
    Ok(stats)
}

/// Record one `epoch_change` breaker event for an account whose epoch
/// changed on more than one mailbox at once (spec/04 "Epoch changes"
/// step 5). No occurrence is decided by it: the event tells the user
/// the server rebuilt its mailboxes.
pub fn open_epoch_change_event(
    tx: &Transaction,
    account_id: &str,
    mailboxes: &[i64],
    now: Timestamp,
) -> Result<Option<String>, StoreError> {
    if mailboxes.len() < 2 {
        return Ok(None);
    }
    let write = |e| classify(e, "open an epoch-change breaker event");
    let opened: i64 = tx
        .query_row(
            "SELECT COUNT(*) FROM breaker_events WHERE account_id = ?1",
            params![account_id],
            |row| row.get(0),
        )
        .map_err(write)?;
    let event_id = format!("imap-{account_id}-{}", opened + 1);
    let details = serde_json::json!({
        "disappeared": 0,
        "mailboxes": mailboxes,
    });
    tx.execute(
        "INSERT INTO breaker_events (event_id, account_id, mailbox_id, kind, details_json, state, created_at)
         VALUES (?1, ?2, NULL, 'epoch_change', ?3, 'open', ?4)",
        params![event_id, account_id, details.to_string(), now.as_millis()],
    )
    .map_err(write)?;
    Ok(Some(event_id))
}

/// Quarantine the account's pending and in-flight intents targeting
/// one occurrence (spec/04 step 4: a body that does not belong to the
/// message at its UID); answers how many.
pub fn quarantine_occurrence_intents(
    tx: &Transaction,
    account_id: &str,
    occurrence_id: i64,
    reason: QuarantineReason,
    now: Timestamp,
) -> Result<usize, StoreError> {
    quarantine_targeting(tx, account_id, &[occurrence_id], reason, now)
}

/// Quarantine the account's pending and in-flight intents that target
/// any of `occurrences`; answers how many. An occurrence no live
/// intent names contributes none.
fn quarantine_targeting(
    tx: &Transaction,
    account_id: &str,
    occurrences: &[i64],
    reason: QuarantineReason,
    now: Timestamp,
) -> Result<usize, StoreError> {
    if occurrences.is_empty() {
        return Ok(0);
    }
    let read = |e| classify(e, "read an occurrence's live intents");
    let mut statement = tx
        .prepare(
            "SELECT DISTINCT i.intent_id FROM intents i,
             json_each(i.target_json, '$.occurrence_ids') j
             WHERE i.account_id = ?1 AND i.state IN ('pending', 'in_flight')
               AND j.value IN (SELECT value FROM json_each(?2))",
        )
        .map_err(read)?;
    let ids = serde_json::Value::from(occurrences.to_vec()).to_string();
    let rows = statement
        .query_map(params![account_id, ids], |row| row.get::<_, String>(0))
        .map_err(read)?;
    let mut quarantined = 0;
    for row in rows {
        let intent_id = row.map_err(read)?;
        quarantine_intent(tx, &intent_id, reason, now.as_millis())?;
        quarantined += 1;
    }
    Ok(quarantined)
}

fn invalid(message: &str) -> StoreError {
    StoreError::InvalidInput {
        message: message.to_owned(),
    }
}
