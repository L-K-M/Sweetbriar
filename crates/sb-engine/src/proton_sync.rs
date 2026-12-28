//! Proton accounts' sync workers (spec/04-sync-proton "Sync loop"
//! steps 1 and 2). An account with a session in memory gets one
//! worker: it reads the event cursor before listing, reconciles the
//! labels through the `proton_api` policy, commits the metadata listing
//! page by page with its checkpoint, and finishes with Proton's
//! per-label totals. A crash or restart resumes from the last committed
//! page. Then it follows the events from that cursor, each response
//! applied with its new cursor, until a refresh asks for the bootstrap
//! again.
//!
//! The worker takes the account's session from the engine's map before
//! every request, so signing in again hands it the new session and a
//! disconnect, which removes the session, ends it.

use crate::account_health::{LiveCondition, LiveStatus};
use crate::account_sync::{AccountJobs, nudged};
use crate::engine::{Engine, Spawn, Worker, validate_idempotency_key};
use crate::policy::proton_api;
use crate::proton::{
    RestoreFailure, Sessions, is_active, mark_session_refused, restore_proton_account,
};
use crate::proton_send::{
    DRAFTS_LABEL, Evidence, SENT_LABEL, SendBackoff, SendEvidence, submit_queued_attempts,
};
use crate::proton_verification::ProtonVerifications;
use crate::replies;
use crate::threads::schedule_threads;
use sb_resources::proton_bodies::{
    BodyFailure, MAX_PENDING_BODIES, PendingBody, acquire_proton_body, bump_key_generation,
    pending_proton_bodies, record_body_failure,
};
use sb_resources::proton_sync::{
    BreakerResolution, EventChunk, ListedPage, ProtonChange, ProtonListingState, RereadMessage,
    anchor, apply_event_chunk, apply_reread_message, begin_listing, checkpoint, commit_listed_page,
    finish_listing, listed_message, reconcile_proton_labels, record_refusal,
    refresh_proton_identities, withhold_unlisted,
};
use sb_resources::{
    APP_IDENTITY_REFUSED_REASON, AccountKind, AccountState, ApiCode, BackoffKind, EventAction,
    EventBatch, EventId, HUMAN_VERIFICATION_REASON, KeyStore, ListingAnchor, PROTON_MAX_PAGE_SIZE,
    ProtonAccount, ProtonClient, ProtonError, Receipt, RequestPriority, Secret, Session,
    StoreError, StoredAccount, Transaction, WaitReason, WritePriority, accounts,
    clear_account_intents_waiting, earliest_hold_until, mark_send_accepted, pause_for_reason,
    proton_account, proton_identities, queue_due_held, recover_proton_submitting,
    resolve_account_breaker_event, run_once, set_account_intents_waiting, unknown_proton_attempts,
};

use std::collections::{BTreeSet, HashSet, VecDeque};
use std::future::Future;
use std::sync::Arc;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;
use tokio::sync::watch;

/// Messages per listed page: the most the transport asks for. A page
/// shorter than this ends the listing, so it must not exceed the
/// transport's limit.
const PAGE_SIZE: u32 = PROTON_MAX_PAGE_SIZE;
/// `resolve_breaker_event`'s name in `command_receipts` (spec/07).
const RESOLVE_BREAKER_EVENT: &str = "resolve_breaker_event";
/// The first wait after a failed attempt; it doubles up to
/// [`MAX_RETRY_DELAY`] (spec/04 "Backoff": 1 s to 5 min).
const FIRST_RETRY_DELAY: Duration = Duration::from_secs(1);
const MAX_RETRY_DELAY: Duration = Duration::from_secs(5 * 60);
/// How long the worker waits between event polls while the app is
/// active (spec/04 "Sync loop" step 2).
const ACTIVE_POLL_INTERVAL: Duration = Duration::from_secs(30);
/// How long it waits while the app is inactive, the cadence it starts
/// on (spec/04 "Sync loop" step 2; `set_app_active`, spec/07).
const INACTIVE_POLL_INTERVAL: Duration = Duration::from_secs(2 * 60);
/// Message changes per write: a listed page's worth, which fits the
/// store's write budget. A longer response is applied in chunks, its
/// cursor moving with the last; each change carries the message's full
/// state, so replaying a chunk after a crash is harmless.
const CHANGES_PER_WRITE: usize = PAGE_SIZE as usize;
/// Bodies per queue round: small enough that an event poll follows
/// promptly (spec/04 "Sync loop" step 3: events stay timely).
const BODY_BATCH: usize = 20;
/// Bodies read from the store's queue at once. The read sorts every
/// message without a body, so a long backlog doesn't pay for it each
/// round.
const BODY_READ: usize = 6 * BODY_BATCH;

mod intents;

/// The provider keys the user opened, per Proton account, most recent
/// first and bounded (spec/04 "Acquire bodies": opened first, then
/// newest). In memory only.
#[derive(Default)]
pub(crate) struct ProtonOpened {
    state: Mutex<std::collections::HashMap<String, Vec<String>>>,
}

impl ProtonOpened {
    /// Note an open, making `provider_key` the account's most recent.
    pub(crate) fn note(&self, account_id: &str, provider_key: String) {
        let mut state = self.state.lock().expect("the opened-body lock poisoned");
        let opened = state.entry(account_id.to_owned()).or_default();
        opened.retain(|key| key != &provider_key);
        opened.insert(0, provider_key);
        opened.truncate(MAX_PENDING_BODIES);
    }

    /// The account's opened keys, most recent first.
    pub(crate) fn keys(&self, account_id: &str) -> Vec<String> {
        self.state
            .lock()
            .expect("the opened-body lock poisoned")
            .get(account_id)
            .cloned()
            .unwrap_or_default()
    }
}

/// Why an attempt stopped short of finishing the listing.
#[derive(Debug)]
pub(crate) enum Halt {
    /// The worker was told to stop (shutdown or a restore's quiesce).
    Stopped,
    /// Proton asked for the listing again (spec/04 "Refresh").
    Refresh,
    /// The account has no session any more: disconnected, or its
    /// refresh was refused and it needs attention.
    Ended,
    /// A failure worth another attempt from the checkpoint: Proton
    /// unavailable, a stale or non-advancing listing, an undecodable
    /// response, or a store conflict with a concurrent change.
    Retry,
}

impl From<StoreError> for Halt {
    fn from(_: StoreError) -> Self {
        Self::Retry
    }
}

/// What a look for answers did (spec/05 "Answers").
#[derive(Clone, Copy)]
struct Replies {
    /// A send or a reminder was settled.
    settled: bool,
    /// Another one waits for a body.
    undecided: bool,
}

/// The bodies to fetch before the next event poll.
#[derive(Default)]
struct BodyQueue {
    pending: VecDeque<PendingBody>,
    /// The store had no more than was last read from it.
    exhausted: bool,
    /// The last hint was answered before any body was fetched, so the next
    /// one waits for a body: hints can come faster than they are answered.
    owes_body: bool,
}

impl BodyQueue {
    fn has_more(&self) -> bool {
        !(self.exhausted && self.pending.is_empty())
    }
}

/// How one body's fetch ended, when nothing went wrong on the way.
enum BodyOutcome {
    /// Committed, or its failure recorded: it left the queue.
    Settled,
    /// Proton answered with another message.
    OtherMessage,
}

/// Why a body's fetch stopped (spec/04 "Sync loop" step 3).
enum FetchError {
    /// The response named another message than the one requested.
    UnexpectedMessage,
    /// A message response or attachment data packet exceeded the
    /// transport's bound.
    TooLarge,
    /// The account has no session any more.
    Ended,
    /// Proton or the network refused; the attempt retries.
    Retry,
}

impl From<Halt> for FetchError {
    /// A refusal's halt: an account-state refusal ends the worker,
    /// every other one retries.
    fn from(halt: Halt) -> Self {
        match halt {
            Halt::Ended => Self::Ended,
            _ => Self::Retry,
        }
    }
}

/// The identities' address ids and the failed key ids, which a key
/// change is a change to (spec/02 `key_generation`).
fn key_state(keys: &dyn KeyStore) -> (BTreeSet<String>, BTreeSet<String>) {
    (
        keys.identities()
            .iter()
            .map(|identity| identity.id.clone())
            .collect(),
        keys.failed().iter().cloned().collect(),
    )
}

