//! The engine (spec/01 "Process model and threading", spec/07
//! "Lifecycle"): the one owner of the Tokio runtime and the store
//! handle. `open_core` creates it, `Core::shutdown` ends it. Store
//! reads run on the runtime's blocking pool; writes await the writer's
//! own future, which works under any executor — so the futures this
//! crate returns are runtime-neutral and a shell (the CLI, later the
//! FFI layer) can drive them with anything.

use std::path::Path;
use std::sync::{Arc, Condvar, Mutex};

use tokio::runtime::{Handle, Runtime};
use tokio::task::{JoinError, JoinHandle};

use crate::EngineError;
use crate::import::ImportJobs;
use crate::index::IndexJobs;
use crate::received::ReceivedJobs;
use crate::threads::ThreadRebuilds;
use crate::windows::{StoreGenerations, Windows};
use sb_resources::{
    LogDetail, Resources, SEARCH_EXTRACTOR_VERSION, WritePriority, appearance_generation,
    list_generation, reconcile_search_target, search_generation, target_version,
};

/// The name of the worker a dropped engine closes its store on.
const CLOSE_THREAD_NAME: &str = "sb-engine-close";

/// The name of the thread an engine is opened on.
const OPEN_THREAD_NAME: &str = "sb-engine-open";

/// The open thread's body, as handed to a [`SpawnOpen`].
pub(crate) type OpenBody = Box<dyn FnOnce() + Send>;

/// Starts the thread an engine is opened on. Production spawns an OS
/// thread; a test can refuse, as an exhausted OS would.
pub(crate) type SpawnOpen = fn(OpenBody) -> std::io::Result<()>;

/// Opens the store's resources on the open thread: production uses the
/// real seams, crash-cut tests an injected filesystem.
type OpenResources = Box<dyn FnOnce(&Path) -> Result<Resources, sb_resources::StoreError> + Send>;

/// The production [`SpawnOpen`]: a named, detached OS thread.
fn spawn_open_thread(body: OpenBody) -> std::io::Result<()> {
    std::thread::Builder::new()
        .name(OPEN_THREAD_NAME.to_owned())
        .spawn(body)
        .map(drop)
}

/// Owners released by the cleanup worker after counted work drains.
type Cleanup = (
    Arc<Resources>,
    Arc<BlockingWork>,
    Arc<crate::bodies::Leases>,
    Arc<Windows>,
);

/// The engine: one multi-threaded runtime and the store's one handle
/// (spec/01), plus a cleanup worker reserved at open. Every operation
/// goes through here.
///
/// On drop the store handle goes to the cleanup worker (closing a store
/// joins its writer thread, which must not block an async caller), then
/// the runtime shuts down in the background.
pub struct Engine {
    resources: Option<Arc<Resources>>,
    blocking: Arc<BlockingWork>,
    runtime: OwnedRuntime,
    /// The open windows and the debug source behind them (spec/07
    /// "Queries"): in memory only — no store reads. Shared with the
    /// runtime tasks the window calls run on.
    windows: Arc<Windows>,
    /// Import jobs with a live worker, and their cancel flags (spec/09).
    imports: Arc<ImportJobs>,
    index: Arc<IndexJobs>,
    received: Arc<ReceivedJobs>,
    /// The backup and GC schedule (spec/03 "Scheduled maintenance").
    maintenance: Arc<crate::maintenance::MaintenanceJobs>,
    /// The backups `start_backup` is copying (spec/07).
    backup_copies: Arc<crate::backups::BackupCopies>,
    /// One sync worker per syncable IMAP account (spec/04).
    accounts: Arc<crate::account_sync::AccountJobs>,
    /// The sync workers' live status per account, bumped into the
    /// account-health generation on every change (plan M2.7b2).
    worker_statuses: Arc<crate::account_health::WorkerStatuses>,
    /// The in-memory Proton sign-in conversations and their idempotency
    /// keys (spec/07): at most ten minutes, nothing durable before
    /// `Complete`.
    pub(crate) proton_sign_ins: Arc<tokio::sync::Mutex<crate::proton::SignIns>>,
    /// The sessions restored from the secret store at open, one per
    /// Proton account, with their unlocked keys (spec/04 "Restore on
    /// start"). In memory only.
    pub(crate) proton_sessions:
        Arc<tokio::sync::Mutex<std::collections::HashMap<String, crate::proton::RestoredSession>>>,
    /// Fires once the open-time Proton restore pass has finished, so a
    /// test can await it without polling.
    pub(crate) proton_restore_done: Arc<tokio::sync::Notify>,
    /// The provider keys the user opened, per Proton account, most
    /// recent first (spec/04 "Acquire bodies"). In memory only.
    pub(crate) proton_opened: Arc<crate::proton_sync::ProtonOpened>,
    /// The IMAP messages the user opened, for the body queue.
    pub(crate) imap_opened: Arc<crate::account_sync::ImapOpened>,
    /// The human-verification challenge and answer held per Proton
    /// account (spec/04 "Human verification during sync"). In memory
    /// only (spec/10).
    pub(crate) proton_verifications: Arc<crate::proton_verification::ProtonVerifications>,
    /// The latest Proton evidence observed per unresolved send
    /// attempt, in memory only (spec/05 step 6, spec/07 `out_box()`).
    pub(crate) send_evidence: Arc<crate::proton_send::SendEvidence>,
    leases: Arc<crate::bodies::Leases>,
    search_memo: Arc<crate::search::SearchMemo>,
    /// Fires each draft-write point inside a draft command's write,
    /// so a crash-cut child can die inside the transaction (spec/11).
    #[cfg(test)]
    pub(crate) drafts_hook: Mutex<Option<crate::drafts::DraftWriteHook>>,
    /// Fires after a send captures its composition time and before it
    /// composes and publishes MIME, so a test can advance its clock.
    #[cfg(test)]
    pub(crate) send_publish_hook: Mutex<Option<Box<dyn FnOnce() + Send + 'static>>>,
    #[cfg(test)]
    accepted_commands: std::sync::atomic::AtomicUsize,
    /// The worker reserved at open that closes the store if the engine
    /// is dropped without `shutdown`; it ends when this sender drops.
    cleanup: std::sync::mpsc::Sender<Cleanup>,
}

