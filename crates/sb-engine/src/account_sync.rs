//! Per-account sync workers (spec/01 "Process model", spec/04
//! "Connections" and "Account states and health"). Each syncable IMAP
//! account gets one worker that connects through the account's pinned
//! endpoint with a credential read fresh for every attempt, retries
//! through the transport's backoff, and drives the account's state:
//! a refused connection shows "Bridge isn't running" while retries
//! continue, a refused login or a changed certificate pauses the
//! account and ends the worker until the user acts, and a connect
//! lifts a connection pause. A live session runs sync passes (`pass`)
//! on the schedule `idle` keeps, woken by the account's IDLE watcher,
//! until the worker is stopped, the session fails, or the account
//! stops syncing.

use std::collections::{HashMap, HashSet};
use std::io::ErrorKind;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use sb_resources::imap_bodies::{ImapCoverage, MAX_PENDING_BODIES, imap_coverage};
use sb_resources::{
    CertificatePin, ConnectAttempt, Connection, ConnectionPause, Connector, CredentialPause,
    ImapEndpoint, ImapError, ImapProvider, Password, ReconnectError, ReconnectWait, Reconnector,
    SecretError, WritePriority, clear_connection_pause, connect_account, imap_endpoint,
    pause_for_connection, pause_for_credential, syncable_accounts,
};
use tokio::sync::{Notify, watch};

use crate::account_health::{LiveCondition, LiveStatus};
use crate::engine::{Spawn, Worker};
use crate::policy::Policy;
use crate::threads::{ThreadRebuilds, schedule_threads};
use crate::{Engine, EngineError};

mod bodies;
mod idle;
mod intents;
mod pass;

use idle::{IdleState, Schedule};

/// How long a worker waits before starting over after a failure the
/// transport does not retry and no account state names (a protocol
/// fault): the reconnect backoff's own ceiling.
const RESTART_DELAY: Duration = Duration::from_secs(5 * 60);

/// How long after a `check_for_new_mail` that woke the workers another
/// one changes nothing (spec/07).
const CHECK_INTERVAL_MS: i64 = 5_000;

/// The first wait before reconnecting after a session that failed
/// before completing a pass; it doubles up to [`RESTART_DELAY`], the
/// reconnect backoff's own range (spec/04: 1 s to 5 min).
const UNPROVEN_SESSION_DELAY: Duration = Duration::from_secs(1);

/// The wait before reconnecting after a failed session. The transport's
/// [`Reconnector`] restarts at its first step on every connect, so a
/// server that accepts each login and then fails every pass would be
/// retried each second forever; this backoff grows across such
/// sessions and resets only once a session completes a pass.
#[derive(Debug)]
struct SessionBackoff {
    next: Duration,
}

impl SessionBackoff {
    fn new() -> Self {
        Self {
            next: UNPROVEN_SESSION_DELAY,
        }
    }

    /// A session completed a pass: the backoff starts over.
    fn proven(&mut self) {
        self.next = UNPROVEN_SESSION_DELAY;
    }

    /// The wait after a failed session: none when it completed a pass
    /// (and the backoff starts over), else the next step.
    fn after_failure(&mut self, completed_a_pass: bool) -> Duration {
        if completed_a_pass {
            self.proven();
            return Duration::ZERO;
        }
        let wait = self.next;
        self.next = wait.saturating_mul(2).min(RESTART_DELAY);
        wait
    }
}

/// The live account workers. Each holds a stop signal; `stop` raises
/// every one and refuses new workers (shutdown, and the restore
/// quiesce of plan M1.8g).
#[derive(Default)]
pub(crate) struct AccountJobs {
    state: Mutex<Jobs>,
    /// Raised to make every waiting worker sync now rather than at its
    /// next poll (spec/04-sync-proton "Sync loop" step 2).
    poll: watch::Sender<()>,
    /// Raised when the network may answer again, to end the backoffs
    /// and replace the sessions a sleep left dead (spec/07
    /// `retry_connections`).
    network: watch::Sender<()>,
    /// When `check_for_new_mail` last woke the workers, in the engine
    /// clock's milliseconds.
    last_check: Mutex<Option<i64>>,
    /// Whether the app is active, for the Proton event poll's cadence
    /// (spec/04 "Sync loop" step 2, spec/07 `set_app_active`). It
    /// starts inactive, the slower cadence.
    app_active: watch::Sender<bool>,
    /// Woken to re-read the clock between Proton event polls, so a test
    /// driving the injected clock moves a wait (the maintenance
    /// scheduler's own wake, spec/11).
    poll_wait: Arc<Notify>,
    /// Notified when a worker's registry entry goes, so a per-account
    /// stop can wait for the worker to end.
    stopped: Notify,
    /// Held by each command that changes whether an account may run
    /// (pause, resume, a sign-in's completion) from its state read to
    /// its worker start or stop, so two of them never interleave: a
    /// pause can't read a state a concurrent resume is about to
    /// change, and stop no worker that resume then starts.
    lifecycle: tokio::sync::Mutex<()>,
    // Serialize one-use code exchanges without blocking unrelated pauses.
    pub(crate) graph_sign_in: tokio::sync::Mutex<()>,
}

