//! The IMAP account's intent executor (spec/04 "Intents and the
//! mutation matrix": execution, Flag conflicts). One claimed intent at
//! a time, on the account's worker connection: preconditions, the live
//! target check, the policy's command, and a confirming read before
//! `done`. A refusal parks or waits for a later attempt, a dropped
//! connection returns the intent to `pending` for reconciliation, and
//! evidence that no longer matches quarantines it.

use std::num::NonZeroU32;

use sb_resources::sync::{
    ClaimedImapIntent, ImapIntentAction, ImapIntentTarget, claim_next_imap_intent,
    finish_imap_filing, imap_account_generation, imap_destination, imap_intent_evidence,
    imap_intent_target, record_imap_evidence,
};
use sb_resources::{
    Connection, CopyReceipt, HeaderBytes, HeaderFetchMode, HeaderRequest, ImapError, IntentFlag,
    QuarantineReason, SystemFlag, WritePriority, park_intent, quarantine_intent_because,
    record_intent_failure, return_intent_to_pending,
};

use super::Worker;
use crate::policy::Policy;

/// How many intents one drain runs before the worker looks for other
/// work.
const MAX_INTENTS_PER_DRAIN: usize = 8;

/// Run a batch of the account's claimable intents and answer whether more
/// may be left; `filed` becomes true once one put a message into another
/// mailbox. A transport failure ends the session, as a pass's does; the
/// intent it interrupted is left `in_flight` and returns to `pending` at the next startup recovery.
pub(super) async fn drain(
    worker: &Worker,
    account_id: &str,
    policy: Policy,
    connection: &mut Connection,
    filed: &mut bool,
) -> Result<bool, ImapError> {
    for _ in 0..MAX_INTENTS_PER_DRAIN {
        let id = account_id.to_owned();
        let now = worker.resources().now().as_millis();
        // The claim marks the intent `in_flight`, so it is a write.
        let claimed = worker
            .resources()
            .write(WritePriority::Sync, move |tx| {
                claim_next_imap_intent(tx, &id, now)
            })
            .await;
        let Ok(Some(claimed)) = claimed else {
            return Ok(false);
        };
        run_one(worker, account_id, policy, connection, &claimed).await?;
        *filed |= matches!(
            claimed.action,
            ImapIntentAction::Move { .. } | ImapIntentAction::Copy { .. }
        );
    }
    Ok(true)
}

/// Run one claimed intent.
async fn run_one(
    worker: &Worker,
    account_id: &str,
    policy: Policy,
    connection: &mut Connection,
    claimed: &ClaimedImapIntent,
) -> Result<(), ImapError> {
    // Step 1: preconditions, read in one transaction with the target.
    let id = account_id.to_owned();
    let intent_id = claimed.intent_id.clone();
    let occurrence_id = claimed.occurrence_id;
    let generation = claimed.config_generation;
    let checked = worker
        .blocking(move |resources| {
            resources.read(|tx| {
                let current = imap_account_generation(tx, &id)?;
                let target = imap_intent_target(tx, &id, occurrence_id)?;
                Ok((current, target))
            })
        })
        .await;
    let (Ok(Ok((current, Some(target)))),) = (checked,) else {
        // The occurrence is gone: nothing can be sent for it.
        quarantine(worker, &intent_id, QuarantineReason::AmbiguousMatch).await;
        return Ok(());
    };
    if current != generation {
        quarantine(worker, &intent_id, QuarantineReason::ConfigChange).await;
        return Ok(());
    }
    if target.state != "present" {
        let reason = if target.state == "epoch_stale" {
            QuarantineReason::EpochChange
        } else {
            QuarantineReason::AmbiguousMatch
        };
        quarantine(worker, &intent_id, reason).await;
        return Ok(());
    }
    let Some(uid) = NonZeroU32::new(target.uid) else {
        quarantine(worker, &intent_id, QuarantineReason::AmbiguousMatch).await;
        return Ok(());
    };

    // A write needs a read-write selection (spec/04 "Mailbox state").
    let selection = connection.select(&target.remote_name).await?.observation;
    if selection.uid_validity.get() != target.uidvalidity {
        quarantine(worker, &intent_id, QuarantineReason::EpochChange).await;
        return Ok(());
    }
    // The live target check, by policy (spec/04 step 1).
    if !live_target(policy, connection, &target, uid).await? {
        quarantine(worker, &intent_id, QuarantineReason::AmbiguousMatch).await;
        return Ok(());
    }

    let acted = match claimed.action {
        ImapIntentAction::Move { destination, .. } => {
            file(
                worker,
                account_id,
                policy,
                connection,
                &intent_id,
                &target,
                uid,
                destination,
                true,
                claimed.evidence.as_deref(),
            )
            .await
        }
        ImapIntentAction::Copy { destination, .. } => {
            file(
                worker,
                account_id,
                policy,
                connection,
                &intent_id,
                &target,
                uid,
                destination,
                false,
                claimed.evidence.as_deref(),
            )
            .await
        }
        ImapIntentAction::Flags(change) => {
            let flag = match change.flag {
                IntentFlag::Seen => SystemFlag::Seen,
                IntentFlag::Flagged => SystemFlag::Flagged,
            };
            set_flag(worker, connection, &intent_id, uid, flag, change.set).await
        }
    };
    match acted {
        // Step 3: a tagged NO changed nothing and the session goes on.
        Err(ImapError::Refused { lasting, .. }) => {
            refused(worker, &intent_id, lasting).await;
            Ok(())
        }
        acted => acted,
    }
}