/// The runtime, shut down without blocking however it is dropped: an
/// engine, or an `open` or `shutdown` future, may be dropped inside
/// another runtime's async context, where dropping a `Runtime` would
/// block and panic.
struct OwnedRuntime(Option<Runtime>);

impl OwnedRuntime {
    /// Start the runtime; an OS that refuses its threads is
    /// `Unavailable` (spec/01: threads are a startup resource). Tokio
    /// panics rather than erring when a worker thread can't be spawned,
    /// so the panic is caught and reported like the error.
    fn start() -> Result<Self, EngineError> {
        match std::panic::catch_unwind(Runtime::new) {
            Ok(Ok(runtime)) => Ok(Self(Some(runtime))),
            Ok(Err(e)) => Err(EngineError::unavailable(format!(
                "cannot start the engine's runtime: {e}"
            ))),
            Err(_) => Err(EngineError::unavailable(
                "cannot start the engine's runtime: the OS refused its threads",
            )),
        }
    }

    fn handle(&self) -> &Handle {
        self.0
            .as_ref()
            .expect("the runtime lives as long as its owner")
            .handle()
    }
}

impl Drop for OwnedRuntime {
    fn drop(&mut self) {
        if let Some(runtime) = self.0.take() {
            runtime.shutdown_background();
        }
    }
}

/// The blocking tasks still running on the store, and whether shutdown
/// or a restore's quiesce has begun. A caller that stops awaiting a read
/// doesn't stop its blocking task, so shutdown and the quiesce wait here
/// until every one has finished and given its store handle back, and
/// refuse new store work meanwhile. Only the quiesce ends, by resuming.
/// It also holds whether the engine is read-only (plan M1.8h5b2), which
/// stops long work the same way but refuses nothing here.
#[derive(Default)]
struct BlockingWork {
    state: Mutex<BlockingState>,
    idle: Condvar,
}

#[derive(Default)]
struct BlockingState {
    running: usize,
    /// A restore's quiesce (plan M1.8g): no new store work until it
    /// resumes; cleanup a dropped value owes still runs.
    quiesced: bool,
    /// The store latched on an integrity finding (spec/03 "Integrity"):
    /// long work stops at its next safe point and none restarts. Reads
    /// and commands are still admitted; the store refuses their writes.
    /// Only a restore that swaps an unlatched store in clears it.
    read_only: bool,
    closing: bool,
}

impl BlockingWork {
    fn state(&self) -> std::sync::MutexGuard<'_, BlockingState> {
        self.state
            .lock()
            .expect("a panicking thread held the engine's work lock")
    }

    /// Count one more blocking task, unless shutdown or a quiesce has
    /// begun.
    fn start(self: &Arc<Self>) -> Result<Running, EngineError> {
        let mut state = self.state();
        if state.closing {
            return Err(EngineError::unavailable("the core is shutting down"));
        }
        if state.quiesced {
            return Err(EngineError::unavailable("a restore is in progress"));
        }
        state.running += 1;
        Ok(Running(Arc::clone(self)))
    }

    /// Count one more cleanup task, which never touches the store:
    /// refused only once shutdown has begun, so a quiesce drops none.
    fn start_cleanup(self: &Arc<Self>) -> Result<Running, EngineError> {
        let mut state = self.state();
        if state.closing {
            return Err(EngineError::unavailable("the core is shutting down"));
        }
        state.running += 1;
        Ok(Running(Arc::clone(self)))
    }

    /// Whether long work must stop at its next safe point: shutdown, a
    /// restore's quiesce, or a read-only store. Work stopped by a
    /// quiesce resumes from its durable checkpoint when the engine
    /// resumes; on a read-only store it stays where it stopped.
    fn closing(&self) -> bool {
        let state = self.state();
        state.closing || state.quiesced || state.read_only
    }

    fn read_only(&self) -> bool {
        self.state().read_only
    }

    fn set_read_only(&self, read_only: bool) {
        self.state().read_only = read_only;
    }

    /// Refuse new store work and wait until the running tasks end: the
    /// restore's quiesce. [`BlockingWork::resume`] ends it.
    fn quiesce_and_wait(&self) {
        let mut state = self.state();
        state.quiesced = true;
        while state.running > 0 {
            state = self
                .idle
                .wait(state)
                .expect("a panicking thread held the engine's work lock");
        }
    }

    /// End a quiesce: store work is admitted again.
    fn resume(&self) {
        self.state().quiesced = false;
    }

    /// Refuse new blocking tasks and wait until the running ones end.
    fn close_and_wait(&self) {
        let mut state = self.state();
        state.closing = true;
        while state.running > 0 {
            state = self
                .idle
                .wait(state)
                .expect("a panicking thread held the engine's work lock");
        }
    }
}