#[derive(Default)]
struct Jobs {
    stopping: bool,
    live: HashMap<String, watch::Sender<bool>>,
    /// Accounts a user pause stopped. No new worker starts for one
    /// until [`AccountJobs::unpause`] (a resume or a completed sign-in).
    user_paused: HashSet<String>,
    #[cfg(test)]
    starts: usize,
}

impl AccountJobs {
    fn lock(&self) -> MutexGuard<'_, Jobs> {
        self.state
            .lock()
            .expect("the account workers' state poisoned")
    }

    /// Stop every account worker and start no more.
    pub(crate) fn stop(&self) {
        let mut jobs = self.lock();
        jobs.stopping = true;
        for stop in jobs.live.values() {
            let _ = stop.send(true);
        }
    }

    /// Undo [`AccountJobs::stop`] after a restore's quiesce, once every
    /// worker has ended; the engine schedules them again.
    pub(crate) fn resume(&self) {
        let mut jobs = self.lock();
        debug_assert!(jobs.live.is_empty(), "the quiesce waited for every worker");
        jobs.stopping = false;
    }

    /// Wake every worker that waits for its next poll (a local mutation
    /// or a body the user opened, spec/04 "Sync loop" step 2).
    pub(crate) fn wake(&self) {
        self.poll.send_replace(());
    }

    /// `check_for_new_mail()` (spec/07): wake every resting worker, at
    /// most once per [`CHECK_INTERVAL_MS`], so a held key or repeated
    /// presses don't become a stream of polls. A time within the
    /// interval either side of the last check is held: two presses
    /// racing for the lock can take their times out of order. A clock
    /// that moved back further doesn't hold the next check. Answers
    /// whether it woke them.
    pub(crate) fn check_for_new_mail(&self, now_ms: i64) -> bool {
        {
            let mut last = self
                .last_check
                .lock()
                .expect("the last check's time poisoned");
            let recent =
                last.is_some_and(|at| now_ms.abs_diff(at) < CHECK_INTERVAL_MS.unsigned_abs());
            if recent {
                return false;
            }
            *last = Some(now_ms);
        }
        self.wake();
        true
    }

    /// Wake every account worker between polls (test seam).
    #[cfg(any(test, feature = "test-seams"))]
    pub(crate) fn poll_now(&self) {
        self.wake();
    }

    /// What a worker waits on between polls, besides its timer.
    pub(crate) fn poll_signal(&self) -> watch::Receiver<()> {
        self.poll.subscribe()
    }

    /// `retry_connections()` (spec/07): every worker drops what it
    /// waits for or holds from before and connects now.
    pub(crate) fn retry_connections(&self) {
        self.network.send_replace(());
        self.wake();
    }

    /// The signal a worker's backoff and sessions listen to.
    pub(crate) fn network_signal(&self) -> watch::Receiver<()> {
        self.network.subscribe()
    }

    /// `set_app_active(active)` (spec/07): a lifecycle signal, not a
    /// command. Nothing is stored; a Proton worker waiting between
    /// polls recomputes its deadline from the poll's start, so a switch
    /// takes effect without waiting out a running 2-min wait.
    pub(crate) fn set_app_active(&self, active: bool) {
        self.app_active.send_if_modified(|current| {
            let changed = *current != active;
            *current = active;
            changed
        });
    }

    /// The app-active signal a Proton worker waits on.
    pub(crate) fn app_active(&self) -> watch::Receiver<bool> {
        self.app_active.subscribe()
    }

    /// The wake a Proton poll wait selects on beside its timer.
    pub(crate) fn poll_wait(&self) -> Arc<Notify> {
        Arc::clone(&self.poll_wait)
    }

    /// Whether a worker runs for the account.
    #[cfg(test)]
    pub(crate) fn running(&self, account_id: &str) -> bool {
        self.lock().live.contains_key(account_id)
    }

    /// How many workers this registry has let start.
    #[cfg(test)]
    pub(crate) fn starts(&self) -> usize {
        self.lock().starts
    }

    /// Reserve the account's one worker, unless stopping, already
    /// running or user-paused.
    pub(crate) fn claim(&self, account_id: &str) -> Option<watch::Receiver<bool>> {
        let mut jobs = self.lock();
        if jobs.stopping
            || jobs.live.contains_key(account_id)
            || jobs.user_paused.contains(account_id)
        {
            return None;
        }
        let (stop, stopped) = watch::channel(false);
        jobs.live.insert(account_id.to_owned(), stop);
        #[cfg(test)]
        {
            jobs.starts += 1;
        }
        Some(stopped)
    }

    pub(crate) fn release(&self, account_id: &str) {
        self.lock().live.remove(account_id);
        // Every waiter re-checks its own account: one permit would wake
        // a single waiter, perhaps another account's, and strand the
        // rest.
        self.stopped.notify_waiters();
    }

    /// Stop one account's worker and wait for it to end, so a pause
    /// answers only once no request for the account can start. The
    /// account is marked user-paused first, so a concurrent start does
    /// not slip a new worker in before the state change commits. A
    /// failed state change clears the mark again.
    pub(crate) async fn stop_account(&self, account_id: &str) {
        {
            let mut jobs = self.lock();
            jobs.user_paused.insert(account_id.to_owned());
            match jobs.live.get(account_id) {
                Some(stop) => {
                    let _ = stop.send(true);
                }
                None => return,
            }
        }
        self.wait_for_release(account_id).await;
    }

    /// Wait for an ending worker to release its claim, so a start that
    /// follows it (a verification answer, a resume) gets the slot. A
    /// worker paused by a refusal ends without another command waiting
    /// for it, so its claim can otherwise outlive its last request.
    pub(crate) async fn wait_for_release(&self, account_id: &str) {
        // The worker's release is the task's last act. A `Notified`
        // receives `notify_waiters` from its creation on, so a release
        // between the check and the await still wakes it.
        loop {
            let ended = self.stopped.notified();
            if !self.lock().live.contains_key(account_id) {
                return;
            }
            ended.await;
        }
    }

    /// Serialize account lifecycle commands; see the field.
    pub(crate) async fn lifecycle(&self) -> tokio::sync::MutexGuard<'_, ()> {
        self.lifecycle.lock().await
    }

    /// Allow a worker for the account again (a resume, or a completed
    /// sign-in that reactivates it).
    pub(crate) fn unpause(&self, account_id: &str) {
        self.lock().user_paused.remove(account_id);
    }
}

