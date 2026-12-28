//! IMAP intents (spec/04 "Intents and the mutation matrix"): planning
//! one flag delta for the occurrences the user acted on, and claiming
//! the account's oldest runnable intent for its worker.
//!
//! An IMAP flag lives on the occurrence, so an intent targets exactly
//! the occurrence acted on; Proton's planner, which spreads one intent
//! over every occurrence of a message, stays its own.

use std::collections::{BTreeSet, HashMap, HashSet};

use rusqlite::{OptionalExtension, Transaction, params};

use crate::intents::{
    FlagChange, IntentFlag, IntentOrigin, MOVED_ELSEWHERE, QuarantineReason, finish_intent_done,
};
use crate::list_rows;
use crate::schema::classify;
use crate::{StoreError, Timestamp};

/// What one claimed IMAP intent asks for.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ImapIntentAction {
    /// One flag delta on the target occurrence.
    Flags(FlagChange),
    /// Move the occurrence to `destination` (a `delete_to_trash` is a
    /// move to the account's Trash).
    Move { source: i64, destination: i64 },
    /// Copy the occurrence into `destination`, keeping the source.
    Copy { source: i64, destination: i64 },
}

/// The filing operation a command plans.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ImapFilingOp {
    Move,
    Copy,
    DeleteToTrash,
}

impl ImapFilingOp {
    /// The `intents.op` it writes.
    fn as_str(self) -> &'static str {
        match self {
            Self::Move => "move",
            Self::Copy => "copy",
            Self::DeleteToTrash => "delete_to_trash",
        }
    }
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
    /// The phases already proven on the server (`intents.evidence_json`),
    /// which a retry resumes from (spec/04 "Reconcile before retry").
    pub evidence: Option<String>,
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

/// A selected occurrence: its message and mailbox, that mailbox's kind,
/// the occurrence's state and the mailbox's role.
type FiledRow = (i64, i64, String, String, Option<String>);

