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
    imap_intent_target, record_imap_evidence, recover_imap_intents,
};
use sb_resources::{
    Connection, CopyReceipt, HeaderBytes, HeaderCoverage, HeaderFetchMode, HeaderRequest,
    ImapError, IntentFlag, QuarantineReason, SystemFlag, WritePriority, park_intent,
    quarantine_intent_because, record_intent_failure,
};

use super::Worker;
use crate::policy::Policy;

/// How many intents one drain runs before the worker looks for other
/// work.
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
            recover_imap_intents(tx, &id, now)
        })
        .await;
    // A failed write leaves them for the next session's recovery.
    if matches!(moved, Ok(moved) if moved > 0) {
        worker.statuses().rows_changed();
    }
}

/// Run a batch of the account's claimable intents and answer whether more
/// may be left; `filed` becomes true once one put a message into another
/// mailbox. A transport failure ends the session, as a pass's does; the
/// interrupted intent returns to `pending` at the next session.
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
    let Some(phases) = phases(claimed.evidence.as_deref()) else {
        // Unreadable evidence cannot authorize a second attempt.
        quarantine(worker, &intent_id, QuarantineReason::AmbiguousMatch).await;
        return Ok(());
    };
    // The first pass after a drop may already have seen the source go.
    // It can still be checked for completion, never mutated in that state.
    let checking_move = phases.sent
        && matches!(claimed.action, ImapIntentAction::Move { .. })
        && matches!(target.state.as_str(), "vanish_pending" | "vanished");
    if target.state != "present" && !checking_move {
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
    // A sent filing first verifies its destination. The source may be
    // gone. A fallback deletion has its own live check after reselecting.
    if (!phases.sent || matches!(claimed.action, ImapIntentAction::Flags(_)))
        && !live_target(policy, connection, &target, uid).await?
    {
        quarantine(worker, &intent_id, QuarantineReason::AmbiguousMatch).await;
        return Ok(());
    }

    let acted = match claimed.action {
        ImapIntentAction::Move {
            destination,
            source,
        }
        | ImapIntentAction::Copy {
            destination,
            source,
        } => {
            if source != target.mailbox_id {
                quarantine(worker, &intent_id, QuarantineReason::AmbiguousMatch).await;
                return Ok(());
            }
            file(
                worker,
                account_id,
                policy,
                connection,
                &intent_id,
                &target,
                uid,
                destination,
                matches!(claimed.action, ImapIntentAction::Move { .. }),
                phases,
            )
            .await
        }
        ImapIntentAction::Flags(change) => {
            let flag = match change.flag {
                IntentFlag::Seen => SystemFlag::Seen,
                IntentFlag::Flagged => SystemFlag::Flagged,
            };
            if phases.sent {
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
            } else if !record(
                worker,
                &intent_id,
                Phase::Sent {
                    bridge: None,
                    fallback: false,
                },
            )
            .await
            {
                reconcile(worker, &intent_id).await;
                return Ok(());
            }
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
    let holds = observed.is_some_and(|flags| requested_flag_holds(&flags, flag, set));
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
    policy: Policy,
    connection: &mut Connection,
    intent_id: &str,
    target: &ImapIntentTarget,
    uid: NonZeroU32,
    destination: i64,
    removes_source: bool,
    phases: Phases,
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
    let supports = |name| {
        connection
            .capabilities()
            .iter()
            .any(|cap| cap.to_string().eq_ignore_ascii_case(name))
    };
    // Keep the original command across a reconnect. Losing MOVE must
    // never turn a server-side move into permission to delete the source.
    let fallback = if phases.sent {
        phases.fallback
    } else {
        removes_source && !supports("MOVE")
    };
    if fallback && (policy != Policy::GenericImap || !removes_source || !supports("UIDPLUS")) {
        quarantine(worker, intent_id, QuarantineReason::AmbiguousMatch).await;
        return Ok(());
    }

    let mut bridge = phases.bridge;
    let mut receipt = phases.copied;
    if !phases.sent {
        if policy == Policy::ProtonBridge {
            let status = connection.status(&dest_name).await?.observation;
            let Some(uid_next) = status.uid_next else {
                quarantine(worker, intent_id, QuarantineReason::AmbiguousMatch).await;
                return Ok(());
            };
            bridge = Some(Checkpoint {
                uid_validity: status.uid_validity,
                uid_next,
            });
        }
        // One durable write before sending, including the lower bound
        // for the identity search if the reply never reaches us.
        if !record(worker, intent_id, Phase::Sent { bridge, fallback }).await {
            reconcile(worker, intent_id).await;
            return Ok(());
        }
        let mut pending = None;
        let mut invalid = false;
        let sent = if removes_source && !fallback {
            connection
                .move_uid_with_receipt(uid, &dest_name, |reported| {
                    if let Some(receipt) = reported {
                        pending = Some(submit_phase(worker, intent_id, Phase::Copied(receipt)));
                    } else {
                        invalid = true;
                    }
                })
                .await
        } else {
            connection.copy_uid(uid, &dest_name).await
        };
        // The writer accepted the untagged receipt before we waited for
        // completion. Check its commit even if the session then dropped.
        receipt = sent.as_ref().ok().and_then(|reply| reply.observation);
        let saved = match (pending, receipt) {
            (Some(write), _) => matches!(write.await, Ok(true)),
            (None, Some(receipt)) => record(worker, intent_id, Phase::Copied(receipt)).await,
            (None, None) => true,
        };
        if invalid || !saved {
            // Do not later infer success from source absence alone.
            quarantine(worker, intent_id, QuarantineReason::AmbiguousMatch).await;
            return sent.map(|_| ());
        }
        if let Err(ImapError::Refused { .. }) = sent {
            record(worker, intent_id, Phase::Refused).await;
        }
        sent?;
    }

    if policy == Policy::ProtonBridge && receipt.is_none() {
        let Some(found) = bridge_destination(connection, &dest_name, bridge, target).await? else {
            quarantine(worker, intent_id, QuarantineReason::AmbiguousMatch).await;
            return Ok(());
        };
        if !record(worker, intent_id, Phase::Copied(found)).await {
            reconcile(worker, intent_id).await;
            return Ok(());
        }
    } else if let Some(receipt) = receipt {
        if !destination_holds(connection, &dest_name, receipt, policy, target, bridge).await? {
            quarantine(worker, intent_id, QuarantineReason::AmbiguousMatch).await;
            return Ok(());
        }
    } else {
        // Only generic moves without a receipt can use source absence
        // alone. Never repeat an uncertain COPY or proceed to deletion.
        if removes_source && !connection.uid_exists(uid).await?.observation {
            finish(worker, intent_id).await;
        } else {
            quarantine(worker, intent_id, QuarantineReason::AmbiguousMatch).await;
        }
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
    if !connection.uid_exists(uid).await?.observation {
        finish(worker, intent_id).await;
        return Ok(());
    }
    if !fallback || target.state != "present" || phases.expunged {
        quarantine(worker, intent_id, QuarantineReason::AmbiguousMatch).await;
        return Ok(());
    }

    // Phase 2 and 3: the source goes only after the destination is
    // proven, and only through the recorded phases.
    // A dropped STORE may have succeeded before its reply was lost.
    // Do not repeat it, or expunge if someone has since cleared the mark.
    let deleted = if phases.sent {
        let Some(flags) = connection.fetch_uid_flags(uid).await?.observation else {
            quarantine(worker, intent_id, QuarantineReason::AmbiguousMatch).await;
            return Ok(());
        };
        requested_flag_holds(&flags, SystemFlag::Deleted, true)
    } else {
        false
    };
    if phases.flagged && !deleted {
        quarantine(worker, intent_id, QuarantineReason::AmbiguousMatch).await;
        return Ok(());
    }
    if !deleted {
        connection
            .store_flag(uid, SystemFlag::Deleted, true)
            .await?;
    }
    if !phases.flagged && !record(worker, intent_id, Phase::Flagged).await {
        reconcile(worker, intent_id).await;
        return Ok(());
    }
    connection.expunge_uid(uid).await?;
    if !record(worker, intent_id, Phase::Expunged).await {
        reconcile(worker, intent_id).await;
        return Ok(());
    }
    let gone = !connection.uid_exists(uid).await?.observation;
    if gone {
        finish(worker, intent_id).await;
    } else {
        reconcile(worker, intent_id).await;
    }
    Ok(())
}

/// The destination epoch and first possible new UID before a Bridge filing.
#[derive(Debug, Clone, Copy)]
struct Checkpoint {
    uid_validity: NonZeroU32,
    uid_next: NonZeroU32,
}

/// The phases an intent has proven on the server.
#[derive(Debug, Default, Clone, Copy)]
struct Phases {
    /// The copy or move command was sent and not refused; the server
    /// may have run it.
    sent: bool,
    bridge: Option<Checkpoint>,
    fallback: bool,
    copied: Option<CopyReceipt>,
    flagged: bool,
    expunged: bool,
}

/// One phase as `intents.evidence_json` records it.
#[derive(Debug, Clone, Copy)]
enum Phase {
    Sent {
        bridge: Option<Checkpoint>,
        fallback: bool,
    },
    /// The sent command was answered with a NO, which leaves both
    /// mailboxes as they were (RFC 3501 COPY, RFC 6851 MOVE).
    Refused,
    Copied(CopyReceipt),
    Flagged,
    Expunged,
}

fn phases(evidence: Option<&str>) -> Option<Phases> {
    let Some(evidence) = evidence else {
        return Some(Phases::default());
    };
    let value: serde_json::Value = serde_json::from_str(evidence).ok()?;
    let uid = |v: &serde_json::Value| NonZeroU32::new(u32::try_from(v.as_u64()?).ok()?);
    let sent = value.get("sent")?.as_bool()?;
    let copied = match &value["copied"] {
        serde_json::Value::Null => None,
        copy => Some(CopyReceipt {
            uid_validity: uid(&copy["uid_validity"])?,
            destination_uid: uid(&copy["destination_uid"])?.get(),
        }),
    };
    let bridge = match &value["bridge"] {
        serde_json::Value::Null => None,
        checkpoint => Some(Checkpoint {
            uid_validity: uid(&checkpoint["uid_validity"])?,
            uid_next: uid(&checkpoint["uid_next"])?,
        }),
    };
    let flagged = value["flagged"].as_bool().unwrap_or(false);
    let expunged = value["expunged"].as_bool().unwrap_or(false);
    if (!sent && copied.is_some()) || (flagged && copied.is_none()) || (expunged && !flagged) {
        return None;
    }
    Some(Phases {
        sent,
        bridge,
        // Older evidence never said which command ran. Only an explicit
        // deletion phase proves that it was a copy-and-delete.
        fallback: value["fallback"].as_bool().unwrap_or(flagged),
        copied,
        flagged,
        expunged,
    })
}

/// Record one phase. The next remote effect waits for this write so
/// recovery cannot run the command again without evidence of its first try.
async fn record(worker: &Worker, intent_id: &str, phase: Phase) -> bool {
    matches!(submit_phase(worker, intent_id, phase).await, Ok(true))
}

/// Enqueue synchronously. Dropping the command future cannot cancel
/// the writer's transaction once it has received the receipt.
fn submit_phase(worker: &Worker, intent_id: &str, phase: Phase) -> sb_resources::WriteFuture<bool> {
    let intent = intent_id.to_owned();
    let now = worker.resources().now().as_millis();
    worker.resources().write(WritePriority::Sync, move |tx| {
        let stored = imap_intent_evidence(tx, &intent)?;
        let Some(mut evidence) = phases(stored.as_deref()) else {
            return Ok(false);
        };
        match phase {
            Phase::Sent { bridge, fallback } => {
                evidence.sent = true;
                evidence.bridge = bridge;
                evidence.fallback = fallback;
            }
            Phase::Refused => evidence = Phases::default(),
            Phase::Copied(receipt) => evidence.copied = Some(receipt),
            Phase::Flagged => evidence.flagged = true,
            Phase::Expunged => evidence.expunged = true,
        }
        let json = serde_json::json!({
            "v": 1,
            "sent": evidence.sent,
            "fallback": evidence.fallback,
            "bridge": evidence.bridge.map(|checkpoint| serde_json::json!({
                "uid_validity": checkpoint.uid_validity.get(),
                "uid_next": checkpoint.uid_next.get(),
            })),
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
}

/// Whether the destination mailbox holds the copied UID at the
/// destination's own epoch (spec/04 "Completion").
async fn destination_holds(
    connection: &mut Connection,
    destination: &str,
    receipt: CopyReceipt,
    policy: Policy,
    target: &ImapIntentTarget,
    bridge: Option<Checkpoint>,
) -> Result<bool, ImapError> {
    let selection = connection.examine(destination).await?.observation;
    if selection.uid_validity.get() != receipt.uid_validity.get() {
        return Ok(false);
    }
    let Some(uid) = NonZeroU32::new(receipt.destination_uid) else {
        return Ok(false);
    };
    if bridge.is_some_and(|checkpoint| {
        checkpoint.uid_validity != selection.uid_validity || uid < checkpoint.uid_next
    }) {
        return Ok(false);
    }
    live_target(policy, connection, target, uid).await
}

/// Bridge can reuse UIDs. Without a receipt only a unique provider key
/// among the destination's new arrivals identifies this filing.
async fn bridge_destination(
    connection: &mut Connection,
    destination: &str,
    checkpoint: Option<Checkpoint>,
    target: &ImapIntentTarget,
) -> Result<Option<CopyReceipt>, ImapError> {
    let (Some(checkpoint), Some(key)) = (checkpoint, target.provider_key.as_deref()) else {
        return Ok(None);
    };
    let selection = connection.examine(destination).await?.observation;
    if selection.uid_validity != checkpoint.uid_validity {
        return Ok(None);
    }
    let inventory = connection.uid_inventory().await?;
    if !inventory.notices.is_empty() {
        return Ok(None);
    }
    let uids = inventory.observation.uids;
    let first = uids.partition_point(|uid| *uid < checkpoint.uid_next);
    let policy = Policy::ProtonBridge;
    let field = policy.identity_header().expect("Bridge has a provider id");
    let mut found = None;
    for chunk in uids[first..].chunks(HeaderRequest::MAX_UIDS) {
        let request = HeaderRequest::new(
            chunk.to_vec(),
            vec![field.to_owned()],
            HeaderFetchMode::Full,
        )
        .expect("a bounded identity request is valid");
        let fetched = connection.fetch_headers(&request).await?.observation;
        if fetched.coverage != HeaderCoverage::Complete {
            return Ok(None);
        }
        for row in fetched.rows {
            let HeaderBytes::Full(fields) = row.headers else {
                return Ok(None);
            };
            let Some(candidate) = policy.grouping_key(&fields) else {
                return Ok(None);
            };
            if candidate == key {
                if found.is_some() {
                    return Ok(None);
                }
                found = Some(CopyReceipt {
                    uid_validity: selection.uid_validity,
                    destination_uid: row.uid.get(),
                });
            }
        }
    }
    Ok(found)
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
            Ok(fetched.coverage == HeaderCoverage::Complete
                && target.provider_key.is_some()
                && policy.grouping_key(raw_fields) == target.provider_key)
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
            record_intent_failure(tx, &intent, "could not confirm the change", now).map(|_| ())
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