impl Engine {
    /// One IMAP account's coverage (spec/04 "Coverage"): each mailbox's
    /// header completeness and how many of its messages have bodies.
    /// `InvalidInput` for an account that is not an IMAP one.
    pub async fn imap_coverage(&self, account_id: &str) -> Result<ImapCoverage, EngineError> {
        let id = account_id.to_owned();
        self.read_through(move |resources| resources.read(|tx| imap_coverage(tx, &id)))
            .await
    }

    /// Start a worker for every syncable account (spec/04), off the
    /// caller's thread.
    pub(crate) fn schedule_accounts(&self) {
        let jobs = Arc::clone(self.account_jobs());
        let threads = Arc::clone(self.imports().threads());
        let opened = Arc::clone(self.imap_opened());
        let _ = self.spawn_worker(move |worker| async move {
            let accounts = worker
                .blocking(|resources| resources.read(syncable_accounts))
                .await;
            let Ok(Ok(accounts)) = accounts else {
                return;
            };
            if let Ok(Ok(graph)) = worker
                .blocking(|r| r.read(sb_resources::graph::graph_accounts))
                .await
            {
                for account in graph {
                    crate::graph::start(&worker, &jobs, &threads, account.account_id);
                }
            }
            for account_id in accounts {
                start_account(&worker, &jobs, &threads, &opened, account_id);
            }
        });
    }

    /// Start the account's worker unless one runs (a newly added
    /// account).
    pub(crate) fn start_account(&self, account_id: String) {
        start_account(
            self,
            self.account_jobs(),
            self.imports().threads(),
            self.imap_opened(),
            account_id,
        );
    }
}

pub(crate) fn start_account(
    spawner: &impl Spawn,
    jobs: &Arc<AccountJobs>,
    threads: &Arc<ThreadRebuilds>,
    opened: &Arc<ImapOpened>,
    account_id: String,
) {
    let Some(stop) = jobs.claim(&account_id) else {
        return;
    };
    let owner = Arc::clone(jobs);
    let threads = Arc::clone(threads);
    let opened = Arc::clone(opened);
    let poll = jobs.poll_signal();
    let id = account_id.clone();
    let network = jobs.network_signal();
    let spawned = spawner.spawn_worker(move |worker| async move {
        run_account(&worker, &id, stop, network, poll, &threads, opened).await;
        // A stopped or refused account has no live status (plan M2.7b2).
        worker.statuses().clear(&id);
        owner.release(&id);
    });
    if spawned.is_err() {
        jobs.release(&account_id);
    }
}

/// What the store records for an account after a connection attempt.
enum Transition {
    Connected,
    Connection(ConnectionPause),
    Credential(CredentialPause),
}

/// How a live session ended.
enum Served {
    /// The worker was told to stop.
    Stopped,
    /// The account no longer syncs (paused, disconnected or removed).
    Ended,
    /// The session failed; recovery reconnects. `completed_a_pass` says
    /// whether it proved healthy first (see [`SessionBackoff`]).
    /// `refused` is an answer to one intent or body, which a new session
    /// leaves aside ([`bodies::FailedBodies`]).
    Failed {
        error: ImapError,
        completed_a_pass: bool,
        refused: bool,
    },
    /// The server refused one mailbox's command and the session is
    /// gone; the worker reconnects at once, leaving that mailbox out.
    /// `completed_a_pass` as for `Failed`.
    Refused { completed_a_pass: bool },
    /// The network came back or changed: the session may be dead
    /// without either end saying so, and the worker replaces it.
    Stale,
}

/// How a recovery ended.
enum Recovery {
    /// Boxed: a live session is large and moves once.
    Connected(Box<Connection>),
    Stopped,
    /// The network may answer again: connect now, with the backoff at
    /// its first step.
    Retry,
    Restart,
}