impl Engine {
    /// Start a worker for every Proton account with a session: after
    /// open's restore, or after a backup restore resumes the workers.
    pub(crate) fn schedule_proton_sync(&self) {
        let jobs = Arc::clone(self.account_jobs());
        let sessions = Arc::clone(&self.proton_sessions);
        let opened = Arc::clone(&self.proton_opened);
        let evidence = Arc::clone(&self.send_evidence);
        let verifications = Arc::clone(&self.proton_verifications);
        let _ = self.spawn_worker(move |worker| async move {
            let accounts = worker.blocking(|resources| resources.read(accounts)).await;
            if let Ok(Ok(accounts)) = accounts {
                start_all(
                    &worker,
                    &jobs,
                    &sessions,
                    &opened,
                    &evidence,
                    &verifications,
                    &accounts,
                )
                .await;
            }
        });
    }
}

impl Engine {
    /// Test seam: the account's coverage (spec/04-sync-proton
    /// "Coverage"); the service exposes it with the health window.
    #[cfg(any(test, feature = "test-seams"))]
    #[doc(hidden)]
    pub async fn proton_coverage(
        &self,
        account_id: &str,
    ) -> Result<sb_resources::proton_sync::ProtonCoverage, crate::EngineError> {
        let id = account_id.to_owned();
        self.read_through(move |resources| {
            resources.read(|tx| sb_resources::proton_sync::proton_coverage(tx, &id))
        })
        .await
    }

    /// Test seam: make every account worker poll its events now rather
    /// than at its next poll (spec/04 polls after a local mutation too,
    /// M3).
    #[cfg(any(test, feature = "test-seams"))]
    #[doc(hidden)]
    pub fn poll_proton_events(&self) {
        self.account_jobs().poll_now();
    }

    /// Test seam: wake a Proton poll wait so it re-reads the injected
    /// clock (spec/11), the way a test advances the maintenance
    /// scheduler's clock. It changes no poll's schedule itself.
    #[cfg(any(test, feature = "test-seams"))]
    #[doc(hidden)]
    pub fn wake_proton_poll(&self) {
        self.account_jobs().poll_wait().notify_one();
    }

    /// `retry_connections()` (spec/07 "Account management"): a lifecycle
    /// signal, not a command, for a Mac that woke or whose network
    /// changed. Every worker connects now instead of waiting out its
    /// backoff, and replaces a session from before; a wait the server
    /// asked for keeps its time.
    pub fn retry_connections(&self) {
        self.account_jobs().retry_connections();
    }

    /// `set_app_active(active)` (spec/07 "Account management"): a
    /// lifecycle signal, not a command. No key, no receipt, nothing
    /// stored. A Proton worker waits 30 s between event polls while
    /// the app is active and 2 min otherwise (spec/04 "Sync loop"
    /// step 2); it starts inactive, and the wait recomputes its
    /// deadline when the signal changes, so a switch takes effect
    /// without waiting out a running 2-min wait.
    pub fn set_app_active(&self, active: bool) {
        self.account_jobs().set_app_active(active);
    }

    /// `check_for_new_mail()` (spec/07 "Account management", Mailbox →
    /// Get New Mail): a lifecycle signal like `set_app_active`. It wakes
    /// every account worker resting between polls, as a local change
    /// does (spec/04), so each syncs now rather than at its next poll.
    /// A call within 5 s of one that woke them changes nothing.
    pub fn check_for_new_mail(&self) {
        let now = self.resources().now().as_millis();
        self.account_jobs().check_for_new_mail(now);
    }

    /// `resolve_breaker_event(key, id, resolution)` (spec/07 "Safety",
    /// spec/04-sync-proton and 04-sync-imap "The breaker"): Accept
    /// applies an event's withheld disappearances and Keep leaves them
    /// withheld. Either lifts the account's pause, classifying what it
    /// held. A repeated key answers its stored receipt and resolves
    /// nothing again; an unknown event is `NotFound`.
    pub async fn resolve_breaker_event(
        &self,
        idempotency_key: &str,
        event_id: &str,
        resolution: BreakerResolution,
    ) -> Result<Receipt, crate::EngineError> {
        validate_idempotency_key(idempotency_key)?;
        let (key, id) = (idempotency_key.to_owned(), event_id.to_owned());
        let receipt = self
            .command(move |worker| async move {
                let now = worker.resources().now();
                worker
                    .resources()
                    .write(WritePriority::User, move |tx| {
                        run_once(tx, &key, RESOLVE_BREAKER_EVENT, now, |tx| {
                            resolve_account_breaker_event(tx, &id, resolution, now)?;
                            Ok("{}".to_owned())
                        })
                    })
                    .await
                    .map_err(crate::EngineError::from)
            })
            .await?;
        // The event was accepted or kept: the health row changed
        // (plan M2.7b2).
        self.worker_statuses().rows_changed();
        Ok(receipt)
    }
}

/// Start a worker for each active Proton account, including one whose
/// session could not be restored while offline. First move every
/// due `held` attempt to `queued` for all accounts, including those
/// whose worker never starts (spec/05 step 2).
pub(crate) async fn start_all(
    worker: &Worker,
    jobs: &Arc<AccountJobs>,
    sessions: &Arc<Sessions>,
    opened: &Arc<ProtonOpened>,
    evidence: &Arc<SendEvidence>,
    verifications: &Arc<ProtonVerifications>,
    accounts: &[StoredAccount],
) {
    recover_proton_submitting_at_startup(worker).await;
    queue_due_held_at_startup(worker).await;
    let session_ids: HashSet<String> = sessions.lock().await.keys().cloned().collect();
    for account in accounts.iter().filter(|account| {
        account.kind == AccountKind::Proton
            && !matches!(
                account.state,
                AccountState::Paused | AccountState::Disconnected
            )
            && (account.state == AccountState::Active || session_ids.contains(&account.account_id))
    }) {
        let account_id = account.account_id.clone();
        start(
            worker,
            jobs,
            sessions,
            opened,
            evidence,
            verifications,
            account_id,
        );
    }
}

/// Recover every Proton attempt a crash or shutdown left `submitting`
/// (spec/05 step 3), all accounts, before any worker claims one: one
/// whose `send_requested_at` was committed becomes `outcome_unknown`
/// and is never retried; one without it returns to `queued` with its
/// recorded draft. Best effort, like the `held` sweep below.
async fn recover_proton_submitting_at_startup(worker: &Worker) {
    let now = worker.resources().now();
    let _ = worker
        .resources()
        .write(WritePriority::Sync, move |tx| {
            recover_proton_submitting(tx, now)?;
            Ok(())
        })
        .await;
}

/// Move every `held` attempt whose undo window has passed to `queued`
/// (spec/05 step 2), all accounts, in one write, so a paused or
/// disconnected account's attempts move too though its worker never
/// starts. Best effort: every running worker's poll repeats the same
/// all-account sweep, and with none running the next start does.
async fn queue_due_held_at_startup(worker: &Worker) {
    let now = worker.resources().now();
    let _ = worker
        .resources()
        .write(WritePriority::Sync, move |tx| {
            queue_due_held(tx, now)?;
            Ok(())
        })
        .await;
}

/// Start the account's worker unless one runs.
pub(crate) fn start(
    spawner: &impl Spawn,
    jobs: &Arc<AccountJobs>,
    sessions: &Arc<Sessions>,
    opened: &Arc<ProtonOpened>,
    evidence: &Arc<SendEvidence>,
    verifications: &Arc<ProtonVerifications>,
    account_id: String,
) {
    let Some(stop) = jobs.claim(&account_id) else {
        return;
    };
    let owner = Arc::clone(jobs);
    let sessions = Arc::clone(sessions);
    let opened = Arc::clone(opened);
    let evidence = Arc::clone(evidence);
    let verifications = Arc::clone(verifications);
    let id = account_id.clone();
    let signals = PollSignals {
        poll: jobs.poll_signal(),
        active: jobs.app_active(),
        wake: jobs.poll_wait(),
        network: jobs.network_signal(),
    };
    let spawned = spawner.spawn_worker(move |worker| async move {
        run(
            &worker,
            &sessions,
            &opened,
            &evidence,
            &verifications,
            &id,
            stop,
            signals,
        )
        .await;
        owner.release(&id);
    });
    if spawned.is_err() {
        jobs.release(&account_id);
    }
}

/// What a worker's wait between event polls listens to: the poll hint,
/// the app-active signal for the cadence (spec/04 "Sync loop" step 2),
/// the test wake that re-reads the clock, and the signal that ends a
/// backoff.
struct PollSignals {
    poll: watch::Receiver<()>,
    active: watch::Receiver<bool>,
    wake: Arc<tokio::sync::Notify>,
    network: watch::Receiver<()>,
}