/// Runs cleanup on the engine's blocking pool without waiting for it:
/// for work a dropped value owes — a `Drop` may run on any thread, the
/// foreign caller's included, where nothing may block (spec/07 "One
/// runtime"). Counted like other blocking work, so shutdown waits for
/// it; skipped once shutdown has begun, which drops everything anyway.
/// A restore's quiesce still runs it: it never touches the store.
pub(crate) struct Detached {
    handle: Handle,
    blocking: Arc<BlockingWork>,
}

impl Detached {
    /// Run `f` on the blocking pool, or not at all during shutdown.
    pub(crate) fn spawn(&self, f: impl FnOnce() + Send + 'static) {
        let Ok(running) = self.blocking.start_cleanup() else {
            return;
        };
        self.handle.spawn_blocking(move || {
            f();
            drop(running);
        });
    }
}

/// A long-running engine task such as an import job (spec/01
/// "Background jobs"). It counts as blocking work for its whole life, so
/// shutdown waits for it, and it sees shutdown begin so it can pause.
/// Fields drop in order: the store handle before the count.
#[derive(Clone)]
pub(crate) struct Worker {
    resources: Arc<Resources>,
    index: Arc<IndexJobs>,
    received: Arc<ReceivedJobs>,
    threads: Arc<ThreadRebuilds>,
    /// The per-account worker statuses this task updates (plan M2.7b2).
    statuses: Arc<crate::account_health::WorkerStatuses>,
    /// The window table and subscription sources (spec/07); the
    /// Proton event loop records new-mail arrivals here (plan M2.7c4).
    windows: Arc<Windows>,
    running: Arc<Running>,
    blocking: Arc<BlockingWork>,
    handle: Handle,
}

impl Worker {
    pub(crate) fn received(&self) -> &Arc<ReceivedJobs> {
        &self.received
    }

    pub(crate) fn indexer(&self) -> &Arc<IndexJobs> {
        &self.index
    }

    /// The thread rebuilds every sync worker asks for (spec/02 "Threads").
    pub(crate) fn threads(&self) -> &Arc<ThreadRebuilds> {
        &self.threads
    }

    /// The per-account worker statuses (plan M2.7b2); the sync workers
    /// record their last sync and retry condition here.
    pub(crate) fn statuses(&self) -> &Arc<crate::account_health::WorkerStatuses> {
        &self.statuses
    }

    /// The window table and subscription sources (spec/07); the
    /// Proton event loop records new-mail arrivals here (plan M2.7c4).
    pub(crate) fn windows(&self) -> &Arc<Windows> {
        &self.windows
    }

    pub(crate) fn resources(&self) -> &Resources {
        &self.resources
    }

    /// A check that blocking work can poll: must it stop (shutdown, a
    /// restore's quiesce, or a read-only store)?
    pub(crate) fn shutdown_check(&self) -> impl Fn() -> bool + Send + Sync + 'static {
        let blocking = Arc::clone(&self.blocking);
        move || blocking.closing()
    }

    /// Run `f` with the store on the blocking pool, inside this worker's
    /// count; the handle goes back before the count does.
    pub(crate) async fn blocking<T, F>(&self, f: F) -> Result<T, EngineError>
    where
        T: Send + 'static,
        F: FnOnce(&Resources) -> T + Send + 'static,
    {
        let resources = Arc::clone(&self.resources);
        let running = Arc::clone(&self.running);
        let task = self.handle.spawn_blocking(move || {
            let result = f(&resources);
            drop(resources);
            drop(running);
            result
        });
        task.await
            .map_err(|join| join_failed("run an engine job", join))
    }
}

/// Starts [`Worker`]s: the engine, or a worker handing work on. Refused
/// once shutdown has begun.
pub(crate) trait Spawn {
    fn spawn_worker<F, Fut>(&self, body: F) -> Result<(), EngineError>
    where
        F: FnOnce(Worker) -> Fut,
        Fut: std::future::Future<Output = ()> + Send + 'static;
}

impl Spawn for Engine {
    fn spawn_worker<F, Fut>(&self, body: F) -> Result<(), EngineError>
    where
        F: FnOnce(Worker) -> Fut,
        Fut: std::future::Future<Output = ()> + Send + 'static,
    {
        spawn(
            self.resources(),
            &self.index,
            &self.received,
            self.imports.threads(),
            &self.worker_statuses,
            self.windows(),
            &self.blocking,
            self.runtime.handle(),
            body,
        )
    }
}

impl Spawn for Worker {
    fn spawn_worker<F, Fut>(&self, body: F) -> Result<(), EngineError>
    where
        F: FnOnce(Worker) -> Fut,
        Fut: std::future::Future<Output = ()> + Send + 'static,
    {
        spawn(
            &self.resources,
            &self.index,
            &self.received,
            &self.threads,
            &self.statuses,
            &self.windows,
            &self.blocking,
            &self.handle,
            body,
        )
    }
}