/// A failure before any IMAP exchange, recorded by the connector: the
/// reconnect policy sees only a non-retryable `ImapError`.
enum SetupFailure {
    Secret(SecretError),
    UnusableSecret,
}

/// Record the worker's next attempt and why (spec/04's table):
/// offline for an I/O failure, not answering for another failure.
/// `wait` is the transport's delay before the next attempt.
fn record_reconnect(worker: &Worker, account_id: &str, cause: &ImapError, wait: Duration) {
    let now_ms = worker.resources().now().as_millis();
    let next_retry_ms = now_ms + wait.as_millis() as i64;
    let last_sync_ms = worker
        .statuses()
        .get(account_id)
        .and_then(|status| status.last_sync_ms);
    let condition = reconnect_condition(cause, next_retry_ms);
    worker.statuses().set(
        account_id,
        LiveStatus {
            last_sync_ms,
            condition,
        },
    );
}

async fn run_account(
    worker: &Worker,
    account_id: &str,
    stop: watch::Receiver<bool>,
    mut network: watch::Receiver<()>,
    poll: watch::Receiver<()>,
    threads: &Arc<ThreadRebuilds>,
    opened: Arc<ImapOpened>,
) {
    // However the worker was asked for (a replayed setup, a pause that
    // raced the start), an account that no longer syncs gets no session.
    let id = account_id.to_owned();
    let syncable = worker
        .blocking(|resources| resources.read(syncable_accounts))
        .await;
    if !matches!(syncable, Ok(Ok(accounts)) if accounts.contains(&id)) {
        return;
    }
    // Startup recovery (spec/04), before any session: an intent a crash
    // left `in_flight` is `pending` again, and so can be undone or
    // cancelled, even while the server can't be reached.
    intents::recover(worker, account_id).await;
    let endpoint = worker
        .blocking(move |resources| resources.read(|tx| imap_endpoint(tx, &id)))
        .await;
    let Ok(Ok(endpoint)) = endpoint else {
        return;
    };
    let policy = Policy::for_provider(endpoint.provider);
    // A Bridge account is trusted by its pin alone: without a usable
    // one there is nothing to trust, and the re-trust flow (spec/10)
    // gives it one. A generic account is trusted by the platform
    // verifier and needs no pin.
    let pin = match endpoint.provider {
        ImapProvider::ProtonBridge => match endpoint
            .trusted_cert_sha256
            .as_deref()
            .and_then(CertificatePin::from_hex)
        {
            Some(pin) => Some(pin),
            None => {
                record(
                    worker,
                    account_id,
                    Transition::Connection(ConnectionPause::CertificateChanged),
                )
                .await;
                return;
            }
        },
        ImapProvider::GenericImap => worker.resources().generic_imap_pin(),
    };
    let mut connector = AccountConnector {
        worker: worker.clone(),
        endpoint,
        pin,
        setup_failure: None,
    };
    let mut reconnector = Reconnector::new();
    let mut sessions = SessionBackoff::new();
    let (watched_endpoint, watcher_stop) = (connector.endpoint.clone(), stop.clone());
    let watcher_network = network.clone();
    let start_idle = move || {
        start_watcher(
            worker,
            &watched_endpoint,
            pin,
            &watcher_stop,
            &watcher_network,
        )
    };
    let mut carried = Carried {
        refusals: pass::Refusals::default(),
        identity: pass::IdentityChecks::default(),
        looks: pass::Looks::default(),
        queues: Queues {
            opened,
            failed: bodies::FailedBodies::default(),
            bodies: bodies::BodyQueue::default(),
            wake: poll,
            woken: false,
            filed: false,
        },
        idle: None,
        start_idle: &start_idle,
        threads,
    };
    let mut failure: Option<ImapError> = None;
    loop {
        let recovery = match failure.take() {
            None => {
                establish(
                    worker,
                    account_id,
                    &mut reconnector,
                    &mut connector,
                    &stop,
                    &mut network,
                )
                .await
            }
            Some(failure) => {
                recover(
                    worker,
                    account_id,
                    &mut reconnector,
                    &mut connector,
                    failure,
                    &stop,
                    &mut network,
                )
                .await
            }
        };
        let mut connection = match recovery {
            Recovery::Connected(connection) => *connection,
            Recovery::Stopped => return,
            Recovery::Retry => {
                reconnector = Reconnector::new();
                sessions = SessionBackoff::new();
                continue;
            }
            Recovery::Restart => {
                tokio::select! {
                    () = tokio::time::sleep(RESTART_DELAY) => {}
                    () = nudged(&mut network) => {
                        reconnector = Reconnector::new();
                        sessions = SessionBackoff::new();
                    }
                    () = stopped(stop.clone()) => return,
                }
                continue;
            }
        };
        record(worker, account_id, Transition::Connected).await;
        let served = serve(
            worker,
            account_id,
            policy,
            &mut connection,
            &stop,
            &mut network,
            &mut carried,
        )
        .await;
        match served {
            // A session stopped mid-command is unusable; dropping it
            // closes the socket.
            Served::Stopped => return,
            Served::Ended => {
                tokio::select! {
                    _ = connection.logout() => {}
                    () = stopped(stop.clone()) => {}
                }
                return;
            }
            Served::Failed {
                error,
                completed_a_pass,
                refused,
            } => {
                let wait = sessions.after_failure(completed_a_pass);
                if !wait.is_zero() {
                    record_reconnect(worker, account_id, &error, wait);
                    tokio::select! {
                        () = tokio::time::sleep(wait) => {}
                        () = nudged(&mut network) => {
                            sessions = SessionBackoff::new();
                            continue;
                        }
                        () = stopped(stop.clone()) => return,
                    }
                }
                // The transport's backoff retries no refusal: it would
                // end in the restart delay, for one body's sake.
                failure = (!refused).then_some(error);
            }
            // Dropped without LOGOUT, which a dead socket would hold up.
            Served::Stale => sessions.proven(),
            // A refused mailbox ends a session that may have proved
            // the account; the next session starts at once.
            Served::Refused { completed_a_pass } => {
                if completed_a_pass {
                    sessions.proven();
                }
            }
        }
    }
}