/// Plan one filing intent per occurrence, with the policy's checks, in
/// the caller's transaction (spec/04 "Intents and the mutation
/// matrix": Generic IMAP policy). A source that is a virtual mailbox
/// resolves to the message's folder occurrence. A message with none, one
/// already in the destination and an occurrence that is not `present`
/// are skipped, so the rest of a selection still files; a selection
/// that leaves nothing to file is `InvalidInput`, as is a destination
/// that is not a selectable folder of the account. Gmail's All Mail takes
/// moves too (spec/04 "Gmail"): only a message in the Inbox, Spam or
/// Trash isn't there yet, so any other counts as there. `delete_to_trash`
/// files to the account's Trash role and is `InvalidInput` when the
/// server names none.
///
/// The local effect is the intent alone: the destination's UID is
/// unknown until the server answers, so the next sync inserts that
/// occurrence and the breaker's Explained class covers the source's
/// disappearance.
#[allow(clippy::too_many_arguments)]
pub fn plan_imap_filing(
    tx: &Transaction,
    account_id: &str,
    occurrence_ids: &[i64],
    destination: Option<i64>,
    op: ImapFilingOp,
    origin: IntentOrigin,
    now: i64,
    new_id: &mut dyn FnMut() -> String,
) -> Result<Vec<String>, StoreError> {
    require_imap_account(tx, account_id)?;
    let err = |e| classify(e, "plan an IMAP filing intent");
    let generation = account_generation(tx, account_id)?;
    let destination = match (op, destination) {
        (ImapFilingOp::DeleteToTrash, _) => trash_mailbox(tx, account_id)?,
        (_, Some(destination)) => destination,
        (_, None) => {
            return Err(StoreError::InvalidInput {
                message: "a filing action names its destination mailbox".to_owned(),
            });
        }
    };
    let (dest_name, dest_kind, dest_state, takes_archived): (String, String, String, bool) = tx
        .query_row(
            "SELECT remote_name, kind, sync_state, takes_archived FROM mailboxes
             WHERE mailbox_id = ?1 AND account_id = ?2",
            params![destination, account_id],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
        )
        .optional()
        .map_err(err)?
        .ok_or_else(|| StoreError::not_found(format!("mailbox {destination}")))?;
    let archives = takes_archived && op == ImapFilingOp::Move;
    if (dest_kind != "folder" && !archives) || dest_state == "gone" {
        return Err(StoreError::InvalidInput {
            message: format!("{dest_name} is not a folder a message can be filed into"),
        });
    }

    let mut planned = Vec::new();
    let mut sources = HashSet::new();
    let mut already_there = false;
    for &occurrence_id in occurrence_ids {
        let (message_id, mailbox_id, kind, state, role): FiledRow = tx
            .query_row(
                "SELECT o.message_id, o.mailbox_id, m.kind, o.state, m.role
                 FROM occurrences o JOIN mailboxes m ON m.mailbox_id = o.mailbox_id
                 WHERE o.occurrence_id = ?1 AND o.account_id = ?2",
                params![occurrence_id, account_id],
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
            .optional()
            .map_err(err)?
            .ok_or_else(|| StoreError::not_found(format!("occurrence {occurrence_id}")))?;
        if state != "present" {
            continue;
        }
        // A virtual or label mailbox holds a view, not a location: the
        // action resolves to the message's folder occurrence, and the
        // intent targets that occurrence.
        let folder = if kind == "folder" {
            Some((occurrence_id, mailbox_id, role))
        } else {
            tx.query_row(
                "SELECT o.occurrence_id, o.mailbox_id, m.role FROM occurrences o
                 JOIN mailboxes m ON m.mailbox_id = o.mailbox_id
                 WHERE o.message_id = ?1 AND o.account_id = ?2 AND o.state = 'present'
                   AND m.kind = 'folder'
                 ORDER BY m.role IS 'inbox' DESC, o.occurrence_id LIMIT 1",
                params![message_id, account_id],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
            )
            .optional()
            .map_err(err)?
        };
        let Some((source_occurrence, source, source_role)): Option<(i64, i64, Option<String>)> =
            folder
        else {
            already_there |= mailbox_id == destination;
            continue;
        };
        let is_archived =
            archives && !matches!(source_role.as_deref(), Some("inbox" | "junk" | "trash"));
        if source == destination || is_archived {
            already_there = true;
            continue;
        }
        // A message selected through a view and its folder moves once.
        if !sources.insert(source_occurrence) {
            continue;
        }
        let intent_id = new_id();
        tx.execute(
            "INSERT INTO intents (intent_id, account_id, config_generation, op, target_json,
             args_json, preconditions_json, state, attempts, idempotency_key, origin,
             created_at, updated_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, '{\"v\":1}', 'pending', 0, ?1, ?7, ?8, ?8)",
            params![
                intent_id,
                account_id,
                generation,
                op.as_str(),
                target_json(source_occurrence),
                filing_args(source, destination),
                origin.as_str(),
                now
            ],
        )
        .map_err(err)?;
        planned.push(intent_id);
    }
    if planned.is_empty() {
        return Err(StoreError::InvalidInput {
            message: if already_there {
                format!("the messages are already in {dest_name}")
            } else {
                "none of the messages is in a folder it can be filed from".to_owned()
            },
        });
    }
    Ok(planned)
}

/// A filing intent's destination mailbox: its decoded IMAP name and
/// stored epoch, or `None` when it is not the account's mailbox.
pub fn imap_destination(
    tx: &Transaction,
    account_id: &str,
    mailbox_id: i64,
) -> Result<Option<(String, Option<i64>)>, StoreError> {
    tx.query_row(
        "SELECT m.remote_name, m.uidvalidity FROM mailboxes m
         WHERE m.mailbox_id = ?1 AND m.account_id = ?2",
        params![mailbox_id, account_id],
        |row| Ok((row.get(0)?, row.get(1)?)),
    )
    .optional()
    .map_err(|e| classify(e, "read a filing destination"))
}

/// The parts of a stored move its undo reads.
struct StoredIntent {
    intent_id: String,
    op: String,
    args_json: String,
    evidence_json: Option<String>,
    state: String,
}