#[allow(clippy::too_many_arguments)]
fn spawn<F, Fut>(
    resources: &Arc<Resources>,
    index: &Arc<IndexJobs>,
    received: &Arc<ReceivedJobs>,
    threads: &Arc<ThreadRebuilds>,
    statuses: &Arc<crate::account_health::WorkerStatuses>,
    windows: &Arc<Windows>,
    blocking: &Arc<BlockingWork>,
    handle: &Handle,
    body: F,
) -> Result<(), EngineError>
where
    F: FnOnce(Worker) -> Fut,
    Fut: std::future::Future<Output = ()> + Send + 'static,
{
    let worker = Worker {
        resources: Arc::clone(resources),
        index: Arc::clone(index),
        received: Arc::clone(received),
        threads: Arc::clone(threads),
        statuses: Arc::clone(statuses),
        windows: Arc::clone(windows),
        running: Arc::new(blocking.start()?),
        blocking: Arc::clone(blocking),
        handle: handle.clone(),
    };
    handle.spawn(body(worker));
    Ok(())
}

/// Which store a job registry resumes on after a restore's quiesce.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum StoreAfterRestore {
    /// The swap was refused: the same store, as it was.
    Same,
    /// The restored store: nothing the replaced one recorded applies.
    Replaced,
}

/// One counted blocking task; dropping it, at the task's end, counts it
/// out.
struct Running(Arc<BlockingWork>);

impl Drop for Running {
    fn drop(&mut self) {
        let mut state = self.0.state();
        state.running -= 1;
        if state.running == 0 {
            self.0.idle.notify_all();
        }
    }
}

/// An idempotency key's byte bound (spec/07 "Commands"): generous
/// for a UUID (`UUID().uuidString` is 36 ASCII bytes); the format is
/// not a validation rule.
pub(crate) const MAX_IDEMPOTENCY_KEY_BYTES: usize = 128;

/// The largest keyset page (spec/07: 1–1,000 rows).
pub(crate) const MAX_PAGE_LIMIT: u32 = 1_000;

/// Reject a `limit` outside `1..=1000` (spec/07), naming the query.
pub(crate) fn check_page_limit(limit: u32, what: &str) -> Result<(), EngineError> {
    if !(1..=MAX_PAGE_LIMIT).contains(&limit) {
        return Err(EngineError::invalid_input(
            "limit",
            format!("{what} is 1–{MAX_PAGE_LIMIT} rows"),
        ));
    }
    Ok(())
}

/// Reject an empty or overlong idempotency key before a command
/// submits anything (spec/07 "Commands"): two calls with `""` would
/// share one receipt slot and replay each other's effect.
pub(crate) fn validate_idempotency_key(key: &str) -> Result<(), EngineError> {
    if key.is_empty() {
        return Err(EngineError::invalid_input(
            "idempotency_key",
            "an idempotency key is required",
        ));
    }
    if key.len() > MAX_IDEMPOTENCY_KEY_BYTES {
        return Err(EngineError::invalid_input(
            "idempotency_key",
            format!("an idempotency key is at most {MAX_IDEMPOTENCY_KEY_BYTES} UTF-8 bytes"),
        ));
    }
    Ok(())
}

impl Engine {
    /// Start the runtime, then open the store at `data_root` on a
    /// thread of its own whose result comes back over a oneshot
    /// (spec/07 "Lifecycle"), so awaiting this future never blocks the
    /// caller's thread; dropping it midway shuts the fresh runtime down
    /// in the background.
    pub async fn open(data_root: impl AsRef<Path>) -> Result<Self, EngineError> {
        Self::open_with(data_root, spawn_open_thread).await
    }

    /// Open with the disposable cache used by body and attachment leases.
    pub async fn open_with_cache(
        data_root: impl AsRef<Path>,
        cache_root: impl AsRef<Path>,
    ) -> Result<Self, EngineError> {
        let cache_root = cache_root.as_ref().to_path_buf();
        Self::open_on(
            data_root.as_ref(),
            spawn_open_thread,
            Box::new(move |data| Resources::open_with_cache(data, &cache_root)),
        )
        .await
        .map_err(|error| match error {
            EngineError::InvalidInput { message, .. } if message.starts_with("cache root") => {
                EngineError::invalid_input("cache_root", message)
            }
            other => other,
        })
    }

    pub(crate) fn leases(&self) -> &Arc<crate::bodies::Leases> {
        &self.leases
    }

    /// [`Engine::open`] with the open thread's spawner as a parameter,
    /// so a test can refuse it as an exhausted OS would.
    ///
    /// The whole engine is built on a thread of its own, not the
    /// runtime's blocking pool: tokio queues a blocking task when it
    /// can't start a thread, so an open there could wait forever, while
    /// spawning a thread fails at once, as `Unavailable` (spec/01:
    /// threads are a startup resource). Building the engine there also
    /// means a finished open whose result is never polled drops an
    /// `Engine`, whose `Drop` closes the store off the caller's thread.
    pub(crate) async fn open_with(
        data_root: impl AsRef<Path>,
        spawn: SpawnOpen,
    ) -> Result<Self, EngineError> {
        Self::open_on(data_root.as_ref(), spawn, Box::new(Resources::open)).await
    }

    /// [`Engine::open`] on an injected filesystem, for crash-cut suites
    /// (spec/11).
    #[cfg(test)]
    pub(crate) async fn open_with_fs(
        data_root: impl AsRef<Path>,
        fs: Arc<dyn sb_resources::Fs>,
    ) -> Result<Self, EngineError> {
        let open = Box::new(move |root: &Path| Resources::open_with_fs(root, fs));
        Self::open_on(data_root.as_ref(), spawn_open_thread, open).await
    }