/// Start the account's IDLE watcher on its own session. It ends with
/// the worker: on the stop signal, or once the returned receiver is
/// dropped. If it cannot start, the receiver reports it gone and the
/// worker polls.
fn start_watcher(
    worker: &Worker,
    endpoint: &ImapEndpoint,
    pin: Option<CertificatePin>,
    stop: &watch::Receiver<bool>,
    network: &watch::Receiver<()>,
) -> watch::Receiver<IdleState> {
    let (state, idle) = watch::channel(IdleState::default());
    let endpoint = endpoint.clone();
    let stop = stop.clone();
    let network = network.clone();
    let _ = worker.spawn_worker(move |worker| {
        let connector = AccountConnector {
            worker,
            endpoint,
            pin,
            setup_failure: None,
        };
        idle::watch_inbox(connector, stop, network, state)
    });
    idle
}

/// The first attempt of a connection, raced against the stop signal and
/// started over when the network changes under it, then the backoff's
/// retries.
async fn establish(
    worker: &Worker,
    account_id: &str,
    reconnector: &mut Reconnector,
    connector: &mut AccountConnector,
    stop: &watch::Receiver<bool>,
    network: &mut watch::Receiver<()>,
) -> Recovery {
    let first = tokio::select! {
        result = connector.connect() => result,
        () = nudged(network) => return Recovery::Retry,
        () = stopped(stop.clone()) => return Recovery::Stopped,
    };
    match first {
        Ok(connection) => Recovery::Connected(Box::new(connection)),
        Err(failure) => {
            recover(
                worker,
                account_id,
                reconnector,
                connector,
                failure,
                stop,
                network,
            )
            .await
        }
    }
}

/// Resolves when the network may answer again (spec/07
/// `retry_connections`), once per signal.
pub(crate) async fn nudged(network: &mut watch::Receiver<()>) {
    if network.changed().await.is_err() {
        // The engine is going away; the stop signal ends the worker.
        std::future::pending::<()>().await;
    }
}

