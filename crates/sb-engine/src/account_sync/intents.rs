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
    imap_account_generation, imap_intent_target,
};
use sb_resources::{
    Connection, HeaderBytes, HeaderFetchMode, HeaderRequest, ImapError, IntentFlag,
    QuarantineReason, SystemFlag, WritePriority, finish_intent_done, park_intent,
    quarantine_intent_because, return_intent_to_pending,
};

use super::Worker;
use crate::policy::Policy;

/// How many intents one drain runs before the pass runs again.
const MAX_INTENTS_PER_DRAIN: usize = 8;

/// Run the account's claimable intents. A transport failure ends the
/// session, as a pass's does; the intent it interrupted is left
/// `in_flight` and returns to `pending` at the next startup recovery.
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
    // The live target check, by policy (spec/04 step 1).
    if !live_target(policy, connection, &target, uid).await? {
        quarantine(worker, &intent_id, QuarantineReason::AmbiguousMatch).await;
        return Ok(());
    }

    match claimed.action {
        ImapIntentAction::Flags(change) => {
            let flag = match change.flag {
                IntentFlag::Seen => SystemFlag::Seen,
                IntentFlag::Flagged => SystemFlag::Flagged,
            };
            // Step 2 and 3: `UID STORE … FLAGS.SILENT`, then a
            // confirming `UID FETCH <uid> (FLAGS)`.
            let stored = connection.store_flag(uid, flag, change.set).await;
            if let Err(ImapError::Command { .. }) = stored {
                // A NO that will persist (spec/04 "Act").
                park(worker, &intent_id, "the server refused the flag change").await;
                return Ok(());
            }
            stored?;
            let observed = connection.fetch_uid_flags(uid).await?.observation;
            let holds = observed.is_some_and(|flags| {
                flags
                    .iter()
                    .any(|name| name.eq_ignore_ascii_case(flag.as_str()))
                    == change.set
            });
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