    /// [`Engine::open`] on an injected secret store, for setup suites.
    #[cfg(test)]
    pub(crate) async fn open_with_secrets(
        data_root: &Path,
        secrets: Arc<dyn sb_resources::SecretStore>,
    ) -> Result<Self, EngineError> {
        let open = Box::new(move |root: &Path| Resources::open_with_secrets(root, secrets));
        Self::open_on(data_root, spawn_open_thread, open).await
    }

    #[cfg(test)]
    pub(crate) async fn open_with_clock(
        root: &Path,
        fs: Arc<dyn sb_resources::Fs>,
        clock: Arc<dyn sb_resources::Clock>,
    ) -> Result<Self, EngineError> {
        let open = Box::new(move |root: &Path| Resources::open_with_clock(root, fs, clock));
        Self::open_on(root, spawn_open_thread, open).await
    }

    /// Test seam (the `test-seams` feature): open on an injected secret
    /// store, clock and explicit Proton trust roots and modulus verifier,
    /// the fake server's configuration (spec/11). Not part of the
    /// public lifecycle.
    #[cfg(any(test, feature = "test-seams"))]
    #[doc(hidden)]
    pub async fn open_with_proton(
        data_root: &Path,
        secrets: Arc<dyn sb_resources::SecretStore>,
        base_url: String,
        roots: Vec<sb_resources::CertificateDer<'static>>,
        verifier: Arc<dyn sb_resources::ModulusSignatureVerifier + Send + Sync>,
        clock: Arc<dyn sb_resources::Clock>,
    ) -> Result<Self, EngineError> {
        let transport = sb_resources::ProtonTransport::Explicit {
            base_url,
            trust: sb_resources::Trust::Roots(roots),
            verifier,
        };
        let open = Box::new(move |root: &Path| {
            sb_resources::Resources::open_with_proton(root, clock, secrets, transport)
        });
        Self::open_on(data_root, spawn_open_thread, open).await
    }

    /// Test seam: the fake Proton transport with the disposable
    /// rendition cache body leases need (spec/11).
    #[cfg(any(test, feature = "test-seams"))]
    #[doc(hidden)]
    pub async fn open_with_proton_and_cache(
        data_root: &Path,
        cache_root: &Path,
        secrets: Arc<dyn sb_resources::SecretStore>,
        base_url: String,
        roots: Vec<sb_resources::CertificateDer<'static>>,
        verifier: Arc<dyn sb_resources::ModulusSignatureVerifier + Send + Sync>,
        clock: Arc<dyn sb_resources::Clock>,
    ) -> Result<Self, EngineError> {
        let transport = sb_resources::ProtonTransport::Explicit {
            base_url,
            trust: sb_resources::Trust::Roots(roots),
            verifier,
        };
        let cache = cache_root.to_owned();
        let open = Box::new(move |root: &Path| {
            sb_resources::Resources::open_with_proton_and_cache(
                root, &cache, clock, secrets, transport,
            )
        });
        Self::open_on(data_root, spawn_open_thread, open).await
    }

    /// Test seam: open on an injected secret store and the pin of a
    /// loopback server standing for a generic IMAP one.
    #[cfg(test)]
    pub(crate) async fn open_with_generic_imap(
        data_root: &Path,
        secrets: Arc<dyn sb_resources::SecretStore>,
        pin: sb_resources::CertificatePin,
    ) -> Result<Self, EngineError> {
        let open =
            Box::new(move |root: &Path| Resources::open_with_generic_imap(root, secrets, pin));
        Self::open_on(data_root, spawn_open_thread, open).await
    }

    #[cfg(test)]
    pub(crate) async fn open_with_cache_fs(
        data_root: &Path,
        cache_root: &Path,
        fs: Arc<dyn sb_resources::Fs>,
    ) -> Result<Self, EngineError> {
        let cache = cache_root.to_owned();
        let open = Box::new(move |data: &Path| Resources::open_with_cache_fs(data, &cache, fs));
        Self::open_on(data_root, spawn_open_thread, open).await
    }

    async fn open_on(
        data_root: &Path,
        spawn: SpawnOpen,
        open: OpenResources,
    ) -> Result<Self, EngineError> {
        let data_root = data_root.to_path_buf();
        let runtime = OwnedRuntime::start()?;
        let (opened, received) = tokio::sync::oneshot::channel();
        spawn(Box::new(move || {
            let engine = open(&data_root)
                .map_err(EngineError::from)
                .and_then(|resources| {
                    let windows = Arc::new(Windows::new());
                    crate::events::log_panics(resources.log());
                    let resources = Arc::new(resources);
                    Ok(Self {
                        blocking: Arc::default(),
                        runtime,
                        worker_statuses: Arc::new(crate::account_health::WorkerStatuses::new(
                            Arc::clone(&windows),
                            Arc::clone(resources.log()),
                        )),
                        resources: Some(resources),
                        windows,
                        imports: Arc::default(),
                        index: Arc::default(),
                        received: Arc::default(),
                        maintenance: Arc::default(),
                        backup_copies: Arc::default(),
                        accounts: Arc::default(),
                        proton_sign_ins: Arc::default(),
                        proton_sessions: Arc::default(),
                        proton_restore_done: Arc::new(tokio::sync::Notify::new()),
                        proton_opened: Arc::default(),
                        imap_opened: Arc::default(),
                        proton_verifications: Arc::default(),
                        send_evidence: Arc::default(),
                        leases: Arc::default(),
                        search_memo: Arc::default(),
                        #[cfg(test)]
                        drafts_hook: Mutex::new(None),
                        #[cfg(test)]
                        send_publish_hook: Mutex::new(None),
                        #[cfg(test)]
                        accepted_commands: std::sync::atomic::AtomicUsize::new(0),
                        cleanup: start_cleanup_worker()?,
                    })
                })
                // A store that opened latched says so here, so everything
                // below already sees a read-only engine (spec/03
                // "Integrity").
                .and_then(|engine| {
                    let generations = engine.observe_store()?;
                    engine.windows.store_moved(generations.list);
                    engine.windows.search_moved(generations.search);
                    engine.windows.appearance_moved(generations.appearance);
                    Ok(engine)
                })
                // Recovery runs here, off the caller's thread, before
                // the engine is handed out (spec/09).
                .and_then(|engine| engine.recover_imports().map(|()| engine))
                // The stored extractor target reconciles before any
                // scheduling (spec/06 "Runtime rebuild driver").
                .and_then(|engine| engine.reconcile_index().map(|()| engine))
                .inspect(Engine::schedule_at_open);
            // A caller that stopped waiting drops the engine here.
            let _ = opened.send(engine);
        }))
        .map_err(|e| EngineError::unavailable(format!("cannot start the open thread: {e}")))?;
        received
            .await
            .map_err(|_| EngineError::internal("the thread opening the store panicked"))?
    }