/// Run sync passes on a live session while the account syncs: a
/// full pass first and on `Schedule`'s cadence, an INBOX pass on each
/// IDLE hint, poll or engine wake. Each pass races the stop signal, so shutdown
/// never waits for a long backfill. The IDLE watcher starts after the
/// first pass, so its session never competes with the initial sync.
async fn serve(
    worker: &Worker,
    account_id: &str,
    policy: Policy,
    connection: &mut Connection,
    stop: &watch::Receiver<bool>,
    network: &mut watch::Receiver<()>,
    carried: &mut Carried<'_>,
) -> Served {
    let mut schedule = Schedule::new(Instant::now());
    // A new session is the pass after a reconnect: every mailbox's
    // identity is due again (spec/04 step 7).
    carried.identity.reset();
    intents::recover(worker, account_id).await;
    // The watcher may be gone (no IDLE, or it could not start); then
    // its last state says nothing and the worker polls.
    let mut watching = true;
    // Whether the engine can still wake the worker; it always can while
    // the engine runs.
    let mut wakeable = true;
    let mut completed_a_pass = false;
    let acquired = carried.queues.failed.acquired;
    loop {
        if !still_syncable(worker, account_id).await {
            return Served::Ended;
        }
        let seen = carried
            .idle
            .as_mut()
            .map_or_else(IdleState::default, |idle| *idle.borrow_and_update());
        let began = Instant::now();
        let scope = schedule.scope(began, seen);
        let passed = tokio::select! {
            result = pass::run(
                worker,
                account_id,
                policy,
                connection,
                scope,
                carried,
            ) => result,
            () = stopped(stop.clone()) => return Served::Stopped,
        };
        // The queues next: a planned flag change reaches the server as
        // soon as the pass that stored its occurrence has run. A session
        // that ended on a failure runs none, and the next session's pass
        // brings them back.
        let mut more = false;
        if passed.is_ok() {
            carried.queues.bodies = bodies::BodyQueue::default();
            let ran = tokio::select! {
                result = run_queues(worker, account_id, policy, connection, &mut carried.queues) => result,
                () = stopped(stop.clone()) => return Served::Stopped,
            };
            match ran {
                Ok(left) => more = left,
                Err(error) => return carried.queues.ended(error, completed_a_pass, acquired),
            }
        }
        // The pass has ended, however it ended: messages it stored get
        // their threads now (spec/02 "Threads"), not at the next open.
        // The rebuild does nothing when no batch stored a new message,
        // and a refusal means shutdown began.
        schedule_threads(worker, carried.threads);
        crate::events::log_slow(worker, "slow_imap_pass", account_id, began.elapsed());
        match passed {
            Ok(()) => {
                completed_a_pass = true;
                // A successful pass moves the last sync time and clears
                // any retry condition (plan M2.7b2).
                worker.statuses().set(
                    account_id,
                    LiveStatus {
                        last_sync_ms: Some(worker.resources().now().as_millis()),
                        condition: LiveCondition::Synced,
                    },
                );
            }
            Err(pass::PassError::Session(error)) => {
                return Served::Failed {
                    error,
                    completed_a_pass,
                    refused: false,
                };
            }
            Err(pass::PassError::Refused { mailbox_id }) => {
                carried.refusals.refuse(mailbox_id, Instant::now());
                return Served::Refused { completed_a_pass };
            }
            Err(pass::PassError::Queue(error)) => {
                return carried.queues.ended(error, completed_a_pass, acquired);
            }
            Err(pass::PassError::Look) => return Served::Refused { completed_a_pass },
        }
        let idle = carried.idle.get_or_insert_with(carried.start_idle);
        let rested_from = Instant::now();
        loop {
            // A message the worker filed shows in its new mailbox once
            // that is read (spec/04 step 5).
            if std::mem::take(&mut carried.queues.filed) {
                schedule.look_now(Instant::now());
            }
            let mut seen = *idle.borrow();
            seen.live &= watching;
            let due = rested_from + schedule.rest(rested_from, seen);
            tokio::select! {
                // A returned network raises the wake too: the session it
                // may have killed is replaced first.
                biased;
                () = stopped(stop.clone()) => return Served::Stopped,
                () = nudged(network) => return Served::Stale,
                () = tokio::time::sleep_until(due.into()) => break,
                changed = idle.changed(), if watching => {
                    if changed.is_err() {
                        watching = false;
                    } else if schedule.hinted(Instant::now(), *idle.borrow()) {
                        break;
                    }
                }
                // A local change or an opened body woke the account
                // workers (spec/04 "Pace"): the queues run now, then an
                // INBOX pass as after an IDLE hint, rather than at the
                // next full pass, up to 15 minutes away while IDLE runs.
                changed = carried.queues.wake.changed(), if wakeable => {
                    if changed.is_err() {
                        wakeable = false;
                    } else {
                        carried.queues.woken = true;
                        break;
                    }
                }
                // A queue longer than its batch goes on without a rest,
                // after anything above that came in meanwhile.
                () = std::future::ready(()), if more => {
                    let ran = tokio::select! {
                        result = run_queues(worker, account_id, policy, connection, &mut carried.queues) => result,
                        () = stopped(stop.clone()) => return Served::Stopped,
                    };
                    match ran {
                        Ok(left) => more = left,
                        Err(error) => return carried.queues.ended(error, completed_a_pass, acquired),
                    }
                }
            }
        }
    }
}

/// The work a session does between passes, and inside one when the
/// engine wakes the worker: the planned intents and the body queue.
struct Queues {
    /// The opened message ids the body queue fetches first (spec/04
    /// step 4), most recent first.
    opened: Arc<ImapOpened>,
    failed: bodies::FailedBodies,
    bodies: bodies::BodyQueue,
    /// The engine's wake after a local change or an opened body
    /// ([`AccountJobs::wake`]).
    wake: watch::Receiver<()>,
    /// A wake that ended a rest, for the pass that follows it.
    woken: bool,
    /// Whether a move or copy ran since the last look at the mailboxes.
    filed: bool,
}

impl Queues {
    /// Whether the engine woke the worker since this was last asked.
    fn take_wake(&mut self) -> bool {
        let changed = self.wake.has_changed().unwrap_or(false);
        self.wake.borrow_and_update();
        std::mem::take(&mut self.woken) || changed
    }

    /// How a queue's failure ends the session. `acquired` is
    /// [`bodies::FailedBodies::acquired`] when the session began.
    fn ended(&self, error: ImapError, completed_a_pass: bool, acquired: u64) -> Served {
        Served::Failed {
            refused: is_refusal(&error),
            error,
            // Without any progress the backoff grows, so a server that
            // refuses every body isn't logged in to in a loop.
            completed_a_pass: completed_a_pass || self.failed.acquired > acquired,
        }
    }
}