#[allow(clippy::too_many_arguments)] // the shared Proton state, the account and its signals
async fn run(
    worker: &Worker,
    sessions: &Sessions,
    opened: &ProtonOpened,
    evidence: &Arc<SendEvidence>,
    verifications: &Arc<ProtonVerifications>,
    account_id: &str,
    stop: watch::Receiver<bool>,
    signals: PollSignals,
) {
    run_loop(
        worker,
        sessions,
        opened,
        evidence,
        verifications,
        account_id,
        stop,
        signals,
    )
    .await;
    // The worker is done (paused, disconnected, a refusal that ended
    // it, or shutdown): the account's live status goes with it and its
    // condition comes from the stored state.
    worker.statuses().clear(account_id);
}

#[allow(clippy::too_many_arguments)] // as `run`
async fn run_loop(
    worker: &Worker,
    sessions: &Sessions,
    opened: &ProtonOpened,
    evidence: &Arc<SendEvidence>,
    verifications: &Arc<ProtonVerifications>,
    account_id: &str,
    stop: watch::Receiver<bool>,
    signals: PollSignals,
) {
    let PollSignals {
        poll,
        active,
        wake,
        mut network,
    } = signals;
    let mut send_network = network.clone();
    let Ok(client) = worker.resources().proton_client() else {
        return;
    };
    // The answer the Verify sheet stored rides this run's first
    // authenticated request, once (spec/04 "Human verification during
    // sync"); the client keeps it out of logs and receipts.
    if let Some((token, token_type)) = verifications.take_answer(account_id) {
        client.verify_next_request(token, token_type);
    }
    // Show the account's condition and next attempt while the client
    // waits out a retry (spec/07); its retry behaviour is unchanged.
    let statuses = Arc::clone(worker.statuses());
    let observer_statuses = Arc::clone(&statuses);
    let observer_id = account_id.to_owned();
    let observer_worker = worker.clone();
    client.set_backoff_observer(Some(Arc::new(move |kind, delay| {
        let at_ms = observer_worker.resources().now().as_millis() + delay.as_millis() as i64;
        let condition = match kind {
            BackoffKind::Network => LiveCondition::Offline {
                next_retry_ms: at_ms,
            },
            BackoffKind::ServerError => LiveCondition::NotAnswering {
                next_retry_ms: at_ms,
            },
            BackoffKind::RateLimit => LiveCondition::RateLimited { until_ms: at_ms },
        };
        observer_statuses.set(
            &observer_id,
            LiveStatus {
                last_sync_ms: observer_statuses
                    .get(&observer_id)
                    .and_then(|status| status.last_sync_ms),
                condition,
            },
        );
    })));
    let mut delay = FIRST_RETRY_DELAY;
    // The messages this run refused as another message's response
    // (spec/04 step 3); a restart re-reads them once.
    let mut skipped = HashSet::new();
    // The pre-request send backoff, in memory only (spec/05 step 7).
    let mut send_backoff = SendBackoff::default();
    loop {
        let mut attempt = Attempt {
            worker,
            sessions,
            opened,
            client: &client,
            account_id,
            stop: &stop,
            poll: poll.clone(),
            active: active.clone(),
            wake: Arc::clone(&wake),
            advanced: AtomicBool::new(false),
            skipped: &mut skipped,
            send_backoff: &mut send_backoff,
            send_network: &mut send_network,
            send_evidence: evidence,
            verifications,
            restore_backoff: Mutex::new(None),
        };
        // A stop doesn't wait for a request in flight: a write already
        // submitted commits or not as a whole, and the next attempt
        // starts from what the store says.
        let mut wait = stop.clone();
        let outcome = {
            let mut syncing = std::pin::pin!(attempt.sync());
            loop {
                tokio::select! {
                    outcome = &mut syncing => break outcome,
                    () = nudged(&mut network) => {
                        client.retry_now();
                        delay = FIRST_RETRY_DELAY;
                    }
                    () = stopped(&mut wait) => return,
                }
            }
        };
        match outcome {
            Halt::Stopped | Halt::Ended => return,
            Halt::Retry => {
                let now_ms = worker.resources().now().as_millis();
                let backoff = attempt
                    .restore_backoff
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .take()
                    .or_else(|| client.last_backoff());
                record_retry(&statuses, account_id, backoff, now_ms, delay);
            }
            Halt::Refresh => {}
        }
        // Events applied since the last failure: this one is new.
        if attempt.advanced.load(Ordering::Relaxed) {
            delay = FIRST_RETRY_DELAY;
        }
        tokio::select! {
            () = tokio::time::sleep(delay) => delay = (delay * 2).min(MAX_RETRY_DELAY),
            () = nudged(&mut network) => delay = FIRST_RETRY_DELAY,
            () = stopped(&mut wait) => return,
        }
    }
}

async fn stopped(stop: &mut watch::Receiver<bool>) {
    while !*stop.borrow_and_update() {
        if stop.changed().await.is_err() {
            return;
        }
    }
}

/// One bootstrap attempt's context.
struct Attempt<'a> {
    worker: &'a Worker,
    sessions: &'a Sessions,
    opened: &'a ProtonOpened,
    verifications: &'a ProtonVerifications,
    client: &'a ProtonClient,
    account_id: &'a str,
    stop: &'a watch::Receiver<bool>,
    poll: watch::Receiver<()>,
    /// Whether the app is active, for the poll cadence (spec/04).
    active: watch::Receiver<bool>,
    /// Woken to re-read the clock between polls (the test seam).
    wake: Arc<tokio::sync::Notify>,
    /// Set once an events response is applied.
    advanced: AtomicBool,
    /// Provider keys this run refused as another message's response.
    skipped: &'a mut HashSet<String>,
    /// The send attempts' pre-request backoff, in memory only
    /// (spec/05 step 7).
    send_backoff: &'a mut SendBackoff,
    /// Raised when the network may answer again, which ends the send
    /// attempts' backoff.
    send_network: &'a mut watch::Receiver<()>,
    /// The latest Proton evidence observed per unresolved attempt,
    /// shared with the engine's `out_box()` (spec/05 step 6).
    send_evidence: &'a Arc<SendEvidence>,
    /// How this attempt's own session restore last failed in transit,
    /// for the account's condition while the run loop backs off: the
    /// restore runs on a client of its own, which `client` can't see.
    restore_backoff: Mutex<Option<BackoffKind>>,
}

