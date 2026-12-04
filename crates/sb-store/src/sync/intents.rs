//! IMAP intents (spec/04 "Intents and the mutation matrix"): planning
//! one flag delta for the occurrences the user acted on, and claiming
//! the account's oldest runnable intent for its worker.
//!
//! An IMAP flag lives on the occurrence, so an intent targets exactly
//! the occurrence acted on; Proton's planner, which spreads one intent
//! over every occurrence of a message, stays its own.

use std::collections::BTreeSet;

use rusqlite::{OptionalExtension, Transaction, params};

use crate::intents::{FlagChange, IntentFlag, IntentOrigin, QuarantineReason};
use crate::list_rows;
use crate::schema::classify;
use crate::{StoreError, Timestamp};

/// What one claimed IMAP intent asks for.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ImapIntentAction {
    /// One flag delta on the target occurrence.
    Flags(FlagChange),
}

/// One claimed intent, with what the worker needs to run it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ClaimedImapIntent {
    pub intent_id: String,
    pub account_id: String,
    pub config_generation: i64,
    /// The occurrence the intent targets.
    pub occurrence_id: i64,
    pub action: ImapIntentAction,
    pub attempts: i64,
}

/// The occurrence an intent targets, as the worker acts on it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ImapIntentTarget {
    pub occurrence_id: i64,
    pub message_id: i64,
    pub mailbox_id: i64,
    pub remote_name: String,
    pub uidvalidity: u32,
    pub uid: u32,
    /// The occurrence's state; only `present` may be acted on.
    pub state: String,
    /// The message's provider key, for the `proton_bridge` live check.
    pub provider_key: Option<String>,
}

/// Plan one `set_flags` intent per occurrence, with the local effect,
/// in the caller's transaction (spec/04 "Intents and the mutation
/// matrix": planning). An occurrence of another account, or one that is
/// not `present`, is `InvalidInput`; an unknown one is `NotFound`. An
/// occurrence whose flag already holds the requested value gets no
/// intent. Returns the ids of the intents planned, in `occurrence_ids`
/// order, so the list can be shorter than `occurrence_ids`.
///
/// `InvalidInput` for a non-IMAP account.
pub fn plan_imap_flag_intents(
    tx: &Transaction,
    account_id: &str,
    occurrence_ids: &[i64],
    change: FlagChange,
    origin: IntentOrigin,
    now: i64,
    new_id: &mut dyn FnMut() -> String,
) -> Result<Vec<String>, StoreError> {
    require_imap_account(tx, account_id)?;
    let err = |e| classify(e, "plan an IMAP flag intent");
    let generation = account_generation(tx, account_id)?;
    let value = i64::from(change.set);
    let mut planned = Vec::new();
    let mut touched = BTreeSet::new();
    for &occurrence_id in occurrence_ids {
        let row: Option<(String, i64, i64)> = tx
            .query_row(
                "SELECT o.state, o.account_id = ?2, o.f_seen
                 FROM occurrences o WHERE o.occurrence_id = ?1",
                params![occurrence_id, account_id],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
            )
            .optional()
            .map_err(err)?;
        let Some((state, mine, seen)) = row else {
            return Err(StoreError::not_found(format!("occurrence {occurrence_id}")));
        };
        if mine == 0 {
            return Err(StoreError::InvalidInput {
                message: format!("occurrence {occurrence_id} belongs to another account"),
            });
        }
        if state != "present" {
            return Err(StoreError::InvalidInput {
                message: format!("occurrence {occurrence_id} is {state}, not present"),
            });
        }
        let held = match change.flag {
            IntentFlag::Seen => seen,
            IntentFlag::Flagged => tx
                .query_row(
                    "SELECT f_flagged FROM occurrences WHERE occurrence_id = ?1",
                    params![occurrence_id],
                    |row| row.get::<_, i64>(0),
                )
                .map_err(err)?,
        };
        if held == value {
            continue;
        }
        tx.execute(
            &format!(
                "UPDATE occurrences SET {} = ?2 WHERE occurrence_id = ?1",
                flag_column(change.flag)
            ),
            params![occurrence_id, value],
        )
        .map_err(err)?;

        let intent_id = new_id();
        tx.execute(
            "INSERT INTO intents (intent_id, account_id, config_generation, op, target_json,
             args_json, preconditions_json, state, attempts, idempotency_key, origin,
             created_at, updated_at)
             VALUES (?1, ?2, ?3, 'set_flags', ?4, ?5, '{\"v\":1}', 'pending', 0, ?1, ?6, ?7, ?7)",
            params![
                intent_id,
                account_id,
                generation,
                target_json(occurrence_id),
                args_json(change),
                origin.as_str(),
                now
            ],
        )
        .map_err(err)?;
        planned.push(intent_id);
        touched.insert(occurrence_id);
    }
    refresh(tx, &touched)?;
    Ok(planned)
}

