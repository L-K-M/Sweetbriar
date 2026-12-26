//! The IMAP body queue (spec/04 "Sync loop" step 4): one small batch
//! per drain, opened messages first, then newest. The mailbox's epoch
//! is checked as it is selected, each fetch reads `BODY.PEEK[]` (so
//! reading never sets `\Seen`), and the policy's identity check decides
//! whether the bytes are this message's before anything is published. A
//! body that fails the check is never attached: the occurrence's intents
//! are quarantined (`ambiguous_match`) and the pass's next identity
//! re-check resyncs the mailbox. A body that couldn't be fetched waits
//! ([`FailedBodies`]) while the queue goes on with the others.

use std::collections::{HashMap, HashSet, VecDeque};
use std::num::NonZeroU32;
use std::time::{Duration, Instant};

use sb_resources::imap_bodies::{
    BodyExpectation, FetchedImapBody, ImapBodyFailure, PendingImapBody, acquire_imap_body,
    pending_imap_bodies,
};
use sb_resources::sync::quarantine_occurrence_intents;
use sb_resources::{BodyValue, Connection, ImapError, QuarantineReason, WritePriority};

use super::{MAX_PENDING_BODIES, Queues, Worker};
use crate::policy::Policy;

/// How many bodies one drain fetches before the worker looks for other
/// work: a batch small enough that a long backlog never starves sync.
const BODY_BATCH: usize = 8;

/// Bodies read from the store's queue at once. The read sorts every
/// message without a body, so a long backlog doesn't pay for it each
/// drain.
const BODY_READ: usize = 16 * BODY_BATCH;

/// How long a body waits after its first failure that counts; each
/// further one doubles it, up to [`MAX_BODY_WAIT`].
const FIRST_BODY_WAIT: Duration = Duration::from_secs(30);
const MAX_BODY_WAIT: Duration = Duration::from_secs(6 * 60 * 60);

/// The bodies to fetch, as the store's queue stood when they were read.
/// A pass and a wake start it over, since either may put a message first.
#[derive(Debug, Default)]
pub(super) struct BodyQueue {
    pending: VecDeque<PendingImapBody>,
    /// The store had no more than was last read from it.
    exhausted: bool,
}

impl BodyQueue {
    fn has_more(&self) -> bool {
        !(self.exhausted && self.pending.is_empty())
    }
}

/// Bodies whose fetch failed, each left out of the queue until its wait
/// ends, so one the server refuses never holds back the ones behind it.
/// In memory only: a relaunch tries them again.
#[derive(Debug, Default)]
pub(super) struct FailedBodies {
    by_message: HashMap<i64, (u32, Instant)>,
    /// How many bodies the worker has acquired.
    pub(super) acquired: u64,
}

impl FailedBodies {
    /// Record a failure of `message_id`'s body. A dropped connection is
    /// seldom the body's doing, so the first one costs no wait
    /// (`session_lost`).
    fn failed(&mut self, message_id: i64, session_lost: bool, now: Instant) {
        let (failures, until) = self.by_message.entry(message_id).or_insert((0, now));
        *failures = failures.saturating_add(1);
        let counted = if session_lost {
            *failures - 1
        } else {
            *failures
        };
        *until = now
            + match counted.checked_sub(1) {
                None => Duration::ZERO,
                Some(doublings) => FIRST_BODY_WAIT
                    .saturating_mul(1_u32.checked_shl(doublings).unwrap_or(u32::MAX))
                    .min(MAX_BODY_WAIT),
            };
    }

    fn acquired(&mut self, message_id: i64) {
        self.acquired += 1;
        self.by_message.remove(&message_id);
    }

    /// The messages whose wait hasn't ended at `now`.
    fn waiting(&self, now: Instant) -> HashSet<i64> {
        self.by_message
            .iter()
            .filter(|(_, (_, until))| now < *until)
            .map(|(id, _)| *id)
            .collect()
    }
}