/// Steps 2 and 3 for one flag delta: `UID STORE … FLAGS.SILENT`, then a
/// confirming `UID FETCH <uid> (FLAGS)`.
async fn set_flag(
    worker: &Worker,
    connection: &mut Connection,
    intent_id: &str,
    uid: NonZeroU32,
    flag: SystemFlag,
    set: bool,
) -> Result<(), ImapError> {
    connection.store_flag(uid, flag, set).await?;
    let observed = connection.fetch_uid_flags(uid).await?.observation;
    let holds = observed.is_some_and(|flags| {
        flags
            .iter()
            .any(|name| name.eq_ignore_ascii_case(flag.as_str()))
            == set
    });
    if holds {
        finish(worker, intent_id).await;
    } else {
        // Reconcile before retry (spec/04 step 4): the next attempt
        // re-reads the flags and re-issues only what is provably
        // absent.
        reconcile(worker, intent_id).await;
    }
    Ok(())
}

/// One filing intent (spec/04 "Generic IMAP policy"): `UID MOVE` when
/// the server advertises `MOVE`, otherwise `UID COPY` (checking
/// `COPYUID`), `UID STORE +FLAGS.SILENT (\Deleted)` and `UID EXPUNGE
/// <uid>`; a copy stops after the `COPYUID`. Each proven phase is
/// recorded in `intents.evidence_json`, so a retry resumes from the
/// last one and never copies twice.
#[allow(clippy::too_many_arguments)]
async fn file(
    worker: &Worker,
    account_id: &str,
    policy: Policy,
    connection: &mut Connection,
    intent_id: &str,
    target: &ImapIntentTarget,
    uid: NonZeroU32,
    destination: i64,
    removes_source: bool,
    evidence: Option<&str>,
) -> Result<(), ImapError> {
    let dest_name = {
        let id = account_id.to_owned();
        let read = worker
            .blocking(move |resources| resources.read(|tx| imap_destination(tx, &id, destination)))
            .await;
        match read {
            Ok(Ok(Some((name, _epoch)))) => name,
            _ => {
                quarantine(worker, intent_id, QuarantineReason::AmbiguousMatch).await;
                return Ok(());
            }
        }
    };
    let phases = phases(evidence);
    let moves = connection
        .capabilities()
        .iter()
        .any(|cap| cap.to_string().eq_ignore_ascii_case("MOVE"));

    // Phase 1: the destination copy. The command is marked sent first:
    // once it may have reached the server, the intent is no longer one
    // undo can cancel, even if no receipt comes back (spec/04 "Undo").
    let receipt = if phases.copied.is_some() {
        phases.copied
    } else {
        if !phases.sent {
            record(worker, intent_id, Phase::Sent).await;
        }
        let sent = if removes_source && moves {
            connection.move_uid(uid, &dest_name).await
        } else {
            connection.copy_uid(uid, &dest_name).await
        };
        if let Err(ImapError::Refused { .. }) = sent {
            record(worker, intent_id, Phase::Refused).await;
        }
        let Some(receipt) = sent?.observation else {
            // Without COPYUID a completed `UID MOVE` is proven by the
            // source UID being gone. Nothing proves a copy, and the
            // engine never goes on to a delete (spec/04 step 4).
            if removes_source && moves && !connection.uid_exists(uid).await?.observation {
                finish(worker, intent_id).await;
            } else {
                reconcile(worker, intent_id).await;
            }
            return Ok(());
        };
        record(worker, intent_id, Phase::Copied(receipt)).await;
        Some(receipt)
    };
    let Some(receipt) = receipt else {
        reconcile(worker, intent_id).await;
        return Ok(());
    };

    // A copy is done once the destination holds the new UID. A move
    // with COPYUID also proves the destination before it completes;
    // only a move the server ran without UIDPLUS falls back to the
    // source UID being gone.
    if !destination_holds(connection, &dest_name, receipt).await? {
        reconcile(worker, intent_id).await;
        return Ok(());
    }
    if !removes_source {
        finish(worker, intent_id).await;
        return Ok(());
    }

    // Checking the destination changed the selected mailbox. Return to
    // the source and recheck its epoch before acting on it again.
    if !reselect_source(worker, connection, intent_id, target).await? {
        return Ok(());
    }
    if moves {
        // A UID MOVE removes the source itself; it is done once the
        // source UID is gone (spec/04 "Completion").
        if !connection.uid_exists(uid).await?.observation {
            finish(worker, intent_id).await;
        } else {
            reconcile(worker, intent_id).await;
        }
        return Ok(());
    }

    // A copy-and-delete fallback resumes under the live target check
    // (spec/04 "The live target check") before it changes the source.
    if !live_target(policy, connection, target, uid).await? {
        quarantine(worker, intent_id, QuarantineReason::AmbiguousMatch).await;
        return Ok(());
    }

    // Phase 2 and 3: the source goes only after the destination is
    // proven, and only through the recorded phases.
    if !phases.flagged {
        connection
            .store_flag(uid, SystemFlag::Deleted, true)
            .await?;
        record(worker, intent_id, Phase::Flagged).await;
    }
    if !phases.expunged {
        connection.expunge_uid(uid).await?;
        record(worker, intent_id, Phase::Expunged).await;
    }
    let gone = !connection.uid_exists(uid).await?.observation;
    if gone {
        finish(worker, intent_id).await;
    } else {
        reconcile(worker, intent_id).await;
    }
    Ok(())
}