impl Attempt<'_> {
    /// Bootstrap, then follow the events, until something halts it.
    /// The `held` to `queued` move runs first, so a window that ended
    /// while the worker was busy is observed before any claim (spec/05
    /// step 2).
    async fn sync(&mut self) -> Halt {
        if let Err(halt) = self.queue_due_held().await {
            return halt;
        }
        if let Err(halt) = self.recover_intents().await {
            return halt;
        }
        loop {
            let halt = match self.bootstrap().await {
                Ok(()) => self.follow().await,
                Err(halt) => halt,
            };
            if !matches!(halt, Halt::Refresh) {
                return halt;
            }
        }
    }

    /// Move due `held` attempts to `queued` at the start of a sync and
    /// after each poll (spec/05 step 2). A write failure is a retry,
    /// like any other sync write.
    async fn queue_due_held(&self) -> Result<(), Halt> {
        let now = self.worker.resources().now();
        self.worker
            .resources()
            .write(WritePriority::Sync, move |tx| {
                queue_due_held(tx, now)?;
                Ok(())
            })
            .await?;
        Ok(())
    }

    /// Decide the sends and reminders that depend on an answer (spec/05
    /// "Answers"), from the mail a poll begun at `polled` brought.
    async fn settle_replies(&self, polled: sb_resources::Timestamp) -> Result<Replies, Halt> {
        let id = self.account_id.to_owned();
        let decisions = self
            .worker
            .blocking(move |resources| resources.read(|tx| replies::decisions(tx, &id, polled)))
            .await
            .map_err(|_| Halt::Stopped)??;
        let replies = Replies {
            settled: !decisions.decided.is_empty(),
            undecided: decisions.undecided,
        };
        if !replies.settled {
            return Ok(replies);
        }
        let id = self.account_id.to_owned();
        let now = self.worker.resources().now();
        self.write(move |tx| replies::settle(tx, &id, polled, now))
            .await?;
        Ok(replies)
    }

    /// spec/05 step 6: read each unresolved Proton attempt's draft and
    /// observe what Proton holds. A draft carrying Sent and no Drafts
    /// is Proton's own record that the message was sent, so the attempt
    /// becomes accepted through the store's guarded transition; any
    /// other observation is reported and changes nothing. A read
    /// failure is never a reason to send.
    async fn check_proton_evidence(&self) -> Result<(), Halt> {
        let id = self.account_id.to_owned();
        let attempts = self
            .worker
            .blocking(move |resources| resources.read(|tx| unknown_proton_attempts(tx, &id)))
            .await
            .map_err(|_| Halt::Stopped)??;
        for attempt in attempts {
            let draft_id = attempt.proton_draft_id;
            let observed = match self
                .call_classified(|client, session| {
                    let draft_id = draft_id.clone();
                    async move { client.message_metadata(&session, &draft_id).await }
                })
                .await
            {
                Ok(Some(metadata)) => {
                    let sent = metadata.label_ids.iter().any(|label| label == SENT_LABEL);
                    let drafts = metadata.label_ids.iter().any(|label| label == DRAFTS_LABEL);
                    if sent && !drafts {
                        Evidence::Sent
                    } else if drafts {
                        Evidence::Drafts
                    } else {
                        Evidence::Other
                    }
                }
                Ok(None) => Evidence::NotFound,
                Err(FetchError::Ended) => return Err(Halt::Ended),
                Err(_) => Evidence::ReadFailed,
            };
            // Recorded before the accept commits, so a reader that sees
            // the attempt accepted also sees why.
            self.send_evidence
                .record(&attempt.attempt_id, observed.line(&draft_id));
            if matches!(observed, Evidence::Sent) {
                let now = self.worker.resources().now();
                let id = attempt.attempt_id.clone();
                self.worker
                    .resources()
                    .write(WritePriority::Sync, move |tx| {
                        mark_send_accepted(tx, &id, now)
                    })
                    .await?;
            }
        }
        Ok(())
    }

    /// Proton answered a whole listing or event poll: the last sync time
    /// moves and any retry condition clears (plan M2.7b2). A start that
    /// finds the listing complete has asked nothing yet.
    fn record_sync(&self) {
        let now_ms = self.worker.resources().now().as_millis();
        self.worker.statuses().set(
            self.account_id,
            LiveStatus {
                last_sync_ms: Some(now_ms),
                condition: LiveCondition::Synced,
            },
        );
    }

    /// spec/04-sync-proton "Sync loop" step 1, from where the store
    /// says the listing stands.
    async fn bootstrap(&self) -> Result<(), Halt> {
        let id = self.account_id.to_owned();
        let account = self
            .worker
            .blocking(move |resources| resources.read(|tx| proton_account(tx, &id)))
            .await
            .map_err(|_| Halt::Stopped)??
            .ok_or(Halt::Ended)?;
        if account.listing_state == ProtonListingState::Complete {
            return Ok(());
        }
        // Intents wait for the listing, none quarantined
        // (spec/04-sync-proton "Waiting": `resync`).
        let id = self.account_id.to_owned();
        let now = self.worker.resources().now().as_millis();
        self.write(move |tx| set_account_intents_waiting(tx, &id, WaitReason::Resync, now))
            .await?;
        let mut revision = account.revision;
        let mut asked = HashSet::new();
        let mut after = None;
        match (account.listing_state, account.pending_cursor) {
            (ProtonListingState::Listing, Some(_)) => {
                after = account.listing_checkpoint.as_deref().and_then(anchor);
            }
            _ => {
                // 1.1: the cursor comes first, so a change made while
                // listing is applied from it afterwards.
                let cursor = self
                    .call(|client, session| async move { client.latest_event(&session).await })
                    .await?;
                let id = self.account_id.to_owned();
                revision = self
                    .write(move |tx| {
                        begin_listing(tx, &id, cursor.as_str(), revision)
                            .map(|account| account.revision)
                    })
                    .await?;
            }
        }

        // 1.2: labels.
        let labels = self
            .call(|client, session| async move { client.labels(&session).await })
            .await?;
        let observed = proton_api::observed_labels(&labels);
        let id = self.account_id.to_owned();
        self.write(move |tx| reconcile_proton_labels(tx, &id, &observed).map(drop))
            .await?;

        // 1.3: pages, newest first, each with its checkpoint.
        loop {
            if *self.stop.borrow() {
                return Err(Halt::Stopped);
            }
            let page = self
                .call(|client, session| {
                    let after = after.clone();
                    async move {
                        client
                            .message_page(&session, after.as_ref(), PAGE_SIZE)
                            .await
                    }
                })
                .await?;
            // Proton asks for the listing to be retried (research
            // `mail-sync.md` §3); nothing from the page is applied.
            if page.stale {
                return Err(Halt::Retry);
            }
            let Some(last) = page.messages.last() else {
                break;
            };
            let next = ListingAnchor::of(last);
            // The transport drops the anchor and anything newer, so a
            // repeated anchor is a listing that can't advance.
            if after.as_ref() == Some(&next) {
                return Err(Halt::Retry);
            }
            let messages: Vec<_> = page.messages.iter().map(listed_message).collect();
            let id = self.account_id.to_owned();
            let reached = checkpoint(&next);
            let now = self.worker.resources().now();
            revision = self
                .write(move |tx| {
                    commit_listed_page(
                        tx,
                        &ListedPage {
                            account_id: &id,
                            messages: &messages,
                            checkpoint: &reached,
                            expected_revision: revision,
                        },
                        now,
                    )?;
                    // The checkpoint moved the revision on.
                    proton_account(tx, &id)?
                        .map(|account| account.revision)
                        .ok_or_else(|| StoreError::Conflict {
                            detail: "the Proton account is gone".to_owned(),
                        })
                })
                .await?;
            self.fetch_opened(account.key_generation, &mut asked)
                .await?;
            let short = page.messages.len() < PAGE_SIZE as usize;
            after = Some(next);
            if short {
                break;
            }
        }

        // "Refresh" step 3: what the listing missed is withheld, a
        // budget-sized write at a time.
        loop {
            let id = self.account_id.to_owned();
            if self
                .write(move |tx| withhold_unlisted(tx, &id, revision))
                .await?
                == 0
            {
                break;
            }
        }

        // 1.4: totals, the breaker's view of what the listing missed,
        // and the pending cursor becomes the event cursor.
        let counts = self
            .call(|client, session| async move { client.message_counts(&session).await })
            .await?;
        let totals: Vec<(String, u64)> = counts
            .into_iter()
            .map(|count| (count.label_id, u64::from(count.total)))
            .collect();
        let id = self.account_id.to_owned();
        let now = self.worker.resources().now();
        self.write(move |tx| {
            finish_listing(tx, &id, &totals, revision, now)?;
            clear_account_intents_waiting(tx, &id, WaitReason::Resync, now.as_millis())
        })
        .await?;
        self.record_sync();
        Ok(())
    }

    /// spec/04-sync-proton "Sync loop" steps 2 and 3: poll the
    /// cursor, apply each response with its new cursor and fetch again
    /// while `More`, then drain a small batch of bodies before the next
    /// wait. Bodies between event polls keep an opened message prompt
    /// and events timely; the events run first, so a message the queue
    /// is about to fetch has its delete applied already.
    async fn follow(&mut self) -> Halt {
        let mut poll = self.poll.clone();
        poll.mark_unchanged();
        let mut stop = self.stop.clone();
        let mut active = self.active.clone();
        let mut owes_body = false;
        loop {
            let polled = self.worker.resources().now();
            let began = std::time::Instant::now();
            let outcome = self.poll_once().await;
            crate::events::log_slow(
                self.worker,
                "slow_proton_poll",
                self.account_id,
                began.elapsed(),
            );
            match outcome {
                Ok(true) => continue,
                Ok(false) => {}
                Err(halt) => return halt,
            }
            // The intents run once the poll has applied what Proton
            // changed (spec/04-sync-proton "Claim").
            if let Err(halt) = self.run_intents().await {
                return halt;
            }
            // Each poll also ends the undo windows that passed since
            // the last one (spec/05 step 2).
            if let Err(halt) = self.queue_due_held().await {
                return halt;
            }
            let mut replies = match self.settle_replies(polled).await {
                Ok(replies) => replies,
                Err(halt) => return halt,
            };
            // The outbox's queued attempts, one at a time, before the
            // body batch (spec/05 step 4).
            if self.send_network.has_changed().unwrap_or(false) {
                self.send_network.mark_unchanged();
                self.send_backoff.reset();
            }
            if let Err(halt) = submit_queued_attempts(
                self.worker,
                self.sessions,
                self.client,
                self.account_id,
                self.send_backoff,
                self.send_evidence,
            )
            .await
            {
                return halt;
            }
            // Each poll also reads the unresolved Proton attempts'
            // drafts (spec/05 step 6), including one a reply just made
            // unknown. The check only observes and resolves as sent; it
            // never sends.
            if let Err(halt) = self.check_proton_evidence().await {
                return halt;
            }
            let start = self.worker.resources().now();
            let mut bodies = BodyQueue {
                owes_body,
                ..BodyQueue::default()
            };
            loop {
                if let Err(halt) = self.drain_bodies(&mut bodies, &poll).await {
                    return halt;
                }
                if !bodies.has_more() {
                    self.thread_new_messages();
                    // The bodies now say who wrote what may be an answer.
                    if replies.undecided {
                        replies = match self.settle_replies(polled).await {
                            Ok(replies) => replies,
                            Err(halt) => return halt,
                        };
                        if replies.settled {
                            // The next round submits what this queued.
                            owes_body = bodies.owes_body;
                            break;
                        }
                    }
                }
                let held = match self.earliest_held_window().await {
                    Ok(held) => held,
                    Err(halt) => return halt,
                };
                // A send backoff that elapses sooner also ends the wait
                // (spec/05 step 7).
                let due = [held, self.send_backoff.earliest_deadline()]
                    .into_iter()
                    .flatten()
                    .min();
                let now = || self.worker.resources().now();
                match wait_for_next_poll(
                    now,
                    &mut stop,
                    &mut poll,
                    &mut active,
                    &self.wake,
                    start,
                    due,
                    bodies.has_more(),
                )
                .await
                {
                    Next::Poll => {
                        // A long backlog gets its threads once a poll, not
                        // once a batch: each rebuild reads every message.
                        self.thread_new_messages();
                        owes_body = bodies.owes_body;
                        break;
                    }
                    Next::Bodies => {}
                    Next::Halt(halt) => return halt,
                }
            }
        }
    }

    /// The messages this pass stored get their threads now (spec/02
    /// "Threads"), not at the next open. Nothing happens when it stored
    /// none; a refusal means shutdown began.
    fn thread_new_messages(&self) {
        schedule_threads(self.worker, self.worker.threads());
    }

    /// When the account's first open undo window ends, so the wait
    /// between polls wakes for it rather than a whole interval later
    /// (spec/05 step 2).
    async fn earliest_held_window(&self) -> Result<Option<sb_resources::Timestamp>, Halt> {
        let id = self.account_id.to_owned();
        let now = self.worker.resources().now();
        match self
            .worker
            .blocking(move |resources| resources.read(|tx| earliest_hold_until(tx, &id, now)))
            .await
        {
            Ok(Ok(held)) => Ok(held),
            Ok(Err(error)) => Err(error.into()),
            Err(_) => Err(Halt::Stopped),
        }
    }

    /// spec/04 "Acquire bodies": one small batch of `queue`, opened keys
    /// first, then newest, read from the store when it runs out. A
    /// content failure is recorded and the queue moves on; a transport
    /// failure halts the attempt for a retry. A poll hint ends the batch
    /// before its next body: it may be a message the user just opened or
    /// sent, and a body can take minutes. Two hints never pass without one.
    async fn drain_bodies(
        &mut self,
        queue: &mut BodyQueue,
        poll: &watch::Receiver<()>,
    ) -> Result<(), Halt> {
        let account = self.account().await?;
        if account.listing_state != ProtonListingState::Complete {
            queue.exhausted = true;
            return Ok(());
        }
        let opened = self.opened.keys(self.account_id);
        if queue.pending.is_empty() && !queue.exhausted {
            // Skipped messages stay in the store's queue, so ask for that
            // many more: a run of them ahead can't fill every batch.
            let limit = (BODY_READ + self.skipped.len()).min(MAX_PENDING_BODIES);
            let pending = self.pending_bodies(opened.clone(), limit).await?;
            queue.exhausted = pending.len() < limit;
            queue.pending = pending
                .into_iter()
                .filter(|body| !self.skipped.contains(&body.provider_key))
                .collect();
            // Nothing but skipped messages: another read says the same.
            queue.exhausted |= queue.pending.is_empty();
        }
        for fetched in 0..BODY_BATCH {
            if poll.has_changed().unwrap_or(false) && !queue.owes_body {
                queue.owes_body = fetched == 0 && !queue.pending.is_empty();
                break;
            }
            let Some(body) = queue.pending.pop_front() else {
                break;
            };
            if *self.stop.borrow() {
                return Err(Halt::Stopped);
            }
            let priority = if opened.contains(&body.provider_key) {
                RequestPriority::Interactive
            } else {
                RequestPriority::Background
            };
            self.acquire_one(&body, account.key_generation, account.revision, priority)
                .await?;
            queue.owes_body = false;
        }
        Ok(())
    }

    /// The account's stored sync state.
    async fn account(&self) -> Result<ProtonAccount, Halt> {
        let id = self.account_id.to_owned();
        self.worker
            .blocking(move |resources| resources.read(|tx| proton_account(tx, &id)))
            .await
            .map_err(|_| Halt::Stopped)??
            .ok_or(Halt::Ended)
    }

    async fn pending_bodies(
        &self,
        opened: Vec<String>,
        limit: usize,
    ) -> Result<Vec<PendingBody>, Halt> {
        let id = self.account_id.to_owned();
        Ok(self
            .worker
            .blocking(move |resources| {
                resources.read(|tx| pending_proton_bodies(tx, &id, &opened, limit))
            })
            .await
            .map_err(|_| Halt::Stopped)??)
    }

    /// The bodies of messages opened while the listing runs, which can
    /// take minutes (spec/04 step 3). `asked` holds the keys already
    /// tried during it: one that Proton answers with another message
    /// waits for the queue, which can re-read its metadata.
    async fn fetch_opened(
        &self,
        key_generation: i64,
        asked: &mut HashSet<String>,
    ) -> Result<(), Halt> {
        let mut opened = self.opened.keys(self.account_id);
        opened.retain(|key| !asked.contains(key));
        if opened.is_empty() {
            return Ok(());
        }
        let limit = opened.len();
        for body in self.pending_bodies(opened.clone(), limit).await? {
            if opened.contains(&body.provider_key) {
                self.fetch_one(&body, key_generation, RequestPriority::Interactive)
                    .await?;
                asked.insert(body.provider_key);
            }
        }
        Ok(())
    }

    /// Fetch, decrypt and commit one pending body. A failure is
    /// recorded and the queue moves on; a transport failure is the
    /// caller's `Halt`.
    async fn acquire_one(
        &mut self,
        body: &PendingBody,
        key_generation: i64,
        revision: i64,
        priority: RequestPriority,
    ) -> Result<(), Halt> {
        match self.fetch_one(body, key_generation, priority).await? {
            BodyOutcome::Settled => {}
            // spec/04 step 3: the id in the response must equal
            // provider_key. The message's metadata is re-read by id and
            // applied as an event's change would; the body isn't
            // fetched again this run.
            BodyOutcome::OtherMessage => {
                self.reread_metadata(body, revision).await?;
                self.skipped.insert(body.provider_key.clone());
            }
        }
        Ok(())
    }

    /// [`Attempt::acquire_one`]'s request, checks and commit.
    async fn fetch_one(
        &self,
        body: &PendingBody,
        key_generation: i64,
        priority: RequestPriority,
    ) -> Result<BodyOutcome, Halt> {
        let fetched = match self
            .call_classified(|client, session| async move {
                client.message(&session, &body.provider_key, priority).await
            })
            .await
        {
            Ok(fetched) => fetched,
            Err(FetchError::UnexpectedMessage) => return Ok(BodyOutcome::OtherMessage),
            // Past its bound the body fails for good, never truncated
            // and never fetched again this key generation (spec/04
            // "Timeouts").
            Err(FetchError::TooLarge) => {
                self.record_failure(body.message_id, BodyFailure::TooLarge, key_generation)
                    .await?;
                return Ok(BodyOutcome::Settled);
            }
            Err(FetchError::Ended) => return Err(Halt::Ended),
            Err(_) => return Err(Halt::Retry),
        };
        let body_bytes = match self
            .with_keys(|keys| keys.decrypt_body(fetched.body.as_bytes()))
            .await?
        {
            Ok(bytes) => bytes,
            Err(failure) => {
                self.record_failure(body.message_id, failure.into(), key_generation)
                    .await?;
                return Ok(BodyOutcome::Settled);
            }
        };
        let mut attachments = Vec::new();
        for attachment in &fetched.attachments {
            let packet = match self
                .call_classified({
                    let id = attachment.id.clone();
                    move |client, session| {
                        let id = id.clone();
                        async move { client.attachment(&session, &id, priority).await }
                    }
                })
                .await
            {
                Ok(packet) => packet,
                Err(FetchError::TooLarge) => {
                    self.record_failure(body.message_id, BodyFailure::TooLarge, key_generation)
                        .await?;
                    return Ok(BodyOutcome::Settled);
                }
                Err(FetchError::Ended) => return Err(Halt::Ended),
                Err(_) => return Err(Halt::Retry),
            };
            let data = match self
                .with_keys(|keys| keys.decrypt_attachment(&attachment.key_packets, &packet))
                .await?
            {
                Ok(data) => data,
                Err(_) => {
                    self.record_failure(body.message_id, BodyFailure::Attachment, key_generation)
                        .await?;
                    return Ok(BodyOutcome::Settled);
                }
            };
            attachments.push((attachment.clone(), data));
        }
        let now = self.worker.resources().now();
        let account_id = self.account_id.to_owned();
        let committed = self
            .worker
            .blocking(move |resources| {
                acquire_proton_body(
                    resources,
                    &account_id,
                    &fetched,
                    body_bytes,
                    attachments,
                    now,
                )
            })
            .await
            .map_err(|_| Halt::Stopped)?;
        match committed {
            Ok(_) => {
                // A body changes the account's coverage (spec/07
                // `account_health`): wake its subscription.
                self.worker.statuses().rows_changed();
                Ok(BodyOutcome::Settled)
            }
            Err(failure) => match failure.reason() {
                Some(_) => {
                    self.record_failure(body.message_id, failure, key_generation)
                        .await?;
                    Ok(BodyOutcome::Settled)
                }
                // A store failure is the caller's retry, never a
                // recorded message failure.
                None => Err(Halt::Retry),
            },
        }
    }

    /// Re-read one message's metadata by id after its body response
    /// named another message (spec/04 step 3, plan M2.16d), and apply
    /// it as an event's change would. An empty answer writes nothing,
    /// since only a delete event or a complete listing removes a
    /// message; nor does one naming another message, which is refused
    /// as the body was. A transport failure is the caller's `Halt`.
    async fn reread_metadata(&self, body: &PendingBody, revision: i64) -> Result<(), Halt> {
        let key = body.provider_key.clone();
        let metadata = match self
            .call_classified(move |client, session| {
                let key = key.clone();
                async move { client.message_metadata(&session, &key).await }
            })
            .await
        {
            Ok(metadata) => metadata,
            // Retrying would fetch the same refused body forever and
            // starve the rest of the queue.
            Err(FetchError::UnexpectedMessage) => None,
            Err(FetchError::Ended) => return Err(Halt::Ended),
            Err(_) => return Err(Halt::Retry),
        };
        let Some(metadata) = metadata else {
            return Ok(());
        };
        let listed = listed_message(&metadata);
        let id = self.account_id.to_owned();
        let now = self.worker.resources().now();
        self.write(move |tx| {
            apply_reread_message(
                tx,
                &RereadMessage {
                    account_id: &id,
                    message: &listed,
                    expected_revision: revision,
                },
                now,
            )
            .map(drop)
        })
        .await?;
        Ok(())
    }

    /// Record one body failure at the account's current key generation;
    /// the store's queue excludes the message until the generation
    /// moves (spec/02 `proton_body_failures`).
    async fn record_failure(
        &self,
        message_id: i64,
        failure: BodyFailure,
        key_generation: i64,
    ) -> Result<(), Halt> {
        let reason = failure.reason().expect("a recorded failure names a reason");
        let detail = failure.detail();
        let now = self.worker.resources().now();
        self.write(move |tx| {
            record_body_failure(tx, message_id, reason, detail, key_generation, now).map(drop)
        })
        .await
    }

    /// Run `decrypt` with the account's current keys, copied out of the
    /// session map under the lock only for the copy (spec/10: the lock
    /// is never held across an await or a decrypt).
    async fn with_keys<T>(&self, decrypt: impl FnOnce(&dyn KeyStore) -> T) -> Result<T, Halt> {
        let keys = {
            let sessions = self.sessions.lock().await;
            sessions
                .get(self.account_id)
                .map(|restored| Arc::clone(&restored.keys))
                .ok_or(Halt::Ended)?
        };
        Ok(decrypt(keys.as_ref()))
    }

    /// Fetch and apply one events response; whether more follow.
    async fn poll_once(&self) -> Result<bool, Halt> {
        let id = self.account_id.to_owned();
        let account = self
            .worker
            .blocking(move |resources| resources.read(|tx| proton_account(tx, &id)))
            .await
            .map_err(|_| Halt::Stopped)??
            .ok_or(Halt::Ended)?;
        let (ProtonListingState::Complete, Some(cursor)) =
            (account.listing_state, account.event_cursor)
        else {
            return Err(Halt::Refresh);
        };
        let from = EventId::new(cursor);
        let batch = self
            .call(|client, session| {
                let from = from.clone();
                async move { client.events_since(&session, &from).await }
            })
            .await?;
        if !batch.addresses.is_empty() || batch.user_changed {
            self.refresh_keys().await?;
        }
        if batch.refresh_mail {
            // spec/04 "Refresh": list again from this response's cursor;
            // the listing brings what it changed.
            let id = self.account_id.to_owned();
            let next = batch.event_id.as_str().to_owned();
            let revision = account.revision;
            self.write(move |tx| begin_listing(tx, &id, &next, revision).map(drop))
                .await?;
            return Err(Halt::Refresh);
        }
        self.apply(&batch, from.as_str(), account.revision).await?;
        self.advanced.store(true, Ordering::Relaxed);
        self.record_sync();
        Ok(batch.more)
    }

    /// Apply one response in budget-sized chunks; the labels, re-listed
    /// when it changed one, reconcile with the first and the cursor
    /// moves with the last.
    async fn apply(&self, batch: &EventBatch, from: &str, revision: i64) -> Result<(), Halt> {
        let changes = changes(batch)?;
        if changes.is_empty() && batch.labels.is_empty() && batch.event_id.as_str() == from {
            return Ok(());
        }
        let mut labels = if batch.labels.is_empty() {
            None
        } else {
            let listed = self
                .call(|client, session| async move { client.labels(&session).await })
                .await?;
            Some(proton_api::observed_labels(&listed))
        };
        let chunks: Vec<Vec<ProtonChange>> = if changes.is_empty() {
            vec![Vec::new()]
        } else {
            changes
                .chunks(CHANGES_PER_WRITE)
                .map(<[ProtonChange]>::to_vec)
                .collect()
        };
        let last = chunks.len() - 1;
        for (index, chunk) in chunks.into_iter().enumerate() {
            let id = self.account_id.to_owned();
            let from = from.to_owned();
            let next = (index == last).then(|| batch.event_id.as_str().to_owned());
            let labels = labels.take();
            let now = self.worker.resources().now();
            let applied = self
                .write(move |tx| {
                    apply_event_chunk(
                        tx,
                        &EventChunk {
                            account_id: &id,
                            from_cursor: &from,
                            labels: labels.as_deref(),
                            changes: &chunk,
                            next_cursor: next.as_deref(),
                            expected_revision: revision,
                        },
                        now,
                    )
                })
                .await?;
            // A new logical message in the account's Inbox role
            // mailbox is the only arrival that feeds new mail
            // (spec/10 "Notifications"); a bootstrap and a resync
            // report none.
            if !applied.new_inbox.is_empty() {
                self.worker
                    .windows()
                    .new_mail_arrived(self.account_id, applied.new_inbox);
            }
        }
        Ok(())
    }

    /// An address, user or key event (spec/04-sync-proton "Sync loop"
    /// step 2): unlock the keys again with the passphrase kept in
    /// memory and refresh the identities. It runs before the response's
    /// cursor moves, so a failure retries the response. Keys the
    /// passphrase no longer unlocks, as after a password change, leave
    /// the account needing the owner to sign in again.
    async fn refresh_keys(&self) -> Result<(), Halt> {
        let (passphrase, before) = {
            let sessions = self.sessions.lock().await;
            let restored = sessions.get(self.account_id).ok_or(Halt::Ended)?;
            (
                Arc::clone(&restored.key_passphrase),
                key_state(restored.keys.as_ref()),
            )
        };
        let unlocked = self
            .call(|client, session| {
                let passphrase = Arc::clone(&passphrase);
                async move {
                    match client
                        .unlock_keys_with_secret(&session, passphrase.expose())
                        .await
                    {
                        Ok(keys) => Ok(Ok((session, keys))),
                        Err(ProtonError::KeyUnlock(_)) => Ok(Err(session)),
                        Err(error) => Err(error),
                    }
                }
            })
            .await?;
        // The session map's lock is held through each write below, as a
        // sign-in again holds it through its own: a sign-in or restore
        // meanwhile brought its own session, keys and identities, so
        // what this unlock saw is stale and nothing is written.
        let mut sessions = self.sessions.lock().await;
        let (used, keys) = match unlocked {
            Ok(unlocked) => unlocked,
            Err(used) => {
                if !still_holds(&sessions, self.account_id, &used, &passphrase) {
                    return Err(Halt::Retry);
                }
                sessions.remove(self.account_id);
                mark_session_refused(self.worker, self.account_id).await;
                return Err(Halt::Ended);
            }
        };
        if !still_holds(&sessions, self.account_id, &used, &passphrase) {
            return Ok(());
        }
        let identities = proton_identities(keys.as_ref());
        // Key unlocking that changed what it unlocked (the identities'
        // address ids or the failed key ids) moves the generation, so
        // bodies that failed under the old keys are tried again
        // (spec/02 `key_generation`).
        let changed_keys = key_state(keys.as_ref()) != before;
        let id = self.account_id.to_owned();
        self.write(move |tx| -> Result<(), StoreError> {
            refresh_proton_identities(tx, &id, &identities)?;
            if changed_keys {
                bump_key_generation(tx, &id)?;
            }
            Ok(())
        })
        .await?;
        if let Some(restored) = sessions.get_mut(self.account_id) {
            restored.keys = Arc::from(keys);
        }
        Ok(())
    }

    /// One Proton request with the account's current session. A 401
    /// refreshes the session once through restore, which stores the
    /// rotated refresh token before the new session is used, and
    /// retries the request (spec/04 "Refresh"); a refused refresh
    /// leaves the account needing attention and ends the worker.
    async fn call<'c, T, F, Fut>(&'c self, request: F) -> Result<T, Halt>
    where
        F: Fn(&'c ProtonClient, Session) -> Fut,
        Fut: Future<Output = Result<T, ProtonError>>,
    {
        self.call_classified(request)
            .await
            .map_err(|error| match error {
                FetchError::Ended => Halt::Ended,
                _ => Halt::Retry,
            })
    }

    /// [`Attempt::call`], keeping the typed failures a body's fetch
    /// distinguishes: a response naming another message and a download
    /// past its bound (spec/04 step 3, "Timeouts").
    async fn call_classified<'c, T, F, Fut>(&'c self, request: F) -> Result<T, FetchError>
    where
        F: Fn(&'c ProtonClient, Session) -> Fut,
        Fut: Future<Output = Result<T, ProtonError>>,
    {
        let session = self.session().await.map_err(FetchError::from)?;
        match request(self.client, session.clone()).await {
            Ok(value) => return Ok(value),
            Err(ProtonError::UnexpectedMessage) => return Err(FetchError::UnexpectedMessage),
            Err(ProtonError::DownloadTooLarge) => return Err(FetchError::TooLarge),
            Err(ProtonError::Unauthorized) => {}
            Err(error) => return Err(self.refusal(&error).await.into()),
        }
        self.refresh(&session).await;
        let session = self.session().await.map_err(FetchError::from)?;
        match request(self.client, session).await {
            Ok(value) => Ok(value),
            Err(ProtonError::UnexpectedMessage) => Err(FetchError::UnexpectedMessage),
            Err(ProtonError::DownloadTooLarge) => Err(FetchError::TooLarge),
            // A second 401 is the refresh's own failure, not a Proton
            // refusal with a code; retry as before, recording nothing.
            Err(ProtonError::Unauthorized) => Err(FetchError::Retry),
            Err(error) => Err(self.refusal(&error).await.into()),
        }
    }

    /// Record a mapped refusal's redacted diagnostics, then map the
    /// account-state refusals (spec/04's table): human verification
    /// and a refused app identity put the account `needs_attention`
    /// and end the worker without retrying; nothing local is deleted.
    /// Every other refusal leaves the account active and retries.
    async fn refusal(&self, error: &ProtonError) -> Halt {
        let (code, message) = refusal_diagnostics(error);
        let id = self.account_id.to_owned();
        let now = self.worker.resources().now();
        let _ = self
            .worker
            .resources()
            .write(WritePriority::Sync, move |tx| {
                record_refusal(tx, &id, code, &message, now).map(|_| ())
            })
            .await;
        // The refusal is part of `account_health()`: wake its subscription.
        self.worker.statuses().rows_changed();
        let Some(reason) = needs_attention(error) else {
            return Halt::Retry;
        };
        // The worker ends only once the pause persisted: ending without
        // it would leave an active account with nothing syncing it, so
        // a failed write retries the attempt, which records and pauses
        // again.
        let id = self.account_id.to_owned();
        let paused = self
            .worker
            .resources()
            .write(WritePriority::Sync, move |tx| {
                pause_for_reason(tx, &id, reason)
            })
            .await;
        if paused.is_err() {
            return Halt::Retry;
        }
        // The pause persisted: hold what the 9001 carried for the
        // Verify sheet. A body without a challenge means none can be
        // answered, so any older one is dropped (spec/04 "Human
        // verification during sync").
        if let ProtonError::HumanVerificationRequired { challenge } = error {
            match challenge {
                Some(challenge) => self.verifications.hold(self.account_id, challenge.clone()),
                None => self.verifications.forget(self.account_id),
            }
        }
        self.worker.statuses().rows_changed();
        Halt::Ended
    }

    /// The account's session. A worker can lack one: it started while
    /// Proton was unreachable, or a refresh couldn't reach Proton. While
    /// the account is active it restores the session here; a failure in
    /// transit retries on the run loop's backoff, since offline stays
    /// `active`, retrying (spec/04 "Account states and health"). A
    /// restore that settled the account (refused, paused for its
    /// credentials, disconnected) ends the worker, as does an account
    /// that is no longer active.
    async fn session(&self) -> Result<Session, Halt> {
        if let Some(session) = self.restored_session().await {
            return Ok(session);
        }
        match is_active(self.worker, self.account_id).await {
            Some(true) => {}
            Some(false) => return Err(Halt::Ended),
            None => return Err(Halt::Retry),
        }
        match restore_proton_account(self.worker, self.sessions, self.account_id).await {
            Ok(()) => self.restored_session().await.ok_or(Halt::Retry),
            Err(RestoreFailure::Settled) => Err(Halt::Ended),
            Err(RestoreFailure::Transient(None)) => Err(Halt::Retry),
            // Recorded and mapped like any request's failure: offline
            // retries, an account-state refusal pauses and ends.
            Err(RestoreFailure::Transient(Some(error))) => {
                if restore_was_offline(&error) {
                    *self
                        .restore_backoff
                        .lock()
                        .unwrap_or_else(|e| e.into_inner()) = Some(BackoffKind::Network);
                }
                Err(self.refusal(&error).await)
            }
        }
    }

    async fn restored_session(&self) -> Option<Session> {
        let sessions = self.sessions.lock().await;
        sessions
            .get(self.account_id)
            .map(|restored| restored.session.clone())
    }

    /// Replace a session Proton refused, unless another caller (a
    /// sign-in again) already did. A restore that fails leaves no
    /// session; [`Attempt::session`] restores or retries.
    async fn refresh(&self, refused: &Session) {
        {
            let mut sessions = self.sessions.lock().await;
            if !is_current(&sessions, self.account_id, refused) {
                return;
            }
            sessions.remove(self.account_id);
        }
        let _ = restore_proton_account(self.worker, self.sessions, self.account_id).await;
    }

    async fn write<T, F>(&self, closure: F) -> Result<T, Halt>
    where
        T: Send + 'static,
        F: FnOnce(&Transaction) -> Result<T, StoreError> + Send + 'static,
    {
        let written = self
            .worker
            .resources()
            .write(WritePriority::Sync, closure)
            .await?;
        // The write changed a row the health query reads: wake its
        // subscription (plan M2.7b2).
        self.worker.statuses().rows_changed();
        Ok(written)
    }
}