/// Fetch and commit up to [`BODY_BATCH`] of the account's pending
/// bodies, the `opened` ones first, and answer whether more are left. A
/// wake stops the batch early, since it may be a message the user just
/// opened. A transport failure ends the session, as any pass's does.
pub(super) async fn drain(
    worker: &Worker,
    account_id: &str,
    policy: Policy,
    connection: &mut Connection,
    queues: &mut Queues,
) -> Result<bool, ImapError> {
    let Queues {
        opened,
        failed,
        bodies: queue,
        wake,
        ..
    } = queues;
    if queue.pending.is_empty() && !queue.exhausted {
        let waiting = failed.waiting(Instant::now());
        // Waiting messages stay in the store's queue, so ask for that many
        // more: a run of them ahead can't fill every batch.
        let limit = (BODY_READ + waiting.len()).min(MAX_PENDING_BODIES);
        let id = account_id.to_owned();
        let first = opened.ids(account_id);
        let pending = worker
            .blocking(move |resources| {
                resources.read(|tx| pending_imap_bodies(tx, &id, &first, limit))
            })
            .await;
        let Ok(Ok(pending)) = pending else {
            return Ok(false);
        };
        queue.exhausted = pending.len() < limit;
        queue.pending = pending
            .into_iter()
            .filter(|body| !waiting.contains(&body.message_id))
            .collect();
        // Nothing but waiting ones: another read says the same.
        queue.exhausted |= queue.pending.is_empty();
    }

    let mut selected = None;
    for _ in 0..BODY_BATCH {
        let Some(body) = queue.pending.pop_front() else {
            break;
        };
        match acquire(worker, account_id, policy, connection, &body, &mut selected).await {
            Ok(true) => failed.acquired(body.message_id),
            Ok(false) => failed.failed(body.message_id, false, Instant::now()),
            Err(error) => {
                let session_lost = !super::is_refusal(&error);
                failed.failed(body.message_id, session_lost, Instant::now());
                return Err(error);
            }
        }
        if wake.has_changed().unwrap_or(false) {
            return Ok(true);
        }
    }
    Ok(queue.has_more())
}

/// Fetch one body: the epoch check, the peek, the identity check, the
/// commit. A message whose bytes are not its own gets none and its
/// occurrence's intents are quarantined. Answers whether the message has
/// its body now. `selected` is the mailbox and epoch this batch selected
/// last: an epoch can't change while its mailbox stays selected.
async fn acquire(
    worker: &Worker,
    account_id: &str,
    policy: Policy,
    connection: &mut Connection,
    body: &PendingImapBody,
    selected: &mut Option<(i64, u32)>,
) -> Result<bool, ImapError> {
    // The mailbox's epoch must still be the one the occurrence was
    // stored under (spec/04 step 4).
    let epoch = match *selected {
        Some((mailbox_id, epoch)) if mailbox_id == body.mailbox_id => epoch,
        _ => {
            let selection = connection.examine(&body.remote_name).await?.observation;
            selection.uid_validity.get()
        }
    };
    *selected = Some((body.mailbox_id, epoch));
    if epoch != body.uidvalidity {
        return Ok(false);
    }
    let Some(uid) = NonZeroU32::new(body.uid) else {
        return Ok(false);
    };
    let mut bytes = Vec::new();
    let fetched = connection.fetch_body(uid, &mut bytes).await?.observation;
    if !matches!(fetched.body, BodyValue::Complete { .. }) {
        // NIL or no frame: nothing to attach, and nothing to publish.
        return Ok(false);
    }

    let expectation = match policy.identity_header() {
        Some(_) => match &body.provider_key {
            Some(key) => BodyExpectation::ProviderKey(key.clone()),
            // A policy with an identity header and a message without a
            // provider key has nothing to compare: never attach.
            None => return Ok(false),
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
        Ok(Ok(_)) => return Ok(true),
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
        // A store failure leaves the message in the queue: a later
        // drain asks again.
        _ => {}
    }
    Ok(false)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_failed_body_waits_longer_each_time_and_a_lost_session_counts_from_the_second() {
        let start = Instant::now();
        let mut failed = FailedBodies::default();

        failed.failed(1, true, start);
        assert!(failed.waiting(start).is_empty(), "a dropped connection");
        failed.failed(1, true, start);
        failed.failed(2, false, start);
        assert_eq!(failed.waiting(start), HashSet::from([1, 2]));
        assert!(failed.waiting(start + FIRST_BODY_WAIT).is_empty());

        failed.failed(2, false, start);
        assert_eq!(
            failed.waiting(start + FIRST_BODY_WAIT),
            HashSet::from([2]),
            "the second failure waits twice as long"
        );
        for _ in 0..60 {
            failed.failed(2, false, start);
        }
        assert!(failed.waiting(start + MAX_BODY_WAIT).is_empty());

        failed.failed(1, false, start);
        failed.acquired(1);
        assert_eq!(failed.waiting(start), HashSet::from([2]));
    }
}