/// Plan the inverse of a stored generic-IMAP move (spec/04-sync-imap
/// "Intents and the mutation matrix", Undo): a move back to the
/// recorded source mailbox, with `origin='undo'` and its own
/// preconditions, or the move's cancellation if the worker has not
/// started it. Flag changes and copies issue no undo token, so they
/// have no inverse here.
///
/// `None` when the id names no move of this account, so the caller can
/// refuse the token. A cancelled move plans nothing.
pub fn plan_imap_move_undo(
    tx: &Transaction,
    account_id: &str,
    intent_id: &str,
    now: i64,
    new_id: &mut dyn FnMut() -> String,
) -> Result<Option<Vec<String>>, StoreError> {
    let stored = tx
        .query_row(
            "SELECT op, args_json, evidence_json, state FROM intents
             WHERE intent_id = ?1 AND account_id = ?2",
            params![intent_id, account_id],
            |row| {
                Ok(StoredIntent {
                    intent_id: intent_id.to_owned(),
                    op: row.get(0)?,
                    args_json: row.get(1)?,
                    evidence_json: row.get(2)?,
                    state: row.get(3)?,
                })
            },
        )
        .optional()
        .map_err(|e| classify(e, "plan an IMAP move's undo"))?;
    let Some(stored) = stored else {
        return Ok(None);
    };
    if !matches!(stored.op.as_str(), "move" | "delete_to_trash") {
        return Ok(None);
    }
    require_imap_account(tx, account_id)?;
    if stored.state == "cancelled" {
        return Ok(Some(Vec::new()));
    }
    plan_move_undo(tx, account_id, &stored, now, new_id).map(Some)
}