/// Claim the account's oldest runnable IMAP intent, marking it
/// `in_flight` (spec/04 "Order" and "Claim"): intents for one
/// occurrence run in order, so a candidate whose occurrence has an
/// earlier live intent waits with `wait_reason='dependency'`. `None`
/// when nothing is claimable.
pub fn claim_next_imap_intent(
    tx: &Transaction,
    account_id: &str,
    now: i64,
) -> Result<Option<ClaimedImapIntent>, StoreError> {
    let err = |e| classify(e, "claim an IMAP intent");
    let mut statement = tx
        .prepare(
            "SELECT rowid, intent_id, config_generation, target_json, op, args_json, attempts
             FROM intents
             WHERE account_id = ?1 AND state = 'pending' AND op = 'set_flags'
               AND (wait_reason IS NULL OR wait_reason = 'dependency')
               AND (next_attempt_at IS NULL OR next_attempt_at <= ?2)
             ORDER BY rowid",
        )
        .map_err(err)?;
    let candidates = statement
        .query_map(params![account_id, now], |row| {
            Ok((
                row.get::<_, i64>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, i64>(2)?,
                row.get::<_, String>(3)?,
                row.get::<_, String>(4)?,
                row.get::<_, String>(5)?,
                row.get::<_, i64>(6)?,
            ))
        })
        .map_err(err)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(err)?;
    drop(statement);

    let mut claimed = None;
    for (rowid, intent_id, config_generation, target_json, op, args_json, attempts) in candidates {
        let occurrence_id = parse_target(&target_json)?;
        if earlier_live_intent(tx, account_id, occurrence_id, rowid)? {
            tx.execute(
                "UPDATE intents SET wait_reason = 'dependency', updated_at = ?2
                 WHERE intent_id = ?1 AND state = 'pending' AND wait_reason IS NULL",
                params![intent_id, now],
            )
            .map_err(err)?;
            continue;
        }
        if claimed.is_some() {
            continue;
        }
        let action = match op.as_str() {
            "set_flags" => ImapIntentAction::Flags(parse_flag_change(&args_json)?),
            other => {
                return Err(StoreError::corrupt(format!(
                    "an IMAP intent has operation {other}"
                )));
            }
        };
        let updated = tx
            .execute(
                "UPDATE intents SET state = 'in_flight', wait_reason = NULL, updated_at = ?2
                 WHERE intent_id = ?1 AND state = 'pending'
                   AND (wait_reason IS NULL OR wait_reason = 'dependency')
                   AND (next_attempt_at IS NULL OR next_attempt_at <= ?3)",
                params![intent_id, now, now],
            )
            .map_err(err)?;
        if updated == 1 {
            claimed = Some(ClaimedImapIntent {
                intent_id,
                account_id: account_id.to_owned(),
                config_generation,
                occurrence_id,
                action,
                attempts,
            });
        }
    }
    Ok(claimed)
}

/// The occurrence an intent targets, with what the worker checks
/// before it acts (spec/04 "Check preconditions"). `None` when the
/// occurrence is gone.
pub fn imap_intent_target(
    tx: &Transaction,
    account_id: &str,
    occurrence_id: i64,
) -> Result<Option<ImapIntentTarget>, StoreError> {
    tx.query_row(
        "SELECT o.message_id, o.mailbox_id, m.remote_name, o.uidvalidity, o.uid, o.state,
                lm.provider_key
         FROM occurrences o
         JOIN mailboxes m ON m.mailbox_id = o.mailbox_id
         JOIN logical_messages lm ON lm.message_id = o.message_id
         WHERE o.occurrence_id = ?1 AND o.account_id = ?2",
        params![occurrence_id, account_id],
        |row| {
            Ok(ImapIntentTarget {
                occurrence_id,
                message_id: row.get(0)?,
                mailbox_id: row.get(1)?,
                remote_name: row.get(2)?,
                uidvalidity: row.get::<_, i64>(3)? as u32,
                uid: row.get::<_, i64>(4)? as u32,
                state: row.get(5)?,
                provider_key: row.get(6)?,
            })
        },
    )
    .optional()
    .map_err(|e| classify(e, "read an IMAP intent's target"))
}

/// Whether the account syncs over IMAP.
pub fn imap_account(tx: &Transaction, account_id: &str) -> Result<bool, StoreError> {
    let kind: Option<String> = tx
        .query_row(
            "SELECT kind FROM accounts WHERE account_id = ?1",
            params![account_id],
            |row| row.get(0),
        )
        .optional()
        .map_err(|e| classify(e, "read the account kind"))?;
    Ok(kind.as_deref() == Some("imap"))
}

/// The account's current configuration generation.
pub fn imap_account_generation(tx: &Transaction, account_id: &str) -> Result<i64, StoreError> {
    account_generation(tx, account_id)
}

/// Quarantine the account's pending and in-flight intents targeting one
/// occurrence (the live target check's refusal).
pub fn quarantine_imap_occurrence(
    tx: &Transaction,
    account_id: &str,
    occurrence_id: i64,
    reason: QuarantineReason,
    now: Timestamp,
) -> Result<usize, StoreError> {
    super::quarantine_occurrence_intents(tx, account_id, occurrence_id, reason, now)
}

