//! The IMAP body queue (spec/04 "Sync loop" step 4): one small batch
//! per drain, opened messages first, then newest. Each fetch checks the
//! mailbox's epoch, reads `BODY.PEEK[]` (so reading never sets
//! `\Seen`), and lets the policy's identity check decide whether the
//! bytes are this message's before anything is published. A body that
//! fails the check is never attached: the occurrence's intents are
//! quarantined (`ambiguous_match`) and the pass's next identity
//! re-check resyncs the mailbox.

use std::num::NonZeroU32;

use sb_resources::imap_bodies::{
    BodyExpectation, FetchedImapBody, ImapBodyFailure, PendingImapBody, acquire_imap_body,
    pending_imap_bodies,
};
use sb_resources::sync::quarantine_occurrence_intents;
use sb_resources::{BodyValue, Connection, ImapError, QuarantineReason, WritePriority};

use super::Worker;
use crate::policy::Policy;

/// How many bodies one drain fetches before the pass runs again: a
/// batch small enough that a long backlog never starves sync.
const BODY_BATCH: usize = 8;

/// Fetch and commit up to [`BODY_BATCH`] of the account's pending
/// bodies. A transport failure ends the session, as any pass's does.
pub(super) async fn drain(
    worker: &Worker,
    account_id: &str,
    policy: Policy,
    connection: &mut Connection,
    opened: &[i64],
) -> Result<(), ImapError> {
    let id = account_id.to_owned();
    let first = opened.to_vec();
    let pending = worker
        .blocking(move |resources| {
            resources.read(|tx| pending_imap_bodies(tx, &id, &first, BODY_BATCH))
        })
        .await;
    let Ok(Ok(pending)) = pending else {
        return Ok(());
    };
    for body in pending {
        acquire(worker, account_id, policy, connection, &body).await?;
    }
    Ok(())
}

/// Fetch one body: the epoch check, the peek, the identity check, the
/// commit. A message whose bytes are not its own leaves the queue and
/// its occurrence's intents are quarantined.
async fn acquire(
    worker: &Worker,
    account_id: &str,
    policy: Policy,
    connection: &mut Connection,
    body: &PendingImapBody,
) -> Result<(), ImapError> {
    // The mailbox's epoch must still be the one the occurrence was
    // stored under (spec/04 step 4).
    let selection = connection.examine(&body.remote_name).await?.observation;
    if selection.uid_validity.get() != body.uidvalidity {
        return Ok(());
    }
    let Some(uid) = NonZeroU32::new(body.uid) else {
        return Ok(());
    };
    let mut bytes = Vec::new();
    let fetched = connection.fetch_body(uid, &mut bytes).await?.observation;
    if !matches!(fetched.body, BodyValue::Complete { .. }) {
        // NIL or no frame: nothing to attach, and nothing to publish.
        return Ok(());
    }

    let expectation = match policy.identity_header() {
        Some(_) => match &body.provider_key {
            Some(key) => BodyExpectation::ProviderKey(key.clone()),
            // A policy with an identity header and a message without a
            // provider key has nothing to compare: never attach.
            None => return Ok(()),
        },
        None => BodyExpectation::Headers {
            message_id: body.header_message_id.clone(),
            date: body.date_header,
        },
    };
    let fetched = FetchedImapBody {
        account_id: account_id.to_owned(),
        message_id: body.message_id,
        source_ref: format!("{}/{}/{}", body.mailbox_id, body.uidvalidity, body.uid),
        bytes,
    };
    let now = worker.resources().now();
    let (account, occurrence_id) = (account_id.to_owned(), body.occurrence_id);
    let outcome = worker
        .blocking(move |resources| acquire_imap_body(resources, fetched, &expectation, now))
        .await;
    match outcome {
        Ok(Ok(_)) => {}
        Ok(Err(ImapBodyFailure::Mismatch)) => {
            // Not this message's bytes: the occurrence's intents are
            // quarantined and the pass's identity re-check resyncs the
            // mailbox (spec/04 step 4).
            let _ = worker
                .resources()
                .write(WritePriority::Sync, move |tx| {
                    quarantine_occurrence_intents(
                        tx,
                        &account,
                        occurrence_id,
                        QuarantineReason::AmbiguousMatch,
                        now,
                    )
                })
                .await;
        }
        // A store failure leaves the message in the queue: the next
        // drain asks again.
        _ => {}
    }
    Ok(())
}