/// The phases a filing intent has proven on the server.
#[derive(Debug, Default, Clone, Copy)]
struct Phases {
    /// The copy or move command was sent and not refused; the server
    /// may have run it.
    sent: bool,
    copied: Option<CopyReceipt>,
    flagged: bool,
    expunged: bool,
}

/// One phase as `intents.evidence_json` records it.
#[derive(Debug, Clone, Copy)]
enum Phase {
    Sent,
    /// The sent command was answered with a NO, which leaves both
    /// mailboxes as they were (RFC 3501 COPY, RFC 6851 MOVE).
    Refused,
    Copied(CopyReceipt),
    Flagged,
    Expunged,
}

fn phases(evidence: Option<&str>) -> Phases {
    let Some(evidence) = evidence else {
        return Phases::default();
    };
    let Ok(value) = serde_json::from_str::<serde_json::Value>(evidence) else {
        return Phases::default();
    };
    let copied = value.get("copied").and_then(|copied| {
        Some(CopyReceipt {
            uid_validity: NonZeroU32::new(copied.get("uid_validity")?.as_u64()? as u32)?,
            destination_uid: copied.get("destination_uid")?.as_u64()? as u32,
        })
    });
    Phases {
        sent: value.get("sent").and_then(serde_json::Value::as_bool) == Some(true),
        copied,
        flagged: value.get("flagged").and_then(serde_json::Value::as_bool) == Some(true),
        expunged: value.get("expunged").and_then(serde_json::Value::as_bool) == Some(true),
    }
}

/// Record one proven phase.
async fn record(worker: &Worker, intent_id: &str, phase: Phase) {
    let intent = intent_id.to_owned();
    let now = worker.resources().now().as_millis();
    let _ = worker
        .resources()
        .write(WritePriority::Sync, move |tx| {
            let stored = imap_intent_evidence(tx, &intent).ok().flatten();
            let mut evidence = phases(stored.as_deref());
            match phase {
                Phase::Sent => evidence.sent = true,
                Phase::Refused => evidence.sent = false,
                Phase::Copied(receipt) => evidence.copied = Some(receipt),
                Phase::Flagged => evidence.flagged = true,
                Phase::Expunged => evidence.expunged = true,
            }
            let json = serde_json::json!({
                "v": 1,
                "sent": evidence.sent,
                "copied": evidence.copied.map(|receipt| serde_json::json!({
                    "uid_validity": receipt.uid_validity.get(),
                    "destination_uid": receipt.destination_uid,
                })),
                "flagged": evidence.flagged,
                "expunged": evidence.expunged,
            })
            .to_string();
            record_imap_evidence(tx, &intent, &json, now)
        })
        .await;
}