    /// The store handle; present until `shutdown` or drop takes it.
    pub(crate) fn resources(&self) -> &Arc<Resources> {
        self.resources
            .as_ref()
            .expect("the store handle lives until shutdown")
    }

    /// The window table; crate-visible so the `windows` module can
    /// implement its share of `Engine`.
    pub(crate) fn windows(&self) -> &Arc<Windows> {
        &self.windows
    }

    /// The per-account worker statuses behind `account_health()`;
    /// crate-visible for the sync workers and commands (plan M2.7b2).
    pub(crate) fn worker_statuses(&self) -> &Arc<crate::account_health::WorkerStatuses> {
        &self.worker_statuses
    }

    /// The runtime's handle, for work a subscription dispatches after
    /// the call that made it returned.
    pub(crate) fn runtime_handle(&self) -> tokio::runtime::Handle {
        self.runtime.handle().clone()
    }

    /// The account worker registry; crate-visible for `account_sync`.
    pub(crate) fn account_jobs(&self) -> &Arc<crate::account_sync::AccountJobs> {
        &self.accounts
    }

    /// The per-account opened Proton message keys; crate-visible for
    /// the body queue and the reader's open.
    pub(crate) fn proton_opened(&self) -> &Arc<crate::proton_sync::ProtonOpened> {
        &self.proton_opened
    }

    pub(crate) fn imap_opened(&self) -> &Arc<crate::account_sync::ImapOpened> {
        &self.imap_opened
    }

    /// The import job registry; crate-visible for the `import` module.
    pub(crate) fn imports(&self) -> &Arc<ImportJobs> {
        &self.imports
    }

    pub(crate) fn indexer(&self) -> &Arc<IndexJobs> {
        &self.index
    }

    pub(crate) fn received(&self) -> &Arc<ReceivedJobs> {
        &self.received
    }

    pub(crate) fn backup_copies(&self) -> &Arc<crate::backups::BackupCopies> {
        &self.backup_copies
    }

    pub(crate) fn maintenance(&self) -> &Arc<crate::maintenance::MaintenanceJobs> {
        &self.maintenance
    }

    pub(crate) fn search_memo(&self) -> &Arc<crate::search::SearchMemo> {
        &self.search_memo
    }

    /// Observe command acceptance, after any preliminary asynchronous validation.
    #[cfg(test)]
    pub(crate) fn accepted_commands(&self) -> usize {
        self.accepted_commands
            .load(std::sync::atomic::Ordering::SeqCst)
    }

    /// Wait for `future` on the calling thread. Only for the open
    /// thread, which is outside the runtime and may block.
    pub(crate) fn block_on<F: std::future::Future>(&self, future: F) -> F::Output {
        self.runtime.handle().block_on(future)
    }

    /// Register the engine's observers on its store and read the
    /// generations they start from: subscriptions hear every committed
    /// list, Search and appearance generation from here on (spec/07),
    /// committed maintenance inputs wake the received worker, committed
    /// index work wakes the indexer (spec/06), and an
    /// integrity finding turns the engine read-only. Each generation's
    /// observer registers before its initial read, so no commit lands
    /// between them. At open and on the store a restore swapped in,
    /// whose writer and latch are new.
    fn observe_store(&self) -> Result<StoreGenerations, sb_resources::StoreError> {
        let resources = self.resources();
        let announced = Arc::clone(&self.windows);
        resources.observe_list_generation(Arc::new(move |generation| {
            announced.store_moved(generation);
        }));
        let list = resources.read(list_generation)?;
        let announced = Arc::clone(&self.windows);
        resources.observe_search_generation(Arc::new(move |generation| {
            announced.search_moved(generation);
        }));
        let search = resources.read(|tx| {
            search_generation(tx)?
                .try_into()
                .map_err(|_| sb_resources::StoreError::Corrupt {
                    detail: "negative search generation".into(),
                })
        })?;
        let announced = Arc::clone(&self.windows);
        resources.observe_appearance_generation(Arc::new(move |generation| {
            announced.appearance_moved(generation);
        }));
        let appearance = resources.read(appearance_generation)?;
        let maintenance = Arc::downgrade(&self.received);
        resources.observe_maintenance_inputs(Arc::new(move || {
            if let Some(worker) = maintenance.upgrade() {
                worker.wake();
            }
        }));
        let index = Arc::downgrade(&self.index);
        resources.observe_index_inputs(Arc::new(move || {
            if let Some(index) = index.upgrade() {
                index.wake();
            }
        }));
        self.watch_integrity();
        Ok(StoreGenerations {
            list,
            search,
            appearance,
        })
    }