/// What [`wait_for_next_poll`] ended for.
#[derive(Debug)]
enum Next {
    /// The events poll is due.
    Poll,
    /// Nothing else is, and the body queue has more.
    Bodies,
    Halt(Halt),
}

/// Wait out the poll interval before the next events poll. `now` reads the engine's
/// clock and `start` is the poll's start by it; the deadline is
/// `start + interval`, recomputed from `start` when the app-active
/// signal changes, so a switch to active never waits out a running
/// 2-min wait (spec/04 "Sync loop" step 2). A poll hint polls at
/// once; a test wake only re-reads the clock. `more` says that bodies
/// are left: they go on at once unless anything else is due.
#[allow(clippy::too_many_arguments)] // the signals a wait listens to
async fn wait_for_next_poll(
    now: impl Fn() -> sb_resources::Timestamp,
    stop: &mut watch::Receiver<bool>,
    poll: &mut watch::Receiver<()>,
    active: &mut watch::Receiver<bool>,
    wake: &tokio::sync::Notify,
    start: sb_resources::Timestamp,
    due: Option<sb_resources::Timestamp>,
    more: bool,
) -> Next {
    loop {
        let interval = if *active.borrow() {
            ACTIVE_POLL_INTERVAL
        } else {
            INACTIVE_POLL_INTERVAL
        };
        let deadline = start.as_millis() + interval.as_millis() as i64;
        // An undo window that ends sooner ends the wait (spec/05 step 2).
        let deadline = due.map_or(deadline, |due| due.as_millis().min(deadline));
        let remaining = deadline - now().as_millis();
        if remaining <= 0 {
            return Next::Poll;
        }
        let sleep = tokio::time::sleep(Duration::from_millis(
            u64::try_from(remaining).unwrap_or(u64::MAX),
        ));
        tokio::select! {
            biased;
            () = stopped(stop) => return Next::Halt(Halt::Stopped),
            changed = poll.changed() => {
                if changed.is_err() {
                    return Next::Halt(Halt::Stopped);
                }
                return Next::Poll;
            }
            changed = active.changed() => {
                if changed.is_err() {
                    return Next::Halt(Halt::Stopped);
                }
                // Recompute the deadline from the wait's start with the
                // new cadence.
            }
            () = wake.notified() => {
                // Re-read the clock; the deadline may have moved.
            }
            () = std::future::ready(()), if more => return Next::Bodies,
            () = sleep => return Next::Poll,
        }
    }
}