/// Whether an earlier live intent of the same occurrence exists.
fn earlier_live_intent(
    tx: &Transaction,
    account_id: &str,
    occurrence_id: i64,
    rowid: i64,
) -> Result<bool, StoreError> {
    tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM intents i, json_each(i.target_json, '$.occurrence_ids') j
                       WHERE i.account_id = ?1 AND i.state IN ('pending', 'in_flight')
                         AND i.rowid < ?3 AND j.value = ?2)",
        params![account_id, occurrence_id, rowid],
        |row| row.get(0),
    )
    .map_err(|e| classify(e, "check an occurrence's earlier intents"))
}

/// `target_json` for one occurrence (spec/02's Payloads).
fn target_json(occurrence_id: i64) -> String {
    format!("{{\"v\":1,\"occurrence_ids\":[{occurrence_id}]}}")
}

/// `args_json` for one flag delta (spec/02's Payloads): the flag's
/// name is JSON-escaped, so `\Seen` stays one backslash on the wire.
fn args_json(change: FlagChange) -> String {
    let flag = change.flag.as_str();
    let (add, remove) = if change.set {
        (vec![flag], Vec::new())
    } else {
        (Vec::new(), vec![flag])
    };
    serde_json::json!({ "v": 1, "add": add, "remove": remove }).to_string()
}

/// The flag delta `args_json` names.
fn parse_flag_change(args: &str) -> Result<FlagChange, StoreError> {
    let value: serde_json::Value = serde_json::from_str(args)
        .map_err(|_| StoreError::corrupt("an IMAP flag intent's args_json is malformed"))?;
    let names = |key: &str| -> Vec<String> {
        value
            .get(key)
            .and_then(serde_json::Value::as_array)
            .map(|values| {
                values
                    .iter()
                    .filter_map(serde_json::Value::as_str)
                    .map(str::to_owned)
                    .collect()
            })
            .unwrap_or_default()
    };
    let (add, remove) = (names("add"), names("remove"));
    let (flag, set) = match (add.first(), remove.first()) {
        (Some(flag), None) => (flag, true),
        (None, Some(flag)) => (flag, false),
        _ => {
            return Err(StoreError::corrupt(
                "an IMAP flag intent changes exactly one flag",
            ));
        }
    };
    let flag = if flag.eq_ignore_ascii_case("\\Seen") {
        IntentFlag::Seen
    } else if flag.eq_ignore_ascii_case("\\Flagged") {
        IntentFlag::Flagged
    } else {
        return Err(StoreError::corrupt(format!(
            "an IMAP flag intent names flag {flag}"
        )));
    };
    Ok(FlagChange { flag, set })
}

/// The occurrence `target_json` names.
fn parse_target(target: &str) -> Result<i64, StoreError> {
    let value: serde_json::Value = serde_json::from_str(target)
        .map_err(|_| StoreError::corrupt("an IMAP intent's target_json is malformed"))?;
    value
        .get("occurrence_ids")
        .and_then(serde_json::Value::as_array)
        .and_then(|ids| ids.first())
        .and_then(serde_json::Value::as_i64)
        .ok_or_else(|| {
            StoreError::corrupt("an IMAP intent's target_json names no occurrence".to_owned())
        })
}

fn flag_column(flag: IntentFlag) -> &'static str {
    match flag {
        IntentFlag::Seen => "f_seen",
        IntentFlag::Flagged => "f_flagged",
    }
}

fn refresh(tx: &Transaction, occurrences: &BTreeSet<i64>) -> Result<(), StoreError> {
    if list_rows::refresh_priced(tx, occurrences, &mut |_| Ok(()))? {
        list_rows::advance_generation(tx)?;
    }
    Ok(())
}

fn account_generation(tx: &Transaction, account_id: &str) -> Result<i64, StoreError> {
    tx.query_row(
        "SELECT config_generation FROM accounts WHERE account_id = ?1",
        params![account_id],
        |row| row.get(0),
    )
    .optional()
    .map_err(|e| classify(e, "read an account's generation"))?
    .ok_or_else(|| StoreError::not_found(format!("account {account_id}")))
}

/// The account must exist and sync over IMAP.
fn require_imap_account(tx: &Transaction, account_id: &str) -> Result<(), StoreError> {
    let kind: Option<String> = tx
        .query_row(
            "SELECT kind FROM accounts WHERE account_id = ?1",
            params![account_id],
            |row| row.get(0),
        )
        .optional()
        .map_err(|e| classify(e, "read the account kind"))?;
    match kind.as_deref() {
        Some("imap") => Ok(()),
        Some(_) => Err(StoreError::InvalidInput {
            message: "only an IMAP account plans IMAP intents".to_owned(),
        }),
        None => Err(StoreError::not_found(format!("account {account_id}"))),
    }
}