/// The inverse of a generic-IMAP move: a move back to the recorded
/// source mailbox. It targets the occurrence the move left in its
/// destination, because that is where the message is now. What Gmail
/// archived out of the Inbox stays in All Mail, so its way back is a copy
/// (spec/04 "Gmail").
///
/// A move the worker has not started is cancelled instead. A message
/// that is no longer in the move's destination is `Conflict` "Moved
/// elsewhere since"; a copy the account has not observed yet, or a
/// destination renumbered since, is a `Conflict` of its own, since
/// nothing proves where the message is.
fn plan_move_undo(
    tx: &Transaction,
    account_id: &str,
    stored: &StoredIntent,
    now: i64,
    new_id: &mut dyn FnMut() -> String,
) -> Result<Vec<String>, StoreError> {
    let err = |e| classify(e, "plan an IMAP move's undo");
    // A move the worker has not started has changed nothing on the
    // server, and a generic IMAP move applies no local effect, so its
    // undo is to cancel it. The worker records evidence before it sends
    // the command, so a move that may have reached the server, even one
    // returned to pending without a receipt, is never cancelled; the
    // guard also keeps a claim that raced this transaction.
    if stored.state == "pending" {
        let cancelled = tx
            .execute(
                "UPDATE intents SET state = 'cancelled', wait_reason = NULL,
                 next_attempt_at = NULL, updated_at = ?2
                 WHERE intent_id = ?1 AND state = 'pending' AND evidence_json IS NULL",
                params![stored.intent_id, now],
            )
            .map_err(err)?;
        if cancelled == 1 {
            return Ok(Vec::new());
        }
    }
    // Only a finished move has a destination to undo from: an intent
    // running, parked or part-way through its phases proves nothing
    // about where the message is, and its inverse could move a copy
    // another client made.
    if stored.state != "done" {
        return Err(StoreError::conflict("the move has not finished yet"));
    }
    let (source, destination) = parse_filing_args(&stored.args_json)?;

    // Where the move put the message: the copy receipt (COPYUID) names
    // its UID in the destination at the destination's epoch. A move is
    // `done` only once its receipt is recorded (spec/04 "Completion").
    // The receipt, not the logical message, finds the copy: sync files
    // a generic IMAP copy under a new logical message, and the message
    // may have other copies in the destination already.
    let Some((uid_validity, destination_uid)) = copy_receipt(stored.evidence_json.as_deref())
    else {
        return Err(StoreError::conflict(
            "nothing records where the move put the message",
        ));
    };
    let into: Option<(Option<i64>, String, bool)> = tx
        .query_row(
            "SELECT uidvalidity, sync_state, takes_archived FROM mailboxes
             WHERE mailbox_id = ?1 AND account_id = ?2",
            params![destination, account_id],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        )
        .optional()
        .map_err(err)?;
    let was_archived = matches!(into, Some((_, _, true)));
    match into {
        Some((_, state, _)) if state == "gone" => {
            return Err(StoreError::conflict(MOVED_ELSEWHERE));
        }
        Some((Some(epoch), _, _)) if epoch == uid_validity => {}
        // A destination renumbered since the move: its UIDs no longer
        // name the copy.
        _ => {
            return Err(StoreError::conflict(
                "the folder the message was moved to was renumbered since",
            ));
        }
    }

    // A present occurrence at the receipt's locator is the undo's
    // target. Rows that are all gone mean another client moved it on;
    // no row means the destination has not been synced since the move,
    // which proves nothing.
    let mut statement = tx
        .prepare(
            "SELECT occurrence_id, state FROM occurrences
             WHERE account_id = ?1 AND mailbox_id = ?2 AND uidvalidity = ?3 AND uid = ?4
             ORDER BY occurrence_id",
        )
        .map_err(err)?;
    let rows = statement
        .query_map(
            params![account_id, destination, uid_validity, destination_uid],
            |row| Ok((row.get::<_, i64>(0)?, row.get::<_, String>(1)?)),
        )
        .map_err(err)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(err)?;
    drop(statement);
    let Some(&(target, _)) = rows.iter().find(|(_, state)| state == "present") else {
        return Err(StoreError::conflict(if rows.is_empty() {
            "the move has not been seen in its destination yet"
        } else {
            MOVED_ELSEWHERE
        }));
    };

    // The folder it left has to still be a folder a message can be
    // filed into; otherwise the inverse intent would only quarantine.
    let back: Option<(String, String, Option<String>)> = tx
        .query_row(
            "SELECT kind, sync_state, role FROM mailboxes
             WHERE mailbox_id = ?1 AND account_id = ?2",
            params![source, account_id],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        )
        .optional()
        .map_err(err)?;
    let Some((back_kind, back_state, back_role)) = back else {
        return Err(StoreError::conflict(
            "the folder the message left no longer exists",
        ));
    };
    if back_kind != "folder" || back_state == "gone" {
        return Err(StoreError::conflict(
            "the folder the message left is no longer a folder",
        ));
    }

    // The same token undone again, under another idempotency key: the
    // copy is still present until the first inverse runs and a sync
    // sees it go, so only the undo already planned for it tells. An
    // earlier one undid an earlier move: Gmail's All Mail has one copy
    // of a message however often it is archived.
    let already: i64 = tx
        .query_row(
            "SELECT count(*) FROM intents
             WHERE account_id = ?1 AND origin = ?2 AND target_json = ?3
               AND state IN ('pending', 'in_flight', 'parked', 'done')
               AND rowid > (SELECT rowid FROM intents WHERE intent_id = ?4)",
            params![
                account_id,
                IntentOrigin::Undo.as_str(),
                target_json(target),
                stored.intent_id
            ],
            |row| row.get(0),
        )
        .map_err(err)?;
    if already > 0 {
        return Err(StoreError::conflict("the move was already undone"));
    }

    let op = if was_archived && back_role.as_deref() == Some("inbox") {
        ImapFilingOp::Copy
    } else {
        ImapFilingOp::Move
    };
    let generation = account_generation(tx, account_id)?;
    let undo_id = new_id();
    tx.execute(
        "INSERT INTO intents (intent_id, account_id, config_generation, op, target_json,
         args_json, preconditions_json, state, attempts, idempotency_key, origin,
         created_at, updated_at)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, '{\"v\":1}', 'pending', 0, ?1, ?7, ?8, ?8)",
        params![
            undo_id,
            account_id,
            generation,
            op.as_str(),
            target_json(target),
            filing_args(destination, source),
            IntentOrigin::Undo.as_str(),
            now
        ],
    )
    .map_err(err)?;
    Ok(vec![undo_id])
}