/// Proton's numeric code and message for a mapped refusal (spec/04's
/// table, spec/10). The code is `None` when Proton sent none (a 5xx
/// body, an offline transport).
fn refusal_diagnostics(error: &ProtonError) -> (Option<i64>, String) {
    match error {
        ProtonError::HumanVerificationRequired { .. } => (
            Some(ApiCode::HumanVerificationRequired as i64),
            error.to_string(),
        ),
        ProtonError::Refused { code, message } => (Some(*code as i64), message.clone()),
        ProtonError::RefreshRefused { message } => {
            (Some(ApiCode::RefreshTokenInvalid as i64), message.clone())
        }
        ProtonError::HumanVerificationInvalid { message } => (
            Some(ApiCode::HumanVerificationTokenInvalid as i64),
            message.clone(),
        ),
        other => (None, other.to_string()),
    }
}

/// The `state_reason` a mapped refusal stops the worker for (spec/04's
/// table): human verification, and this app's identity refused (2064,
/// 5001, 5002, 5003). `None` when the worker retries.
fn needs_attention(error: &ProtonError) -> Option<&'static str> {
    match error {
        ProtonError::HumanVerificationRequired { .. } => Some(HUMAN_VERIFICATION_REASON),
        ProtonError::Refused { code, .. } => matches!(
            code,
            ApiCode::ProductInvalid
                | ApiCode::AppVersionMissingDev
                | ApiCode::AppVersionMissing
                | ApiCode::AppVersionUnsupported
        )
        .then_some(APP_IDENTITY_REFUSED_REASON),
        _ => None,
    }
}