/// Run a batch of each queue: the planned intents (spec/04 "Intents and
/// the mutation matrix"), then bodies (step 4). Answers whether either
/// has more.
async fn run_queues(
    worker: &Worker,
    account_id: &str,
    policy: Policy,
    connection: &mut Connection,
    queues: &mut Queues,
) -> Result<bool, ImapError> {
    let intents = intents::drain(worker, account_id, policy, connection, &mut queues.filed).await?;
    let bodies = bodies::drain(worker, account_id, policy, connection, queues).await?;
    Ok(intents || bodies)
}

/// Whether the server, or a limit on what is read from it, refused one
/// request: the session is gone, but a new one is worth starting for
/// everything else.
fn is_refusal(error: &ImapError) -> bool {
    matches!(
        error,
        ImapError::Command { .. }
            | ImapError::Malformed
            | ImapError::FrameBudgetExceeded
            | ImapError::BodyBudgetExceeded { .. }
            | ImapError::ResponseBudgetExceeded { .. }
    )
}

/// The message ids the user opened, per IMAP account, most recent
/// first and bounded (spec/04 "Acquire bodies": opened first, then
/// newest). In memory only.
#[derive(Default)]
pub(crate) struct ImapOpened {
    state: Mutex<HashMap<String, Vec<i64>>>,
}

impl ImapOpened {
    /// Note an open, making `message_id` the account's most recent.
    pub(crate) fn note(&self, account_id: &str, message_id: i64) {
        let mut state = self.state.lock().expect("the opened-body lock poisoned");
        let opened = state.entry(account_id.to_owned()).or_default();
        opened.retain(|id| *id != message_id);
        opened.insert(0, message_id);
        opened.truncate(MAX_PENDING_BODIES);
    }

    /// The account's opened message ids, most recent first.
    pub(crate) fn ids(&self, account_id: &str) -> Vec<i64> {
        self.state
            .lock()
            .expect("the opened-body lock poisoned")
            .get(account_id)
            .cloned()
            .unwrap_or_default()
    }
}

/// What outlives one session of an account's worker: the refused
/// mailboxes' cooldowns, and the IDLE watcher, started once after the
/// first pass.
struct Carried<'a> {
    refusals: pass::Refusals,
    /// When each mailbox's identity re-check last ran (spec/04 step 7).
    identity: pass::IdentityChecks,
    looks: pass::Looks,
    queues: Queues,
    idle: Option<watch::Receiver<IdleState>>,
    start_idle: &'a (dyn Fn() -> watch::Receiver<IdleState> + Sync),
    /// The engine's thread rebuilds, asked for after each pass.
    threads: &'a Arc<ThreadRebuilds>,
}

/// Whether the account still syncs. A failed read keeps the worker
/// going: the pass's own writes fail harmlessly, and the next check
/// reads again.
async fn still_syncable(worker: &Worker, account_id: &str) -> bool {
    let id = account_id.to_owned();
    match worker
        .blocking(|resources| resources.read(syncable_accounts))
        .await
    {
        Ok(Ok(accounts)) => accounts.contains(&id),
        _ => true,
    }
}

/// Retry through the transport's backoff (spec/04: 1 s to 5 min). A
/// refused connection shows "Bridge isn't running" while it retries;
/// the state write runs beside the retry, which must not block.
async fn recover(
    worker: &Worker,
    account_id: &str,
    reconnector: &mut Reconnector,
    connector: &mut AccountConnector,
    failure: ImapError,
    stop: &watch::Receiver<bool>,
    network: &mut watch::Receiver<()>,
) -> Recovery {
    let (pause, mut paused) = watch::channel(None::<ConnectionPause>);
    let result = {
        let mut retry = Box::pin(reconnector.retry(
            failure,
            connector,
            async {
                tokio::select! {
                    () = stopped(stop.clone()) => {}
                    () = nudged(network) => {}
                }
            },
            |wait: ReconnectWait<'_>| {
                record_reconnect(worker, account_id, wait.cause, wait.delay);
                if let Some(next) = retrying_pause(wait.cause) {
                    pause.send_if_modified(|current| {
                        let changed = *current != Some(next);
                        *current = Some(next);
                        changed
                    });
                }
            },
        ));
        loop {
            tokio::select! {
                result = &mut retry => break result,
                changed = paused.changed() => {
                    if changed.is_err() {
                        break retry.await;
                    }
                    let next = *paused.borrow_and_update();
                    if let Some(next) = next {
                        record(worker, account_id, Transition::Connection(next)).await;
                    }
                }
            }
        }
    };
    match result {
        Ok(connection) => Recovery::Connected(Box::new(connection)),
        Err(ReconnectError::Cancelled) if *stop.borrow() => Recovery::Stopped,
        Err(ReconnectError::Cancelled) => Recovery::Retry,
        Err(ReconnectError::Paused { cause }) => {
            // A stop that raced the attempt must not record a pause: a
            // secret read cut short by the engine stopping would read
            // as an unavailable secret store.
            if *stop.borrow() {
                return Recovery::Stopped;
            }
            let Some(transition) = paused_transition(connector, &cause) else {
                return Recovery::Restart;
            };
            record(worker, account_id, transition).await;
            Recovery::Stopped
        }
    }
}