/// Mark a claimed filing intent `done`. Where the message was already in
/// the destination under another logical message, as in Gmail's All Mail,
/// its tags and note go with it (spec/04 "Gmail").
pub fn finish_imap_filing(tx: &Transaction, intent_id: &str, now: i64) -> Result<(), StoreError> {
    finish_intent_done(tx, intent_id, now)?;
    let moved: Option<(i64, i64)> = tx
        .query_row(
            "SELECT o.message_id, there.message_id FROM intents i
             JOIN occurrences o
               ON o.occurrence_id = json_extract(i.target_json, '$.occurrence_ids[0]')
             JOIN occurrences there
               ON there.mailbox_id = json_extract(i.args_json, '$.destination_mailbox_id')
              AND there.uidvalidity = json_extract(i.evidence_json, '$.copied.uid_validity')
              AND there.uid = json_extract(i.evidence_json, '$.copied.destination_uid')
              AND there.state = 'present'
             WHERE i.intent_id = ?1 AND i.op IN ('move', 'delete_to_trash')
               AND there.message_id <> o.message_id",
            params![intent_id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()
        .map_err(|e| classify(e, "find where a filed message already was"))?;
    match moved {
        Some((from, to)) => crate::tags::carry(tx, from, to),
        None => Ok(()),
    }
}

/// The messages the account's own moves put into `mailbox_id`, by the UID
/// each `COPYUID` receipt names. A generic server's copy carries no other
/// evidence of which message it is (spec/04 "Generic IMAP policy"). A
/// copy counts only out of Gmail's All Mail, where both are one message.
pub(super) fn filed_messages(
    tx: &Transaction,
    account_id: &str,
    mailbox_id: i64,
    uidvalidity: u32,
) -> Result<HashMap<u32, i64>, StoreError> {
    let err = |e| classify(e, "read the account's filed messages");
    let mut statement = tx
        .prepare_cached(
            "SELECT json_extract(i.evidence_json, '$.copied.destination_uid'), o.message_id
             FROM intents i
             JOIN occurrences o
               ON o.occurrence_id = json_extract(i.target_json, '$.occurrence_ids[0]')
             JOIN mailboxes source ON source.mailbox_id = o.mailbox_id
             WHERE i.account_id = ?1 AND i.evidence_json IS NOT NULL
               AND (i.op IN ('move', 'delete_to_trash')
                    OR (i.op = 'copy' AND source.takes_archived = 1))
               AND json_extract(i.args_json, '$.destination_mailbox_id') = ?2
               AND json_extract(i.evidence_json, '$.copied.uid_validity') = ?3
             ORDER BY i.rowid",
        )
        .map_err(err)?;
    let filed = statement
        .query_map(params![account_id, mailbox_id, uidvalidity], |row| {
            Ok((row.get(0)?, row.get(1)?))
        })
        .map_err(err)?
        .collect::<Result<_, _>>()
        .map_err(err)?;
    Ok(filed)
}

/// The phases an intent has recorded so far (`intents.evidence_json`).
pub fn imap_intent_evidence(
    tx: &Transaction,
    intent_id: &str,
) -> Result<Option<String>, StoreError> {
    tx.query_row(
        "SELECT evidence_json FROM intents WHERE intent_id = ?1",
        params![intent_id],
        |row| row.get(0),
    )
    .optional()
    .map(Option::flatten)
    .map_err(|e| classify(e, "read an intent's evidence"))
}

/// Record an IMAP mutation phase while the worker owns the intent.
/// Return whether the evidence landed on that in-flight row.
pub fn record_imap_evidence(
    tx: &Transaction,
    intent_id: &str,
    evidence: &str,
    now: i64,
) -> Result<bool, StoreError> {
    let updated = tx
        .execute(
            "UPDATE intents SET evidence_json = ?2, updated_at = ?3
         WHERE intent_id = ?1 AND state = 'in_flight'",
            params![intent_id, evidence, now],
        )
        .map_err(|e| classify(e, "record an IMAP intent's evidence"))?;
    Ok(updated == 1)
}

/// The account's Trash mailbox, or `InvalidInput` when the server names
/// none (`delete_to_trash` has nowhere to file).
pub(super) fn trash_mailbox(tx: &Transaction, account_id: &str) -> Result<i64, StoreError> {
    tx.query_row(
        "SELECT mailbox_id FROM mailboxes
         WHERE account_id = ?1 AND role = 'trash' AND selectable = 1 AND sync_state <> 'gone'
         ORDER BY mailbox_id LIMIT 1",
        params![account_id],
        |row| row.get::<_, i64>(0),
    )
    .optional()
    .map_err(|e| classify(e, "find the account's Trash mailbox"))?
    .ok_or_else(|| StoreError::InvalidInput {
        message: "this account has no known Trash folder. Choose one in Settings → Accounts."
            .to_owned(),
    })
}

/// The copy receipt a filing intent's evidence records, as
/// `(uid_validity, destination_uid)`. The account worker writes
/// `{"copied": {"uid_validity": …, "destination_uid": …}}` once the
/// server's COPYUID proves the copy (sb-engine's `account_sync::intents`).
fn copy_receipt(evidence: Option<&str>) -> Option<(i64, i64)> {
    let value: serde_json::Value = serde_json::from_str(evidence?).ok()?;
    let copied = value.get("copied")?;
    Some((
        copied.get("uid_validity")?.as_i64()?,
        copied.get("destination_uid")?.as_i64()?,
    ))
}

/// `args_json` for a filing intent (spec/02's Payloads).
fn filing_args(source: i64, destination: i64) -> String {
    serde_json::json!({
        "v": 1,
        "source_mailbox_id": source,
        "destination_mailbox_id": destination,
    })
    .to_string()
}

/// The `(source, destination)` a filing intent's `args_json` names.
fn parse_filing_args(args: &str) -> Result<(i64, i64), StoreError> {
    let value: serde_json::Value = serde_json::from_str(args)
        .map_err(|_| StoreError::corrupt("an IMAP filing intent's args_json is malformed"))?;
    let read = |key: &str| {
        value
            .get(key)
            .and_then(serde_json::Value::as_i64)
            .ok_or_else(|| {
                StoreError::corrupt(format!("an IMAP filing intent's args_json has no {key}"))
            })
    };
    Ok((read("source_mailbox_id")?, read("destination_mailbox_id")?))
}

/// Requeue interrupted IMAP work. Older workers could send a flag
/// change without writing a phase. Make those rows reconcile too, in
/// the same transaction that makes them claimable again.
pub fn recover_imap_intents(
    tx: &Transaction,
    account_id: &str,
    now: i64,
) -> Result<usize, StoreError> {
    tx.execute(
        r#"UPDATE intents SET evidence_json = '{"v":1,"sent":true}'
           WHERE account_id = ?1 AND state = 'in_flight' AND op = 'set_flags'
             AND evidence_json IS NULL"#,
        [account_id],
    )
    .map_err(|e| classify(e, "mark interrupted IMAP flags for reconciliation"))?;
    crate::intents::recover_in_flight_intents(tx, account_id, now)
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
            "SELECT rowid, intent_id, config_generation, target_json, op, args_json, attempts,
                    evidence_json
             FROM intents
             WHERE account_id = ?1 AND state = 'pending'
               AND op IN ('set_flags', 'move', 'copy', 'delete_to_trash')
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
                row.get::<_, Option<String>>(7)?,
            ))
        })
        .map_err(err)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(err)?;
    drop(statement);

    let mut claimed = None;
    for (rowid, intent_id, config_generation, target_json, op, args_json, attempts, evidence) in
        candidates
    {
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
            "move" | "delete_to_trash" => {
                let (source, destination) = parse_filing_args(&args_json)?;
                ImapIntentAction::Move {
                    source,
                    destination,
                }
            }
            "copy" => {
                let (source, destination) = parse_filing_args(&args_json)?;
                ImapIntentAction::Copy {
                    source,
                    destination,
                }
            }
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
                evidence,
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