fn restore_was_offline(error: &ProtonError) -> bool {
    matches!(
        error,
        ProtonError::Unavailable { .. } | ProtonError::Timeout
    )
}

/// Record why the worker retries and when (spec/04's table). A rate
/// limit keeps the time Proton asked for, which the observer recorded
/// while the client slept.
fn record_retry(
    statuses: &Arc<crate::account_health::WorkerStatuses>,
    account_id: &str,
    backoff: Option<BackoffKind>,
    now_ms: i64,
    delay: Duration,
) {
    let last_sync_ms = statuses
        .get(account_id)
        .and_then(|status| status.last_sync_ms);
    let next_retry_ms = now_ms + delay.as_millis() as i64;
    let condition = match backoff {
        Some(BackoffKind::Network) => LiveCondition::Offline { next_retry_ms },
        Some(BackoffKind::ServerError) | None => LiveCondition::NotAnswering { next_retry_ms },
        Some(BackoffKind::RateLimit) => match statuses.get(account_id) {
            Some(status) if matches!(status.condition, LiveCondition::RateLimited { .. }) => {
                status.condition
            }
            _ => LiveCondition::RateLimited {
                until_ms: next_retry_ms,
            },
        },
    };
    statuses.set(
        account_id,
        LiveStatus {
            last_sync_ms,
            condition,
        },
    );
}

