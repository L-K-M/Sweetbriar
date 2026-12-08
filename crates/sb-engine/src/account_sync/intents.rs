//! The IMAP account's intent executor (spec/04 "Intents and the
//! mutation matrix": execution, Flag conflicts). One claimed intent at
//! a time, on the account's worker connection: preconditions, the live
//! target check, the policy's command, and a confirming read before
//! `done`. A refusal parks, a dropped connection returns the intent to
//! `pending` for reconciliation, and evidence that no longer matches
//! quarantines it.

use std::num::NonZeroU32;

use sb_resources::sync::{
    ClaimedImapIntent, ImapIntentAction, ImapIntentTarget, claim_next_imap_intent,
    imap_account_generation, imap_destination, imap_intent_evidence, imap_intent_target,
    record_imap_evidence,
};
use sb_resources::{
    Connection, CopyReceipt, HeaderBytes, HeaderFetchMode, HeaderRequest, ImapError, IntentFlag,
    QuarantineReason, SystemFlag, WritePriority, finish_intent_done, park_intent,
    quarantine_intent_because, recover_in_flight_intents, return_intent_to_pending,
};

use super::Worker;
use crate::policy::Policy;

/// How many intents one drain runs before the pass runs again.
const MAX_INTENTS_PER_DRAIN: usize = 8;

/// Startup recovery, at the worker's start and at each new session
/// (spec/04 "Intents and the mutation matrix"): only this worker runs
/// the account's intents, so an `in_flight` one was interrupted by a
/// dropped session or a crash and returns to `pending`. Its next run
/// reconciles before it retries (step 4, in [`run_one`]). Left
/// `in_flight`, it would never be claimed again and would hold back
/// every later intent on its message.
pub(super) async fn recover(worker: &Worker, account_id: &str) {
    let id = account_id.to_owned();
    let now = worker.resources().now().as_millis();
    let moved = worker
        .resources()
        .write(WritePriority::Sync, move |tx| {
            recover_in_flight_intents(tx, &id, now)
        })
        .await;
    // A failed write leaves them for the next session's recovery.
    if matches!(moved, Ok(moved) if moved > 0) {
        worker.statuses().rows_changed();
    }
}

/// Run the account's claimable intents. A transport failure ends the
/// session, as a pass's does; the intent it interrupted is left
/// `in_flight` and returns to `pending` when the next session starts
/// ([`recover`]).
pub(super) async fn drain(
    worker: &Worker,
    account_id: &str,
    policy: Policy,
    connection: &mut Connection,
) -> Result<(), ImapError> {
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
            return Ok(());
        };
        run_one(worker, account_id, policy, connection, &claimed).await?;
    }
    Ok(())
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
    // Reconcile before retry (spec/04 step 4). A move or copy command
    // that may have reached the server is never sent again without a
    // `COPYUID` proving where it went, as a second one could copy the
    // message twice: a dropped session, or a server that answered
    // without `COPYUID`. A move whose source UID is gone is done;
    // without the receipt, anything else is quarantined. Bridge's own
    // check, a search of the destination for the provider key above the
    // `uidnext` recorded before the action, isn't built (nothing records
    // that `uidnext`), so a Bridge intent takes this generic rule too.
    if let ImapIntentAction::Move { .. } | ImapIntentAction::Copy { .. } = claimed.action {
        let phases = phases(claimed.evidence.as_deref());
        let removes_source = matches!(claimed.action, ImapIntentAction::Move { .. });
        if phases.sent {
            if removes_source && !connection.uid_exists(uid).await?.observation {
                finish(worker, &intent_id).await;
                return Ok(());
            }
            if phases.copied.is_none() {
                quarantine(worker, &intent_id, QuarantineReason::AmbiguousMatch).await;
                return Ok(());
            }
        }
    }
    // The live target check, by policy (spec/04 step 1).
    if !live_target(policy, connection, &target, uid).await? {
        quarantine(worker, &intent_id, QuarantineReason::AmbiguousMatch).await;
        return Ok(());
    }

    match claimed.action {
        ImapIntentAction::Move { destination, .. } => {
            file(
                worker,
                account_id,
                connection,
                &intent_id,
                &target,
                uid,
                destination,
                true,
                claimed.evidence.as_deref(),
            )
            .await?
        }
        ImapIntentAction::Copy { destination, .. } => {
            file(
                worker,
                account_id,
                connection,
                &intent_id,
                &target,
                uid,
                destination,
                false,
                claimed.evidence.as_deref(),
            )
            .await?
        }
        ImapIntentAction::Flags(change) => {
            let flag = match change.flag {
                IntentFlag::Seen => SystemFlag::Seen,
                IntentFlag::Flagged => SystemFlag::Flagged,
            };
            // Step 2 and 3: `UID STORE … FLAGS.SILENT`, then a
            // confirming `UID FETCH <uid> (FLAGS)`.
            if phases(claimed.evidence.as_deref()).sent {
                match connection.fetch_uid_flags(uid).await?.observation {
                    Some(flags) if requested_flag_holds(&flags, flag, change.set) => {
                        finish(worker, &intent_id).await;
                        return Ok(());
                    }
                    None => {
                        quarantine(worker, &intent_id, QuarantineReason::AmbiguousMatch).await;
                        return Ok(());
                    }
                    Some(_) => {}
                }
            } else if !record(worker, &intent_id, Phase::Sent).await {
                reconcile(worker, &intent_id).await;
                return Ok(());
            }
            let stored = connection.store_flag(uid, flag, change.set).await;
            if let Err(ImapError::Command { .. }) = stored {
                // A NO that will persist (spec/04 "Act").
                park(worker, &intent_id, "the server refused the flag change").await;
                return Ok(());
            }
            stored?;
            let observed = connection.fetch_uid_flags(uid).await?.observation;
            let holds =
                observed.is_some_and(|flags| requested_flag_holds(&flags, flag, change.set));
            if holds {
                finish(worker, &intent_id).await;
            } else {
                // Reconcile before retry (spec/04 step 4): the next
                // attempt re-reads the flags and re-issues only what is
                // provably absent.
                reconcile(worker, &intent_id).await;
            }
        }
    }
    Ok(())
}