/// Whether the destination mailbox holds the copied UID at the
/// destination's own epoch (spec/04 "Completion").
async fn destination_holds(
    connection: &mut Connection,
    destination: &str,
    receipt: CopyReceipt,
) -> Result<bool, ImapError> {
    let selection = connection.examine(destination).await?.observation;
    if selection.uid_validity.get() != receipt.uid_validity.get() {
        return Ok(false);
    }
    let Some(uid) = NonZeroU32::new(receipt.destination_uid) else {
        return Ok(false);
    };
    Ok(connection.uid_exists(uid).await?.observation)
}

/// Return to the source mailbox after a destination check and verify
/// that its epoch did not change meanwhile. A changed epoch
/// quarantines the intent rather than touching a new epoch's UIDs.
async fn reselect_source(
    worker: &Worker,
    connection: &mut Connection,
    intent_id: &str,
    target: &ImapIntentTarget,
) -> Result<bool, ImapError> {
    let selection = connection.select(&target.remote_name).await?.observation;
    if selection.uid_validity.get() != target.uidvalidity {
        quarantine(worker, intent_id, QuarantineReason::EpochChange).await;
        return Ok(false);
    }
    Ok(true)
}

/// The policy's live target check (spec/04 "Intents and the mutation
/// matrix"): `proton_bridge` compares the provider id at the UID;
/// `generic_imap` requires the UID to still exist in the mailbox.
async fn live_target(
    policy: Policy,
    connection: &mut Connection,
    target: &ImapIntentTarget,
    uid: NonZeroU32,
) -> Result<bool, ImapError> {
    match policy.identity_header() {
        Some(field) => {
            let request =
                HeaderRequest::new(vec![uid], vec![field.to_owned()], HeaderFetchMode::Full)
                    .expect("a live check is a valid header request");
            let fetched = connection.fetch_headers(&request).await?.observation;
            let Some(row) = fetched.rows.iter().find(|row| row.uid == uid) else {
                return Ok(false);
            };
            let HeaderBytes::Full(raw_fields) = &row.headers else {
                return Ok(false);
            };
            Ok(policy.grouping_key(raw_fields) == target.provider_key)
        }
        None => Ok(connection.uid_exists(uid).await?.observation),
    }
}

/// Mark the intent `done`.
async fn finish(worker: &Worker, intent_id: &str) {
    let intent = intent_id.to_owned();
    let now = worker.resources().now().as_millis();
    let _ = worker
        .resources()
        .write(WritePriority::Sync, move |tx| {
            finish_imap_filing(tx, &intent, now)
        })
        .await;
}

/// Return the intent to `pending` for a reconciling retry.
async fn reconcile(worker: &Worker, intent_id: &str) {
    let intent = intent_id.to_owned();
    let now = worker.resources().now().as_millis();
    let _ = worker
        .resources()
        .write(WritePriority::Sync, move |tx| {
            return_intent_to_pending(tx, &intent, None, None, now)
        })
        .await;
}

/// The server answered the intent's command with a NO (spec/04 step 3).
/// A lasting refusal parks it; any other counts an attempt and retries
/// later, as a busy server's does, and the last attempt parks it.
async fn refused(worker: &Worker, intent_id: &str, lasting: bool) {
    /// What the user reads on the parked intent.
    const REFUSED: &str = "the server refused the change";
    let intent = intent_id.to_owned();
    let now = worker.resources().now().as_millis();
    let _ = worker
        .resources()
        .write(WritePriority::Sync, move |tx| {
            if lasting {
                park_intent(tx, &intent, REFUSED, now)
            } else {
                record_intent_failure(tx, &intent, REFUSED, now).map(|_| ())
            }
        })
        .await;
}

/// Quarantine the intent for the user.
async fn quarantine(worker: &Worker, intent_id: &str, reason: QuarantineReason) {
    let intent = intent_id.to_owned();
    let now = worker.resources().now().as_millis();
    let _ = worker
        .resources()
        .write(WritePriority::Sync, move |tx| {
            quarantine_intent_because(tx, &intent, reason, None, now)
        })
        .await;
}