/// Whether the account's session is still the one a request used.
fn is_current(
    sessions: &std::collections::HashMap<String, crate::proton::RestoredSession>,
    account_id: &str,
    used: &Session,
) -> bool {
    sessions.get(account_id).is_some_and(|restored| {
        restored.session.expose_access_token() == used.expose_access_token()
    })
}

/// Whether the account still holds the session and key passphrase a
/// key unlock used.
fn still_holds(
    sessions: &std::collections::HashMap<String, crate::proton::RestoredSession>,
    account_id: &str,
    used: &Session,
    passphrase: &Secret,
) -> bool {
    is_current(sessions, account_id, used)
        && sessions
            .get(account_id)
            .is_some_and(|restored| restored.key_passphrase.expose() == passphrase.expose())
}

/// A response's message changes in its order. A change without the
/// message's metadata can't be applied, so the response is retried.
fn changes(batch: &EventBatch) -> Result<Vec<ProtonChange>, Halt> {
    batch
        .messages
        .iter()
        .map(|event| match (event.action, &event.message) {
            (EventAction::Delete, _) => Ok(ProtonChange::Delete(event.id.clone())),
            (_, Some(metadata)) if metadata.id == event.id => {
                Ok(ProtonChange::Upsert(Box::new(listed_message(metadata))))
            }
            _ => Err(Halt::Retry),
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_restore_timeout_is_reported_as_offline() {
        assert!(restore_was_offline(&ProtonError::Timeout));
    }

    const START_MS: i64 = 1_000_000;

    /// How long one wait lasts on tokio's paused clock, the store's
    /// clock standing at the wait's start.
    async fn waited(due_ms: Option<i64>, more: bool) -> (Next, Duration) {
        let (_stop_tx, mut stop) = watch::channel(false);
        let (_poll_tx, mut poll) = watch::channel(());
        let (_active_tx, mut active) = watch::channel(false);
        let wake = tokio::sync::Notify::new();
        let start = sb_resources::Timestamp::from_millis(START_MS);
        let due = due_ms.map(sb_resources::Timestamp::from_millis);
        let began = tokio::time::Instant::now();
        let next = wait_for_next_poll(
            || start,
            &mut stop,
            &mut poll,
            &mut active,
            &wake,
            start,
            due,
            more,
        )
        .await;
        (next, began.elapsed())
    }

    /// How long a wait with nothing left to fetch lasts.
    async fn rested(due_ms: Option<i64>) -> Duration {
        let (next, elapsed) = waited(due_ms, false).await;
        assert!(matches!(next, Next::Poll), "{next:?}: not the deadline");
        elapsed
    }

    /// spec/04-sync-proton step 3: a backlog of bodies goes on at once,
    /// but never past what is due.
    #[tokio::test(start_paused = true)]
    async fn a_body_backlog_takes_no_rest_until_something_is_due() {
        let (next, elapsed) = waited(None, true).await;
        assert!(matches!(next, Next::Bodies), "{next:?}");
        assert_eq!(elapsed, Duration::ZERO);
        let (next, _) = waited(Some(START_MS), true).await;
        assert!(matches!(next, Next::Poll), "{next:?}");
    }

    #[tokio::test(start_paused = true)]
    async fn an_undo_window_that_ends_first_ends_the_wait() {
        let window = rested(Some(START_MS + 7_000)).await;
        assert!(
            (Duration::from_secs(7)..Duration::from_secs(8)).contains(&window),
            "the wait ended with the window: {window:?}"
        );
        let interval = rested(None).await;
        assert!(interval >= INACTIVE_POLL_INTERVAL, "{interval:?}");
        let later = rested(Some(START_MS + 10 * 60_000)).await;
        assert!(
            later < INACTIVE_POLL_INTERVAL + Duration::from_secs(1),
            "a later window doesn't extend the wait: {later:?}"
        );
    }
}