/// The pause a retried failure shows: only a refused connection names
/// one (spec/04); timeouts and dropped sessions retry silently.
fn retrying_pause(cause: &ImapError) -> Option<ConnectionPause> {
    match cause {
        ImapError::Io {
            kind: ErrorKind::ConnectionRefused,
            ..
        } => Some(ConnectionPause::ConnectionRefused),
        _ => None,
    }
}

/// The condition a retried failure shows (spec/04's table): offline
/// for an I/O failure (Bridge not running, a reset, a timeout), not
/// answering when the server answered but the exchange failed.
fn reconnect_condition(cause: &ImapError, next_retry_ms: i64) -> LiveCondition {
    match cause {
        ImapError::Io { .. } | ImapError::HostNotFound => LiveCondition::Offline { next_retry_ms },
        _ => LiveCondition::NotAnswering { next_retry_ms },
    }
}

/// The state a failure the transport will not retry records, or `None`
/// for a protocol fault no state names (the worker starts over later).
fn paused_transition(connector: &mut AccountConnector, cause: &ImapError) -> Option<Transition> {
    if let Some(failure) = connector.setup_failure.take() {
        return Some(match failure {
            SetupFailure::Secret(error) => Transition::Credential(credential_pause(error)),
            // A stored secret unusable as a LOGIN argument needs re-entry.
            SetupFailure::UnusableSecret => Transition::Connection(ConnectionPause::LoginRejected),
        });
    }
    connection_pause(cause).map(Transition::Connection)
}

/// The pause a connection failure the transport will not retry shows
/// (spec/04's table). A generic server's untrusted certificate pauses
/// the account visibly rather than restarting it in silence; nothing in
/// the app can trust it (spec/10).
fn connection_pause(cause: &ImapError) -> Option<ConnectionPause> {
    match cause {
        ImapError::LoginRefused | ImapError::LoginDisabled => Some(ConnectionPause::LoginRejected),
        ImapError::PinMismatch { .. } => Some(ConnectionPause::CertificateChanged),
        ImapError::CertificateRejected { .. } => Some(ConnectionPause::CertificateUntrusted),
        _ => None,
    }
}

/// The credential pause a secret-store failure shows (spec/10: kinds
/// only).
fn credential_pause(error: SecretError) -> CredentialPause {
    match error {
        SecretError::NotFound => CredentialPause::NotStored,
        SecretError::Unavailable => CredentialPause::StoreUnavailable,
        SecretError::Refused => CredentialPause::StoreRefused,
        SecretError::InvalidRef => CredentialPause::StoreFailed,
    }
}

/// Record a transition. Best effort: the state is what the health
/// surface shows, and a failed write leaves the previous one, which the
/// next attempt corrects. A pause another blocker outranks (a user
/// pause, a credential pause) stays, by the store's own guard.
async fn record(worker: &Worker, account_id: &str, transition: Transition) {
    let id = account_id.to_owned();
    let _ = worker
        .resources()
        .write(WritePriority::Sync, move |tx| match transition {
            Transition::Connected => clear_connection_pause(tx, &id).map(|_| ()),
            Transition::Connection(pause) => pause_for_connection(tx, &id, pause),
            Transition::Credential(pause) => pause_for_credential(tx, &id, pause),
        })
        .await;
    // The account's state changed: its health row did too (plan M2.7b2).
    worker.statuses().rows_changed();
}

/// Resolves once the worker is told to stop, or its registry entry is
/// gone.
async fn stopped(mut stop: watch::Receiver<bool>) {
    while !*stop.borrow_and_update() {
        if stop.changed().await.is_err() {
            return;
        }
    }
}

/// A source of fresh sessions for one account (sb-imap's `Connector`):
/// every attempt reads the credential anew on the blocking pool
/// (spec/10) and drops it with the attempt.
struct AccountConnector {
    worker: Worker,
    endpoint: ImapEndpoint,
    pin: Option<CertificatePin>,
    setup_failure: Option<SetupFailure>,
}

impl Connector for AccountConnector {
    fn connect(&mut self) -> ConnectAttempt<'_> {
        Box::pin(async move {
            let reference = self.endpoint.credential_ref.clone();
            let secret = self
                .worker
                .blocking(move |resources| resources.get_secret(&reference))
                .await;
            let secret = match secret {
                Ok(Ok(secret)) => secret,
                Ok(Err(error)) => return Err(self.fail(SetupFailure::Secret(error))),
                Err(_) => return Err(self.fail(SetupFailure::Secret(SecretError::Unavailable))),
            };
            let Ok(password) = Password::from_secret(&secret) else {
                return Err(self.fail(SetupFailure::UnusableSecret));
            };
            drop(secret);
            connect_account(&self.endpoint, self.pin, password).await
        })
    }
}

impl AccountConnector {
    /// Record a setup failure and answer the error the reconnect policy
    /// never retries, so recovery ends and reads the recorded cause.
    fn fail(&mut self, failure: SetupFailure) -> ImapError {
        self.setup_failure = Some(failure);
        ImapError::Command {
            operation: "credential",
            message: "the account's credential could not be used".to_owned(),
        }
    }
}

#[cfg(test)]
mod tests;