    /// Turn read-only when the store latches on an integrity finding
    /// (spec/03 "Integrity", plan M1.8h5b2). The store tells its one
    /// observer once: as it latches, or during this call when it
    /// opened latched. The observer runs on the thread that latched,
    /// before the latch file is written, so it only raises flags:
    ///
    /// - long work (imports, exports, the thread rebuild) stops at its
    ///   next safe point, as for shutdown, and no thread rebuild
    ///   starts;
    /// - the account, index, received and maintenance workers stop and
    ///   none starts, so no remote effect follows the finding;
    /// - health subscriptions wake.
    ///
    /// It holds the registries, never the store, which owns it.
    fn watch_integrity(&self) {
        let blocking = Arc::clone(&self.blocking);
        let accounts = Arc::clone(&self.accounts);
        let index = Arc::clone(&self.index);
        let received = Arc::clone(&self.received);
        let maintenance = Arc::clone(&self.maintenance);
        let threads = Arc::clone(self.imports.threads());
        let windows = Arc::clone(&self.windows);
        let log = Arc::clone(self.resources().log());
        self.resources().observe_integrity_latch(Arc::new(move || {
            log.record("store_read_only", &[]);
            blocking.set_read_only(true);
            threads.stop();
            accounts.stop();
            index.stop();
            received.stop();
            maintenance.stop();
            windows.health_moved();
        }));
    }

    /// Whether the store latched on an integrity finding: nothing
    /// writes, and no background worker runs (spec/03 "Integrity").
    pub(crate) fn read_only(&self) -> bool {
        self.blocking.read_only()
    }

    /// Start the workers an open starts. A read-only engine starts
    /// none: each would stop at its first look.
    fn schedule_at_open(&self) {
        // First, so a read-only engine still arms its schedule: it
        // starts nothing there, and a restore that ends read-only mode
        // starts it.
        if crate::maintenance::SCHEDULED_AT_OPEN {
            self.schedule_maintenance();
        }
        if self.read_only() {
            return;
        }
        // Messages imported before the last complete rebuild get their
        // threads in the background (spec/02).
        self.schedule_threads();
        self.schedule_index();
        self.schedule_received();
        self.schedule_accounts();
        self.schedule_proton_restore();
    }

    /// Durable target reconciliation at open (spec/06): an older
    /// stored target starts or reuses the reset job; a same-or-newer
    /// target and a stored job's phase, cursors and holds are left
    /// exactly as committed. A read-only store keeps its target as
    /// stored: nothing rebuilds there. Runs on the open thread, outside
    /// the runtime, so it blocks on the engine's own handle.
    fn reconcile_index(&self) -> Result<(), EngineError> {
        if self.read_only() {
            return Ok(());
        }
        // Even a no-op writer job starts the asynchronous idle checkpoint.
        if self.resources().read(|tx| target_version(tx))? >= SEARCH_EXTRACTOR_VERSION {
            return Ok(());
        }
        let job_id = self.resources().new_uuid_string();
        self.block_on(self.resources().write(WritePriority::User, move |tx| {
            reconcile_search_target(tx, &job_id, SEARCH_EXTRACTOR_VERSION)
        }))?;
        Ok(())
    }

    /// A fresh UUID string for a command's idempotency key (spec/07
    /// "Commands"): for shells without their own UUID source.
    pub fn new_idempotency_key(&self) -> String {
        self.resources().new_uuid_string()
    }

    /// Shut the core down (spec/07 "Lifecycle"): wait for every
    /// blocking task on the store, including reads whose callers
    /// stopped waiting, then close the store — the clean-shutdown
    /// marker, the writer, the lease — and end the runtime without
    /// blocking an async context. A close failure is reported to the
    /// caller, who has nothing left to do: the next open's
    /// `quick_check` is the safety net (spec/03).
    pub async fn shutdown(mut self) -> Result<(), EngineError> {
        self.windows.shut();
        self.accounts.stop();
        self.index.stop();
        self.received.stop();
        self.maintenance.stop();
        let resources = self
            .resources
            .take()
            .expect("the store handle lives until shutdown");
        let blocking = Arc::clone(&self.blocking);
        let leases = self.leases.clone();
        let windows = Arc::clone(&self.windows);
        let closing = self.runtime.handle().spawn_blocking(move || {
            blocking.close_and_wait();
            windows.release_selections();
            leases.close();
            close_resources(resources)
        });
        match closing.await {
            Ok(closed) => closed.map_err(EngineError::from),
            Err(join) => Err(join_failed("close the store", join)),
        }
    }

    /// Run an accepted command and the work it schedules as one worker,
    /// so a caller that stops waiting cannot strand an accepted job.
    pub(crate) async fn command<T, F, Fut>(&self, body: F) -> Result<T, EngineError>
    where
        T: Send + 'static,
        F: FnOnce(Worker) -> Fut,
        Fut: std::future::Future<Output = Result<T, EngineError>> + Send + 'static,
    {
        let (answer, answered) = tokio::sync::oneshot::channel();
        let log = Arc::clone(self.resources().log());
        self.spawn_worker(move |worker| {
            let run = body(worker);
            async move {
                let result = run.await;
                if let Err(error) = &result {
                    log.record(
                        "command_failed",
                        &[
                            (
                                "command",
                                LogDetail::Word(crate::events::command_name::<F>()),
                            ),
                            ("code", LogDetail::Word(error.code())),
                        ],
                    );
                }
                let _ = answer.send(result);
            }
        })?;
        #[cfg(test)]
        self.accepted_commands
            .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        answered
            .await
            .map_err(|_| EngineError::internal("a command ended without an answer"))?
    }