fn requested_flag_holds(flags: &[String], flag: SystemFlag, set: bool) -> bool {
    flags
        .iter()
        .any(|name| name.eq_ignore_ascii_case(flag.as_str()))
        == set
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
        if !phases.sent && !record(worker, intent_id, Phase::Sent).await {
            reconcile(worker, intent_id).await;
            return Ok(());
        }
        let receipt = if removes_source && moves {
            connection.move_uid(uid, &dest_name).await?.observation
        } else {
            connection.copy_uid(uid, &dest_name).await?.observation
        };
        let Some(receipt) = receipt else {
            // Without COPYUID nothing proves the destination, and the
            // engine never goes on to a delete (spec/04 step 4).
            reconcile(worker, intent_id).await;
            return Ok(());
        };
        if !record(worker, intent_id, Phase::Copied(receipt)).await {
            reconcile(worker, intent_id).await;
            return Ok(());
        }
        Some(receipt)
    };
    let Some(receipt) = receipt else {
        reconcile(worker, intent_id).await;
        return Ok(());
    };

    // A copy is done once the destination holds the new UID.
    if !removes_source {
        if destination_holds(connection, &dest_name, receipt, uid).await? {
            finish(worker, intent_id).await;
        } else {
            reconcile(worker, intent_id).await;
        }
        return Ok(());
    }

    // Phase 2 and 3: the source goes only after the destination is
    // proven, and only through the recorded phases.
    if !moves {
        if !phases.flagged {
            connection
                .store_flag(uid, SystemFlag::Deleted, true)
                .await?;
            if !record(worker, intent_id, Phase::Flagged).await {
                reconcile(worker, intent_id).await;
                return Ok(());
            }
        }
        if !phases.expunged {
            connection.expunge_uid(uid).await?;
            if !record(worker, intent_id, Phase::Expunged).await {
                reconcile(worker, intent_id).await;
                return Ok(());
            }
        }
    }
    // The move is done when the source UID is gone (spec/04
    // "Completion"); the destination arrives with the next sync.
    if connection
        .selection()
        .map(|selection| selection.name.as_str())
        != Some(target.remote_name.as_str())
    {
        connection.select(&target.remote_name).await?;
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
    /// The copy or move command was sent; the server may have run it.
    sent: bool,
    copied: Option<CopyReceipt>,
    flagged: bool,
    expunged: bool,
}

/// One phase as `intents.evidence_json` records it.
#[derive(Debug, Clone, Copy)]
enum Phase {
    Sent,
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

/// Record one phase. The next remote effect waits for this write so
/// recovery cannot run the command again without evidence of its first try.
async fn record(worker: &Worker, intent_id: &str, phase: Phase) -> bool {
    let intent = intent_id.to_owned();
    let now = worker.resources().now().as_millis();
    let recorded = worker
        .resources()
        .write(WritePriority::Sync, move |tx| {
            let stored = imap_intent_evidence(tx, &intent)?;
            let mut evidence = phases(stored.as_deref());
            match phase {
                Phase::Sent => evidence.sent = true,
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
    matches!(recorded, Ok(true))
}

/// Whether the destination mailbox holds the copied UID at the
/// destination's own epoch (spec/04 "Completion").
async fn destination_holds(
    connection: &mut Connection,
    destination: &str,
    receipt: CopyReceipt,
    _source_uid: NonZeroU32,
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
            finish_intent_done(tx, &intent, now)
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

/// Park the intent with the refusal the user sees.
async fn park(worker: &Worker, intent_id: &str, error: &'static str) {
    let intent = intent_id.to_owned();
    let now = worker.resources().now().as_millis();
    let _ = worker
        .resources()
        .write(WritePriority::Sync, move |tx| {
            park_intent(tx, &intent, error, now)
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