    /// Run `f` on the runtime's blocking pool, where reads belong
    /// (spec/01: nothing blocks a caller's thread), and flatten the
    /// join and the closure's own result into one error. The task is
    /// counted until it ends, so shutdown waits for it.
    pub(crate) async fn read_through<T, F>(&self, f: F) -> Result<T, EngineError>
    where
        T: Send + 'static,
        F: FnOnce(&Resources) -> Result<T, sb_resources::StoreError> + Send + 'static,
    {
        let running = self.blocking.start()?;
        let resources = Arc::clone(self.resources());
        let task = self.runtime.handle().spawn_blocking(move || {
            let result = f(&resources);
            // The handle goes back before the task counts out, so
            // shutdown finds itself holding the last one.
            drop(resources);
            drop(running);
            result
        });
        self.join(task).await
    }

    /// Run in-memory work on the runtime's blocking pool, so a caller's
    /// thread never does it (spec/07 "One runtime": nothing blocks the
    /// caller's thread) — the window table's lock and a 500,000-id
    /// index included. Counted like reads, so shutdown waits for it.
    pub(crate) async fn compute<T, F>(&self, f: F) -> Result<T, EngineError>
    where
        T: Send + 'static,
        F: FnOnce() -> Result<T, EngineError> + Send + 'static,
    {
        let running = self.blocking.start()?;
        let task = self.runtime.handle().spawn_blocking(move || {
            let result = f();
            drop(running);
            result
        });
        task.await
            .map_err(|join| join_failed("run on the runtime", join))?
    }

    /// A handle for cleanup no caller waits for, run like `compute` on
    /// the blocking pool — see `Detached`.
    pub(crate) fn detached(&self) -> Detached {
        Detached {
            handle: self.runtime.handle().clone(),
            blocking: Arc::clone(&self.blocking),
        }
    }

    /// Await one blocking task, mapping a failed join to `Internal` and
    /// the task's own store failure through `EngineError`.
    pub(crate) async fn join<T>(
        &self,
        handle: JoinHandle<Result<T, sb_resources::StoreError>>,
    ) -> Result<T, EngineError> {
        handle
            .await
            .map_err(|join| join_failed("run on the runtime", join))?
            .map_err(EngineError::from)
    }
}

/// Start the worker that closes the store of an engine dropped without
/// `shutdown`, waiting for its blocking tasks first. Reserved at open,
/// so a drop never needs a new thread; an OS that refuses it fails the
/// open as `Unavailable`.
fn start_cleanup_worker() -> Result<std::sync::mpsc::Sender<Cleanup>, EngineError> {
    let (cleanup, handed) = std::sync::mpsc::channel::<Cleanup>();
    std::thread::Builder::new()
        .name(CLOSE_THREAD_NAME.to_owned())
        .spawn(move || {
            // A closed channel means the engine shut down normally.
            if let Ok((resources, blocking, leases, windows)) = handed.recv() {
                blocking.close_and_wait();
                windows.release_selections();
                leases.close();
                let _ = close_resources(resources);
            }
        })
        .map_err(|e| EngineError::unavailable(format!("cannot start the cleanup worker: {e}")))?;
    Ok(cleanup)
}

/// Close the store through its last handle. Only the engine's
/// shutdown, after every blocking task ended, calls this.
fn close_resources(resources: Arc<Resources>) -> Result<(), sb_resources::StoreError> {
    match Arc::try_unwrap(resources) {
        Ok(resources) => resources.close(),
        Err(_) => Err(sb_resources::StoreError::internal(
            "a store handle outlived every blocking task",
        )),
    }
}

impl Drop for Engine {
    /// An engine dropped without `shutdown` (a cancelled future, a
    /// panic) hands its store to the cleanup worker reserved at open,
    /// which waits for the reads and closes it: closing joins the writer
    /// thread, which mustn't block an async caller, and dropping needs
    /// no new thread. A process exiting first is an unclean end, which
    /// the next open's `quick_check` covers (spec/03).
    fn drop(&mut self) {
        self.windows.shut();
        self.accounts.stop();
        self.index.stop();
        self.received.stop();
        self.maintenance.stop();
        let Some(resources) = self.resources.take() else {
            return;
        };
        let _ = self.cleanup.send((
            resources,
            Arc::clone(&self.blocking),
            self.leases.clone(),
            Arc::clone(&self.windows),
        ));
    }
}

impl std::fmt::Debug for Engine {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Engine")
    }
}

/// A blocking task failed to run to completion: it was cancelled or
/// panicked, which the engine treats as an internal failure.
pub(crate) fn join_failed(what: &str, join: JoinError) -> EngineError {
    let why = if join.is_panic() {
        "panicked"
    } else {
        "was cancelled"
    };
    EngineError::internal(format!("the task to {what} {why}: {join}"))
}

mod restore;
pub use restore::{PreparedRestore, RestoreError, Restored};

#[cfg(test)]
mod tests;
