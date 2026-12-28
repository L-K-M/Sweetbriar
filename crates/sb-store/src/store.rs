//! `open`: opens or creates a store exactly as spec/03 requires — the
//! location check, the ownership lease, the on-disk layout, a
//! read-only look at an existing database, the one connection
//! constructor with set-and-read-back settings, the pinned-version
//! check, then the migrations and the
//! `app_version_last_opened` record (spec/02) — and refuses anything
//! else.

use std::io;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use rusqlite::config::DbConfig;
use rusqlite::ffi::ErrorCode;
use rusqlite::types::Value;
use rusqlite::{Connection, OpenFlags};
use sb_types::fs::{FileKind, Fs, Lease, Location, LockError};
use sb_types::random::Random;
use sb_types::time::{Clock, Timestamp};

use crate::StoreError;
use crate::StorePaths;
use crate::import_reports::ImportReports;
use crate::objects::FileObjectStore;
use crate::readers::{ReadStop, Readers, Scoped};
use crate::schema::{
    MIGRATIONS, Migration, check_existing, check_existing_read_only, read_user_version, require_ok,
    run_migrations,
};
use crate::source_snapshots::ImportSourceSnapshots;
use crate::writer::{
    AppearanceObserver, ListObserver, SearchObserver, WriteFuture, WritePriority, Writer,
};

/// The SQLite build spec/01's crate table pins (rusqlite 0.41.1 →
/// libsqlite3-sys 0.39.1 → SQLite 3.54.1); `open` refuses any other.
pub(crate) const PINNED_SQLITE: PinnedSqlite = PinnedSqlite {
    version: "3.54.1",
    version_number: 3_054_001,
    source_id: "2026-10-16 14:45:20 555e07ef33f69a0957d24d8e555b702464a131d6f1607f4c3c1e4551e8e6ca76",
};

/// Acceptable-release bounds (spec/03), as `version_number()`
/// integers: the floor CI enforces, and the withdrawn 3.52.0.
const SQLITE_VERSION_FLOOR: i32 = 3_051_003; // 3.51.3
const SQLITE_VERSION_WITHDRAWN: i32 = 3_052_000; // 3.52.0

/// The SQLite file header's length. SQLite takes a shorter non-empty
/// file for an empty database and overwrites it (its Unix VFS reports
/// a 1-byte file as empty), so `open` refuses one first.
const SQLITE_HEADER_LEN: u64 = 100;

// Keep activation's inspection/publication hot set across interleaved maintenance.
const PREPARED_STATEMENT_CACHE_CAPACITY: usize = 64;

/// The SQLite build this release pins; `open` verifies the linked
/// library against it (`version_number()`, `sqlite_version()` and
/// `sqlite_source_id()`).
pub(crate) struct PinnedSqlite {
    version: &'static str,
    version_number: i32,
    source_id: &'static str,
}

/// The `store_meta` key of the clean-shutdown marker (spec/03
/// "Integrity"): present only between a clean shutdown and the next
/// open.
pub(crate) const CLEAN_SHUTDOWN_KEY: &str = "clean_shutdown_at";

/// An open store: the reader pool, the writer, the object store and
/// the ownership lease (spec/01 "Store threads", spec/03).
///
/// Field order is load-bearing: fields drop in declaration order, so
/// the readers close first, the writer is the last connection to
/// close — SQLite then checkpoints and removes the WAL (M0.4 lifted
/// `NO_CKPT_ON_CLOSE` for the writer) — and the lease releases last,
/// after SQLite is done with the files. `objects` and `backups` share the
/// writer and must drop before `activation`: the last writer Arc drains
/// queued jobs, which still need a live activation owner.
pub struct Store {
    readers: Readers,
    pub(crate) writer: Arc<Writer>,
    pub(crate) objects: Arc<FileObjectStore>,
    pub(crate) backups: crate::backups::Backups,
    pub(crate) activation: crate::activation::inputs::Owner,
    source_snapshots: ImportSourceSnapshots,
    import_reports: ImportReports,
    validation_scratch: crate::validation_scratch::ScratchOwner,
    /// The integrity latch the store's own file work asks first
    /// (spec/03 "Integrity"), shared with `objects` and `backups`.
    pub(crate) latch: Arc<crate::integrity::RootLatch>,
    lease: Box<dyn Lease>,
    /// The clock [`Store::close`] stamps the clean-shutdown marker
    /// with, held from the seams the store opened with.
    pub(crate) clock: Arc<dyn Clock>,
    /// The seams the store opened with; a restore reopens through them.
    pub(crate) seams: Seams,
    /// The resolved layout the store opened.
    pub(crate) paths: StorePaths,
}

/// The steps of [`Store::swap_restore`] a test may observe.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum SwapPhase {
    /// Every check passed with the store still open.
    Checked,
    /// Every connection closed; the lock still held.
    Closed,
    /// Both renames flushed and the marker removed.
    Committed,
}

/// Why [`Store::swap_restore`] did not hand back a restored store.
pub enum SwapRestoreError {
    /// A check before the store closed refused the swap. Nothing moved:
    /// the open store and the qualified stage come back as they were.
    Refused {
        cause: StoreError,
        store: Box<Store>,
        stage: Box<crate::QualifiedStage>,
    },
    /// The store had closed and isn't handed back. Either the swap
    /// stopped before its renames finished, and the next open removes or
    /// finishes it from the marker, or it committed and only the reopen
    /// failed, and the next open finds the restored store (spec/03
    /// "Restore"). Reopening resolves both; the reopened store's
    /// incarnation says which.
    Failed(StoreError),
}

impl std::fmt::Display for SwapRestoreError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Refused { cause, .. } => write!(f, "the restore swap was refused: {cause}"),
            Self::Failed(cause) => write!(f, "the restore swap failed: {cause}"),
        }
    }
}

impl std::error::Error for SwapRestoreError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Refused { cause, .. } | Self::Failed(cause) => Some(cause),
        }
    }
}

impl std::fmt::Debug for SwapRestoreError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Refused { cause, .. } => f.debug_struct("Refused").field("cause", cause).finish(),
            Self::Failed(cause) => f.debug_tuple("Failed").field(cause).finish(),
        }
    }
}

impl Store {
    /// Lease disposable workspace for bounded import validation.
    pub fn import_validation_scratch(&self) -> Result<crate::ValidationScratch<'_>, StoreError> {
        self.latch.refuse("lease import validation scratch")?;
        self.validation_scratch.lease()
    }
    /// The store's object store (spec/03): publishing objects through
    /// it lands them under this store's `objects/`.
    pub fn objects(&self) -> &FileObjectStore {
        &self.objects
    }

    /// One bounded GC pass. It prunes expired command receipts
    /// (spec/02), then works over the object store (spec/03 "Garbage
    /// collection"): pin first-sight orphans on the `gc_grace` clock,
    /// clear clocks a reference re-covers, and remove expired orphans
    /// through one serialized writer task each. Blocking (it awaits
    /// the writer), so never call it on the writer thread.
    pub fn collect_garbage(&self, grace: Duration) -> Result<crate::gc::GcReport, StoreError> {
        crate::gc::collect_garbage(self, grace, &std::sync::atomic::AtomicBool::new(false))
    }

    /// [`Store::collect_garbage`], stopping between its steps once `stop`
    /// is raised: the report says so, and what the pass already did
    /// stands (a grace pin, a removal). Blocking, like it.
    pub fn collect_garbage_with(
        &self,
        grace: Duration,
        stop: &std::sync::atomic::AtomicBool,
    ) -> Result<crate::gc::GcReport, StoreError> {
        crate::gc::collect_garbage(self, grace, stop)
    }

    /// Whether the store owes a backup generation (spec/03 "Backup
    /// generations": one every hour while there were changes): a write
    /// changed the archive's data since the newest complete
    /// generation's snapshot, or there is no complete generation. The
    /// store's own bookkeeping (backups, GC, close) never counts.
    ///
    /// One is owed too while an interrupted generation waits for its
    /// cleanup, which only the next generation does: a stopped copy on
    /// an archive nothing changes would otherwise freeze GC for good.
    /// A generation this process is still copying is not interrupted.
    pub fn backup_due(&self) -> Result<bool, StoreError> {
        // Asked before the read takes its snapshot. A generation that
        // starts in between is then taken for interrupted. That answer
        // is wrong for as long as its copy runs, and the backup it
        // starts meanwhile finds the operation held (`Conflict`). The
        // other order would be wrong every time a generation completes
        // in between, and each time start one nothing owed.
        let copying = self.backups.generation_running();
        self.read(|tx| {
            Ok(crate::changes::backup_due(tx)? || (!copying && crate::backups::cleanup_owed(tx)?))
        })
    }

    /// The weekly live sample (spec/03 "Reads and verification"): the
    /// hash buckets due since the last finished week, each read through
    /// the verifying reader, with acquisitions marked `missing`,
    /// `quarantined` or `published` again as the bytes show. Stops
    /// between objects and read chunks once `stop` is raised, keeping
    /// what it recorded; the unfinished bucket waits for the next run.
    /// Blocking (file I/O and the writer); never on the writer thread.
    pub fn verify_sample(
        &self,
        stop: &std::sync::atomic::AtomicBool,
    ) -> Result<crate::SampleReport, StoreError> {
        crate::verification::verify_sample(self, stop)
    }

    /// The recorded backup generations for `list_backups` (spec/07),
    /// newest first: every complete and in-progress one, and the
    /// failed ones started since the newest complete one, at most
    /// [`crate::FAILED_GENERATIONS_LISTED`]. The rows as stored: no
    /// generation's directory is opened.
    pub fn backup_generations(&self) -> Result<Vec<crate::BackupGeneration>, StoreError> {
        self.read(|tx| crate::backups::generations(tx))
    }

    /// The one recorded generation `generation_id` names, whatever its
    /// state and however old; `None` when no row has that id. The row
    /// as stored, like the listing's.
    pub fn backup_generation(
        &self,
        generation_id: &str,
    ) -> Result<Option<crate::BackupGeneration>, StoreError> {
        self.read(|tx| crate::backups::generation(tx, generation_id))
    }

    /// Whether the weekly verification (spec/03 "Reads and
    /// verification") has work now: a sample bucket not yet read, or a
    /// generation not yet checked this UTC week.
    pub fn verification_due(&self) -> Result<bool, StoreError> {
        Ok(crate::verification::sample_due(self)? || !self.generations_to_verify()?.is_empty())
    }

    /// The complete generations whose weekly check (spec/03 "Backup
    /// generations") hasn't run this UTC week, never-checked first,
    /// then the longest unchecked.
    pub fn generations_to_verify(&self) -> Result<Vec<String>, StoreError> {
        let week_start = week_start(self.clock.now().as_millis());
        self.read(|tx| {
            let what = "list the generations to check";
            let mut statement = tx
                .prepare(
                    "SELECT generation_id FROM backup_generations
                     WHERE state = 'complete' AND (verified_at IS NULL OR verified_at < ?1)
                     ORDER BY verified_at IS NOT NULL, verified_at, started_at, generation_id",
                )
                .map_err(|e| crate::schema::classify(e, what))?;
            let ids = statement
                .query_map([week_start], |row| row.get::<_, String>(0))
                .map_err(|e| crate::schema::classify(e, what))?
                .collect::<Result<Vec<_>, _>>()
                .map_err(|e| crate::schema::classify(e, what))?;
            Ok(ids)
        })
    }

    /// Check one retained generation in place: its manifest against the
    /// recorded digest, its database and every object copy against the
    /// manifest, the verdict recorded on its row. Holds the backup
    /// operation while it reads; stops between files and read chunks
    /// once `stop` is raised, recording nothing. Blocking; never on the
    /// writer thread.
    pub fn verify_generation(
        &self,
        generation: &str,
        stop: &std::sync::atomic::AtomicBool,
    ) -> Result<crate::GenerationCheck, StoreError> {
        self.backups.check_generation(generation, stop)
    }

    /// Record `job`'s run as started now (spec/03 "Scheduled
    /// maintenance"), replacing its previous run's end; its last
    /// success stays. Bookkeeping: it never makes a backup due.
    /// Blocking (it awaits the writer).
    pub fn start_maintenance(&self, job: crate::MaintenanceJob) -> Result<Timestamp, StoreError> {
        self.refuse_writer_thread()?;
        let at = self.clock.now();
        crate::maintenance::start(&self.writer, job, at)?;
        Ok(at)
    }

    /// Record the end of `job`'s run in flight, now, with an optional
    /// detail cut to [`crate::MAINTENANCE_DETAIL_MAX`] bytes; a
    /// complete run also becomes its last success. Without a run in
    /// flight it's `Conflict`. Bookkeeping, like the start. Blocking.
    /// The detail is stored evidence: never a secret (spec/10).
    pub fn finish_maintenance(
        &self,
        job: crate::MaintenanceJob,
        outcome: crate::MaintenanceOutcome,
        detail: Option<&str>,
    ) -> Result<(), StoreError> {
        self.refuse_writer_thread()?;
        crate::maintenance::finish(&self.writer, job, outcome, detail, self.clock.now())
    }

    /// A maintenance record awaits the writer, which can't await its own
    /// queue: on the writer thread it would park forever.
    fn refuse_writer_thread(&self) -> Result<(), StoreError> {
        if self.writer.is_writer_thread() {
            return Err(StoreError::internal(
                "the writer thread cannot record maintenance through its own queue",
            ));
        }
        Ok(())
    }

    /// Every maintenance job's latest run, in [`crate::MaintenanceJob`]
    /// order; a job that never ran has none.
    pub fn maintenance_runs(&self) -> Result<Vec<crate::MaintenanceRun>, StoreError> {
        self.read(|tx| crate::maintenance::runs(tx))
    }

    /// The full integrity check (spec/03 "Integrity"): `PRAGMA
    /// integrity_check` on a connection of its own, stopping between
    /// batches of the pragma's steps once `stop` is raised (the latch
    /// still waits for the writer's running job). A finding latches
    /// the store read-only, now and at every later open of this data
    /// root, and copies the database files to `recovery/`; see
    /// [`crate::IntegrityFinding`]. A restore swap moves the latch
    /// aside with the damaged root (spec/03 "Integrity"). Blocking,
    /// and it can take minutes on a large archive; never on the writer
    /// thread. On a store already latched it's `Corrupt`.
    pub fn check_integrity(
        &self,
        stop: &std::sync::atomic::AtomicBool,
    ) -> Result<crate::IntegrityCheck, StoreError> {
        crate::integrity::check(self, stop)
    }

    /// The integrity finding this store is read-only after, if any
    /// (spec/03 "Integrity"). The store's own file work is refused
    /// `Corrupt` naming it from the moment this shows; the writer
    /// refuses once the file work in flight has ended.
    pub fn integrity_latch(&self) -> Option<crate::IntegrityLatch> {
        self.latch.get()
    }

    /// Install the one observer of this store latching, replacing any
    /// earlier one. It is told once: at once, on this thread, when a
    /// finding is already recorded (a store that opened latched
    /// included, and one whose latch still waits for file work in
    /// flight); else on the integrity check's thread as the store
    /// latches, once its file work has stopped and before the writer
    /// latches and the latch file and the copy are written. It must
    /// only signal (raise flags, wake waiters), never block, join or
    /// write.
    pub fn observe_integrity_latch(&self, observer: Arc<dyn Fn() + Send + Sync>) {
        self.latch.observe(observer);
    }

    /// Steps 1–3 of spec/03 "Backup generations": the `in_progress`
    /// row whose commit freezes GC, a consistent `state.sqlite`
    /// snapshot in the generation's directory — the copy never holds
    /// the writer — and a `backup_in_progress` pin on every object the
    /// snapshot references. Blocking (it awaits the writer and file
    /// I/O); never call it on the writer thread. First recovers interrupted
    /// generations and applies retention. The object copy, `manifest.json`
    /// and completion are the procedure's later steps.
    pub fn backup_snapshot(
        &self,
        destination: crate::backups::BackupDestination,
    ) -> Result<crate::backups::BackupSnapshot, StoreError> {
        if self.writer.is_writer_thread() {
            return Err(StoreError::internal(
                "the writer thread cannot back up through its own queue",
            ));
        }
        self.backups.snapshot(destination)
    }

    /// [`Store::backup_snapshot`] as a command under `idempotency_key`
    /// (spec/07 `start_backup`): the key's receipt,
    /// `{"generation_id":...}`, commits in the transaction that inserts
    /// the generation's `in_progress` row. A key that started a
    /// generation before answers that receipt and does nothing else,
    /// while that generation is still being copied too; a key spent on
    /// another command is `Conflict`. A latched store refuses before
    /// it looks at the key. A failure after the row commits
    /// leaves the receipt naming a generation the next one's recovery
    /// marks `failed`. Blocking, like the snapshot.
    pub fn start_backup(
        &self,
        destination: crate::backups::BackupDestination,
        idempotency_key: &str,
    ) -> Result<crate::backups::StartedBackup, StoreError> {
        if self.writer.is_writer_thread() {
            return Err(StoreError::internal(
                "the writer thread cannot back up through its own queue",
            ));
        }
        self.backups.start(destination, idempotency_key)
    }

    /// Publish a pinned snapshot as a verified, durable backup generation.
    /// Blocking; never call on the writer thread. A failure leaves the
    /// generation in progress for interrupted-generation recovery. Once
    /// complete, retention runs before returning and preserves this generation
    /// for the receipt. Its error is reported even though the new generation
    /// may already be complete. A retained clone's
    /// [`BackupSnapshot::completion_committed`](crate::BackupSnapshot::completion_committed)
    /// distinguishes that outcome without another store read. Later
    /// retention applies the usual policy.
    pub fn complete_backup(
        &self,
        snapshot: crate::backups::BackupSnapshot,
    ) -> Result<crate::backups::BackupReceipt, StoreError> {
        self.complete_backup_with(snapshot, &std::sync::atomic::AtomicBool::new(false))
    }

    /// [`Store::complete_backup`], stopping at the next object once
    /// `cancelled` is raised: `Unavailable`, with the generation left
    /// `in_progress` for the next generation's recovery to mark
    /// `failed` and remove (spec/03). Blocking, like it.
    pub fn complete_backup_with(
        &self,
        snapshot: crate::backups::BackupSnapshot,
        cancelled: &std::sync::atomic::AtomicBool,
    ) -> Result<crate::backups::BackupReceipt, StoreError> {
        if self.writer.is_writer_thread() {
            return Err(StoreError::internal(
                "the writer thread cannot back up through its own queue",
            ));
        }
        self.backups.complete(snapshot, cancelled)
    }

    /// Inspect a private copy authenticated against a verified manifest.
    /// The supplied digest and length must come from that manifest. A same-UID
    /// process holding a writable descriptor can still change the image.
    pub fn inspect_backup_image(
        &self,
        generation: &Path,
        sha256: [u8; 32],
        bytes: u64,
        cancelled: &std::sync::atomic::AtomicBool,
        progress: impl FnMut(u64) -> std::ops::ControlFlow<()>,
    ) -> Result<crate::BackupImageInspection, StoreError> {
        self.backups
            .inspect_image(generation, sha256, bytes, cancelled, progress)
    }

    /// Verify a recorded complete generation at the time of this call.
    /// An absent generation, database, manifest or object is `NotFound`; an
    /// unfinished/failed generation is `Conflict`, not store damage.
    /// Malformed manifests and incomplete metadata on a complete row
    /// are `Corrupt`; filesystem failures retain their native I/O kind.
    /// A same-UID process can still mutate it; this is not an immutable
    /// restore handoff. Restore staging must verify the bytes it copies again.
    pub fn verify_recorded_backup(
        &self,
        generation: &str,
        cancelled: &std::sync::atomic::AtomicBool,
    ) -> Result<crate::BackupImageInspection, StoreError> {
        self.backups.verify_recorded(generation, cancelled)
    }

    /// Verify an external generation for a point-in-time restore handoff.
    /// Staging must verify the actual bytes it copies again. `None` means cancelled.
    pub fn verify_external_backup(
        &self,
        parent: &Path,
        generation: &str,
        cancelled: &std::sync::atomic::AtomicBool,
    ) -> Result<Option<crate::VerifiedExternalBackup>, StoreError> {
        self.backups.verify_external(parent, generation, cancelled)
    }

    /// Copy a verified external generation into an exclusive sibling of
    /// this store's data root. The supplied locator is reopened through a
    /// confined capability and must name the retained generation identity;
    /// every copied byte is reverified against the exact selected manifest.
    /// The returned [`crate::PreparedRestoreStage`] is unqualified: b2 must
    /// inspect and quarantine the staged database, recheck the binding, and
    /// only then expose a stage that may be swapped. Any failure returns
    /// `Err` and leaves the live store and source unchanged.
    pub fn stage_restore(
        &self,
        selection: crate::VerifiedExternalBackup,
        source_location: &Path,
        metadata: crate::RestoreMetadata,
        cancelled: &std::sync::atomic::AtomicBool,
    ) -> Result<crate::PreparedRestoreStage, StoreError> {
        self.backups
            .stage_restore(selection, source_location, metadata, cancelled)
    }

    /// Qualify a prepared stage (spec/03 "Restore" step 3): rebind it,
    /// re-authenticate its evidence, quarantine and flush it, and rebind
    /// again. Blocking; never on the writer thread. The stage it returns
    /// certifies a point in time; only [`Store::swap_restore`] uses it.
    pub fn qualify_restore(
        &self,
        prepared: crate::PreparedRestoreStage,
        cancelled: &Arc<std::sync::atomic::AtomicBool>,
    ) -> Result<crate::QualifiedStage, StoreError> {
        self.backups.qualify_restore(prepared, cancelled)
    }

    /// Swap a qualified stage in as this store (spec/03 "Restore" step
    /// 4) and reopen it, keeping the store lock throughout so no other
    /// process can open it meanwhile. The caller has quiesced everything
    /// using the store (plan M1.8g). While the store is still open every
    /// binding and the image are checked again; a refusal hands both
    /// back unchanged. Then the store closes, the marker is written, the
    /// old root is renamed to its preserved name and the stage into
    /// place, each rename flushed, and the restored store opens with
    /// every account paused. Nothing is deleted. Blocking.
    pub fn swap_restore(
        self,
        stage: crate::QualifiedStage,
        cancelled: &std::sync::atomic::AtomicBool,
    ) -> Result<Store, SwapRestoreError> {
        self.swap_restore_with(stage, cancelled, |_| {})
    }

    /// [`Store::swap_restore`], reporting each step it finished so a
    /// test can look at the lock and the disk between them.
    pub(crate) fn swap_restore_with(
        self,
        stage: crate::QualifiedStage,
        cancelled: &std::sync::atomic::AtomicBool,
        mut on_phase: impl FnMut(SwapPhase),
    ) -> Result<Store, SwapRestoreError> {
        // Every check before the store closes is a refusal.
        let ready = self
            .backups
            .ready_to_swap(&stage, cancelled)
            .and_then(|pending| Ok((pending, StorePaths::new(stage.data_root())?)));
        let (pending, paths) = match ready {
            Ok(ready) => ready,
            Err(cause) => {
                return Err(SwapRestoreError::Refused {
                    cause,
                    store: Box::new(self),
                    stage: Box::new(stage),
                });
            }
        };
        on_phase(SwapPhase::Checked);
        let Self {
            readers,
            writer,
            activation,
            objects,
            source_snapshots,
            import_reports,
            validation_scratch,
            backups,
            latch: _,
            lease,
            clock,
            seams,
            paths: _,
        } = self;
        // Close as `close` does, but keep the lease: no connection may
        // stay open on a root that is about to be renamed (spec/03).
        let marker = record_clean_shutdown(&writer, clock.as_ref());
        let readers_closed = readers.close();
        let writer_closed = writer.close();
        drop(activation);
        drop(objects);
        drop(source_snapshots);
        drop(import_reports);
        drop(validation_scratch);
        marker
            .and(readers_closed)
            .and(writer_closed)
            .map_err(SwapRestoreError::Failed)?;
        on_phase(SwapPhase::Closed);
        // The stage keeps a directory and a plain file descriptor through
        // the renames, never a SQLite connection: descriptors follow the
        // moved inodes. It is dropped before SQLite opens the restored
        // database, because closing any descriptor on a file drops the
        // process's POSIX locks on it.
        crate::backups::swap::commit_swap(
            seams.fs(),
            &paths,
            stage.path(),
            stage.preserved_root(),
            &pending,
        )
        .map_err(SwapRestoreError::Failed)?;
        on_phase(SwapPhase::Committed);
        // The stage's handles and the operation lease end with the swap.
        drop(stage);
        drop(backups);
        open_under_lease(
            &paths,
            &seams,
            lease,
            WRITER_PRAGMAS,
            READER_PRAGMAS,
            &PINNED_SQLITE,
            MIGRATIONS,
        )
        .map_err(SwapRestoreError::Failed)
    }

    /// What `idempotency_key` already answers for a restore (spec/07
    /// `start_restore`): the receipt [`Store::record_restore`] wrote in
    /// this store, `None` for a key that is unspent here, `Conflict`
    /// for one spent on another command. A restore asks before it
    /// stops or moves anything. A read, so a latched store answers.
    pub fn restore_receipt(
        &self,
        idempotency_key: &str,
    ) -> Result<Option<crate::Receipt>, StoreError> {
        self.read(|tx| crate::receipts::replay(tx, idempotency_key, crate::START_RESTORE))
    }

    /// Record that the restore under `idempotency_key` put this store
    /// in place from the generation `generation_id`: the receipt
    /// `{"generation_id":...}`. It is written here, in the restored
    /// store, because the swap can't carry it: the stage's bytes are
    /// fixed when it qualifies. A key already recorded for a restore
    /// answers its stored receipt, and one spent on another command is
    /// `Conflict`. Bookkeeping about the store, so it makes no
    /// generation due. Blocking; never on the writer thread.
    pub fn record_restore(
        &self,
        idempotency_key: &str,
        generation_id: &str,
    ) -> Result<crate::Receipt, StoreError> {
        if self.writer.is_writer_thread() {
            return Err(StoreError::internal(
                "the writer thread cannot record a restore through its own queue",
            ));
        }
        let (key, generation_id) = (idempotency_key.to_owned(), generation_id.to_owned());
        let now = self.clock.now();
        await_write(self.writer.upkeep(WritePriority::User, move |tx| {
            crate::receipts::run_once(tx, &key, crate::START_RESTORE, now, |_| {
                Ok(crate::receipts::encode_generation_receipt(&generation_id))
            })
        }))
    }

    /// Visit verified external generations with bounded memory. Identified
    /// invalid or incomplete source candidates are skipped. Other failures,
    /// including errors without source provenance, propagate.
    /// The visitor can stop early. Cancellation also returns `Break`.
    pub fn discover_external_backups(
        &self,
        parent: &Path,
        cancelled: &std::sync::atomic::AtomicBool,
        visitor: impl FnMut(crate::VerifiedExternalBackup) -> std::ops::ControlFlow<()>,
    ) -> Result<std::ops::ControlFlow<()>, StoreError> {
        self.backups.discover_external(parent, cancelled, visitor)
    }

    /// Stream a full capture through bounded writer turns. Blocking;
    /// finish explicitly and release read transactions before writing.
    pub fn export_chunk_writer(
        &self,
        job: &crate::exports::ExportJob,
    ) -> Result<crate::exports::ExportChunkWriter<'_>, StoreError> {
        crate::exports::ExportChunkWriter::new(&self.writer, self.clock.as_ref(), job)
    }

    /// Freeze all supported scopes before any file output. Blocking; progress
    /// runs outside transactions and Break leaves no output-ready scope.
    pub fn capture_export(
        &self,
        id: &str,
        request: &crate::exports::ExportCaptureRequest,
        progress: impl FnMut(u64) -> std::ops::ControlFlow<()>,
    ) -> Result<crate::Scoped<crate::exports::ExportJob>, StoreError> {
        if self.writer.is_writer_thread() {
            return Err(StoreError::internal(
                "the writer thread cannot capture through its own queue",
            ));
        }
        crate::exports::capture_export_in(self, id, request, self.clock.as_ref(), progress)
    }

    /// Capture stable import input before inventory or a referencing
    /// transaction. Blocking file I/O; progress may cancel the copy.
    /// Async callers must use a blocking thread for the full source copy.
    pub fn capture_import_source(
        &self,
        source: &Path,
        progress: impl FnMut(u64) -> std::ops::ControlFlow<()>,
    ) -> Result<crate::ImportSourceCapture, StoreError> {
        self.latch.refuse("copy an import source")?;
        self.source_snapshots.capture(source, progress)
    }

    /// Verify the whole private copy before allowing offset-based reads.
    /// This never reopens the original source path.
    /// Async callers must use a blocking thread for the full hash check.
    pub fn open_import_source(
        &self,
        snapshot: &crate::ImportSourceSnapshot,
    ) -> Result<Box<dyn sb_types::fs::ReadFile>, StoreError> {
        self.source_snapshots.open(snapshot)
    }

    /// Verify and reopen a private copy, checking cancellation during hashing.
    pub fn open_import_source_cancellable(
        &self,
        snapshot: &crate::ImportSourceSnapshot,
        progress: impl FnMut(u64) -> std::ops::ControlFlow<()>,
    ) -> Result<crate::Scoped<Box<dyn sb_types::fs::ReadFile>>, StoreError> {
        self.source_snapshots.open_cancellable(snapshot, progress)
    }

    /// Terminal-job cleanup (spec/03): remove these private copies and
    /// flush `recovery/`. Missing copies count as removed. Blocking.
    pub fn remove_import_sources(
        &self,
        snapshots: &[crate::ImportSourceSnapshot],
    ) -> Result<(), StoreError> {
        self.latch.refuse("remove import source copies")?;
        self.source_snapshots.remove(snapshots)
    }

    /// Durably replace `job`'s report in `recovery/` (spec/03, 09).
    /// Blocking.
    pub fn write_import_report(&self, job: &str, report: &[u8]) -> Result<(), StoreError> {
        // Reports live inside the root: a latch waits through the
        // final rename and directory flush, not just the entry check.
        let _step = self.latch.step("write an import report")?;
        self.import_reports.write(job, report)
    }

    /// Whether `job`'s report exists: a finished job's cleanup is done.
    pub fn import_report_exists(&self, job: &str) -> Result<bool, StoreError> {
        self.import_reports.exists(job)
    }

    /// `job`'s report as last written, or `None` while there is none;
    /// one over `max_bytes` is `Corrupt`.
    pub fn read_import_report(
        &self,
        job: &str,
        max_bytes: u64,
    ) -> Result<Option<String>, StoreError> {
        self.import_reports.read(job, max_bytes)
    }

    /// Where `job`'s report lives, for the user to open.
    pub fn import_report_path(&self, job: &str) -> Result<PathBuf, StoreError> {
        self.import_reports.path(job)
    }

    /// Submit one write to the writer (spec/03 "Write discipline"):
    /// see [`Writer::submit`]. The returned future resolves when the
    /// writer's transaction commits or rolls back.
    pub fn write<T, F>(&self, priority: WritePriority, closure: F) -> WriteFuture<T>
    where
        T: Send + 'static,
        F: FnOnce(&rusqlite::Transaction) -> Result<T, StoreError> + Send + 'static,
    {
        self.writer.submit(priority, closure)
    }

    /// Whether the caller runs on the writer thread, where blocking
    /// calls like [`await_write`] would self-deadlock.
    pub fn is_writer_thread(&self) -> bool {
        self.writer.is_writer_thread()
    }

    // Own activation changes do not schedule another corpus pass.
    pub(crate) fn write_activation<T, F>(&self, closure: F) -> WriteFuture<T>
    where
        T: Send + 'static,
        F: FnOnce(&rusqlite::Transaction) -> Result<T, StoreError> + Send + 'static,
    {
        self.writer.submit_activation(closure)
    }

    /// Hear of each list generation after the transaction that made it
    /// commits (spec/07 "Subscriptions"). The observer runs on the
    /// writer thread and must return at once.
    pub fn observe_list_generation(&self, observer: ListObserver) {
        self.writer.observe_list_generation(observer);
    }

    /// Hear committed Search generations before their write future resolves.
    /// Runs on the writer thread; return immediately and never panic.
    pub fn observe_search_generation(&self, observer: SearchObserver) {
        self.writer.observe_search_generation(observer);
    }

    /// Observe committed appearance revisions before write futures resolve.
    /// Runs on the writer thread; return immediately and never panic.
    pub fn observe_appearance_generation(&self, observer: AppearanceObserver) {
        self.writer.observe_appearance_generation(observer);
    }

    /// Hear committed maintenance-input changes before the write resolves.
    /// Runs on the writer thread; return immediately and never panic.
    pub fn observe_maintenance_inputs(&self, observer: Arc<dyn Fn() + Send + Sync>) {
        self.writer.observe_maintenance_inputs(observer);
    }

    /// Hear committed Search index work before the write resolves. Runs on
    /// the writer thread; return immediately and never panic.
    pub fn observe_index_inputs(&self, observer: Arc<dyn Fn() + Send + Sync>) {
        self.writer.observe_index_inputs(observer);
    }

    /// Run one read through the reader pool (spec/03): a short
    /// transaction on a free read-only connection, waiting for one
    /// when all are busy.
    pub fn read<T>(
        &self,
        f: impl FnOnce(&rusqlite::Transaction) -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        self.readers.read(f)
    }

    /// Interrupt this read when `stop` is raised, including before its first
    /// row. Return `Scoped::Stopped`, never partial data; preserve other typed
    /// errors and clear the handler before returning the reader (spec/03).
    pub fn read_scoped<T>(
        &self,
        stop: &ReadStop,
        f: impl FnOnce(&rusqlite::Transaction) -> Result<T, StoreError>,
    ) -> Result<Scoped<T>, StoreError> {
        self.readers.read_scoped(stop, f)
    }

    /// Close the store (spec/03 "Integrity"): record the
    /// clean-shutdown marker as the writer's last write, then close
    /// the readers, join the writer (closing the last connection,
    /// which checkpoints and removes the WAL), then release the lease.
    /// The lock file itself is kept, never deleted (spec/03).
    ///
    /// Dropping a `Store` without `close` records nothing — an unclean
    /// end, which the next open answers with `PRAGMA quick_check`.
    pub fn close(self) -> Result<(), StoreError> {
        let Self {
            readers,
            writer,
            activation,
            objects,
            source_snapshots,
            import_reports,
            validation_scratch,
            backups,
            latch: _,
            lease,
            clock,
            seams: _,
            paths: _,
        } = self;
        // The marker goes in at the lowest priority, so anything
        // already queued commits first and the marker truly is the
        // last write; callers stop submitting before closing.
        let marker = record_clean_shutdown(&writer, clock.as_ref());
        let readers_closed = readers.close();
        let writer_closed = writer.close();
        drop(activation);
        drop(objects);
        drop(backups);
        drop(source_snapshots);
        drop(import_reports);
        drop(validation_scratch);
        drop(lease);
        marker.and(readers_closed).and(writer_closed)
    }
}

/// The store is shared as `Arc<Store>` by many tasks (spec/01); prove
/// it carries across threads. Never called — the body only needs to
/// typecheck.
#[allow(dead_code)]
fn assert_store_is_send_and_sync() {
    fn check<T: Send + Sync>() {}
    check::<Store>();
    check::<ReadOnlyStore>();
}

/// The connection and lease aren't printable; the type name is all a
/// test needs.
impl std::fmt::Debug for Store {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Store")
    }
}

/// The seams `open` runs against (spec/01 rule 5): the filesystem,
/// the clock and the randomness, injected by the caller (`sb-resources`
/// builds the real ones from `sb-platform`; tests inject fixed ones).
pub struct Seams {
    fs: Arc<dyn Fs>,
    clock: Arc<dyn Clock>,
    random: Arc<dyn Random>,
}

impl Seams {
    pub fn new(fs: Arc<dyn Fs>, clock: Arc<dyn Clock>, random: Arc<dyn Random>) -> Self {
        Self { fs, clock, random }
    }

    pub(crate) fn fs(&self) -> &dyn Fs {
        self.fs.as_ref()
    }

    /// The filesystem seam by handle, for owners that outlive this
    /// borrow (the object store holds one).
    pub(crate) fn fs_arc(&self) -> &Arc<dyn Fs> {
        &self.fs
    }

    pub(crate) fn clock(&self) -> &dyn Clock {
        self.clock.as_ref()
    }

    pub(crate) fn random(&self) -> &dyn Random {
        self.random.as_ref()
    }

    /// The randomness seam by handle, as `fs_arc`.
    pub(crate) fn random_arc(&self) -> &Arc<dyn Random> {
        &self.random
    }

    /// The clock seam by handle, as `fs_arc`: the store stamps the
    /// clean-shutdown marker with the clock it opened with.
    pub(crate) fn clock_arc(&self) -> &Arc<dyn Clock> {
        &self.clock
    }
}

impl std::fmt::Debug for Seams {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Seams")
    }
}

/// Open or create the store at `paths` (spec/03, then spec/02
/// "Migrations"): location check, lease, layout, the read-only look
/// at an existing database, the one connection constructor, version
/// check, migrations, `app_version_last_opened` — in this order.
pub fn open(paths: &StorePaths, seams: &Seams) -> Result<Store, StoreError> {
    open_with(
        paths,
        seams,
        WRITER_PRAGMAS,
        READER_PRAGMAS,
        &PINNED_SQLITE,
        MIGRATIONS,
    )
}

/// `open` with the settings tables, pinned version and migration list
/// as parameters, so tests can simulate a pragma or version mismatch,
/// or add a failing migration.
#[allow(clippy::too_many_arguments)]
pub(crate) fn open_with(
    paths: &StorePaths,
    seams: &Seams,
    writer_pragmas: &[PragmaSpec],
    reader_pragmas: &[PragmaSpec],
    pinned: &PinnedSqlite,
    migrations: &[Migration],
) -> Result<Store, StoreError> {
    let fs = seams.fs();
    let paths = &resolve_root(fs, paths)?;
    check_location(fs, paths.data_root())?;
    create_missing_ancestors(fs, paths)?;
    let lease = take_lease(fs, paths.lock_file())?;
    open_under_lease(
        paths,
        seams,
        lease,
        writer_pragmas,
        reader_pragmas,
        pinned,
        migrations,
    )
}

/// Everything `open_with` does once the lease is held, for the restore
/// swap to reopen under the lease it never released. `paths` are
/// resolved.
pub(crate) fn open_under_lease(
    paths: &StorePaths,
    seams: &Seams,
    lease: Box<dyn Lease>,
    writer_pragmas: &[PragmaSpec],
    reader_pragmas: &[PragmaSpec],
    pinned: &PinnedSqlite,
    migrations: &[Migration],
) -> Result<Store, StoreError> {
    let fs = seams.fs();
    // From here on an early return drops `lease`, releasing the lock.
    // An interrupted restore swap is resolved before anything looks at
    // (or would create) the data root (spec/03 "Restore").
    crate::restore_pending::recover(fs, paths)?;
    // A store an integrity finding latched (spec/03 "Integrity") opens
    // read-only: nothing below writes to its files, not even the
    // layout, the startup records or the scratch cleanups.
    let latch = crate::integrity::read_latch(fs, paths)?;
    if let Some(latch) = &latch {
        check_layout(fs, paths)?;
        // A latched database is evidence, never recreated; an empty
        // one has nothing to read.
        let present = fs
            .metadata(paths.state_db())
            .map_err(fs_err("stat", paths))?
            .is_some_and(|md| !md.is_empty());
        if !present {
            return Err(StoreError::corrupt(format!(
                "the store is read-only after an integrity finding and its database is missing or empty: {}",
                latch.detail
            )));
        }
    } else {
        ensure_layout(fs, paths)?;
    }
    examine_existing(fs, paths, pinned, migrations)?;
    if latch.is_none() {
        crate::validation_scratch::ScratchOwner::cleanup(fs, paths.objects_tmp())?;
    }
    // A latched store's writer connection is read-only too: the latch
    // refuses every write before it reaches the connection, and SQLite
    // refuses one that somehow did.
    let access = match &latch {
        Some(_) => Access::ReadOnly,
        None => Access::ReadWrite,
    };
    let mut conn = open_connection(paths.state_db(), access, writer_pragmas)?;
    check_sqlite_version(&conn, pinned)?;
    if let Some(latch) = &latch {
        // Migrating writes; a latched store at an older version can't
        // be read by this app's queries either.
        if !crate::schema::is_current(&conn, migrations)? {
            return Err(StoreError::corrupt(format!(
                "the store is read-only after an integrity finding and needs migrating: {}",
                latch.detail
            )));
        }
    } else {
        startup_quick_check(&conn)?;
        run_migrations(&mut conn, seams, migrations)?;
        // Finish startup writes before the writer's asynchronous idle checkpoint.
        crate::objects::expire_reservations(&mut conn, seams.clock().now())?;
        let schema_version = read_user_version(&conn)?;
        if schema_version >= 23 {
            crate::backups::recover_scratch(&conn, fs, paths.recovery(), schema_version >= 24)?;
        }
    }
    // The readers first, from the same constructor (spec/03): if one
    // fails, the writer connection still doesn't checkpoint on close.
    let readers = Readers::open(paths.state_db(), reader_pragmas)?;
    let activation = crate::activation::inputs::Owner::install(&conn)?;
    // The writer thread owns the connection from here (spec/01), and
    // lets it checkpoint once it runs (spec/03), unless latched.
    let writer = Arc::new(match &latch {
        Some(latch) => Writer::new_latched(conn, &latch.detail)?,
        None => Writer::new(conn)?,
    });
    // A latch whose copy never got published makes it now.
    let latch = Arc::new(crate::integrity::RootLatch::new(
        latch
            .as_ref()
            .map(|latch| crate::integrity::ensure_copy(fs, paths, latch)),
    ));
    // The layout exists: the object store can publish into it. Built
    // only now, so every publication reserves through the writer and
    // no earlier open step could publish unreserved (spec/03).
    let objects = Arc::new(FileObjectStore::new(
        Arc::clone(seams.fs_arc()),
        Arc::clone(seams.random_arc()),
        paths.objects().to_path_buf(),
        paths.recovery().to_path_buf(),
        Arc::clone(&writer),
        Arc::clone(seams.clock_arc()),
        Arc::clone(&latch),
    ));
    // The backup coordinator snapshots through its own connection, so
    // the copy never holds the writer (spec/03 "Backup generations").
    let backups = crate::backups::Backups::new(
        Arc::clone(seams.fs_arc()),
        Arc::clone(seams.random_arc()),
        Arc::clone(seams.clock_arc()),
        Arc::clone(&writer),
        paths.state_db().to_path_buf(),
        paths.backups().to_path_buf(),
        Arc::clone(&objects),
    );
    Ok(Store {
        readers,
        writer,
        activation,
        objects,
        source_snapshots: ImportSourceSnapshots::new(
            Arc::clone(seams.fs_arc()),
            Arc::clone(seams.random_arc()),
            paths.recovery().to_path_buf(),
        ),
        import_reports: ImportReports::new(
            Arc::clone(seams.fs_arc()),
            Arc::clone(seams.random_arc()),
            paths.recovery().to_path_buf(),
        ),
        validation_scratch: crate::validation_scratch::ScratchOwner::new(
            Arc::clone(seams.fs_arc()),
            Arc::clone(seams.random_arc()),
            paths.objects_tmp(),
        ),
        backups,
        latch,
        lease,
        clock: Arc::clone(seams.clock_arc()),
        seams: Seams::new(
            Arc::clone(seams.fs_arc()),
            Arc::clone(seams.clock_arc()),
            Arc::clone(seams.random_arc()),
        ),
        paths: paths.clone(),
    })
}

/// The startup `quick_check` (spec/03 "Integrity"): an existing store
/// (`user_version` ≥ 1 before migrating) that lacks the clean-shutdown
/// marker didn't end cleanly, so check it before the migrations touch
/// anything; a finding is `Corrupt`. A new store has no previous
/// session and skips the check. Runs on the writer connection, after
/// the SQLite version check and before the migrations.
fn startup_quick_check(conn: &Connection) -> Result<(), StoreError> {
    if read_user_version(conn)? < 1 || has_clean_shutdown_marker(conn)? {
        return Ok(());
    }
    require_ok(conn, "PRAGMA quick_check", "the startup quick_check")
}

/// Whether `store_meta` holds the clean-shutdown marker. Open reaches
/// this only after [`examine_existing`] accepted the store, so
/// `store_meta` exists with the identity keys.
fn has_clean_shutdown_marker(conn: &Connection) -> Result<bool, StoreError> {
    let present: i64 = conn
        .query_row(
            "SELECT count(*) FROM store_meta WHERE key = ?1",
            [CLEAN_SHUTDOWN_KEY],
            |row| row.get(0),
        )
        .map_err(|e| crate::schema::classify(e, "read the clean-shutdown marker"))?;
    Ok(present > 0)
}

/// Record the clean-shutdown marker (spec/03 "Integrity") as the
/// writer's last write: the clock's milliseconds since the epoch in
/// decimal. A failure is reported by the caller after the rest of the
/// close ran — the next open's `quick_check` is the safety net.
fn record_clean_shutdown(writer: &Writer, clock: &dyn Clock) -> Result<(), StoreError> {
    // A store latched by an integrity finding writes nothing, this
    // marker included: its next open is latched and checks nothing.
    if writer.latched().is_some() {
        return Ok(());
    }
    let at = clock.now();
    let future = writer.upkeep(WritePriority::Index, move |tx| {
        tx.execute(
            "INSERT INTO store_meta (key, value) VALUES (?1, ?2)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            rusqlite::params![CLEAN_SHUTDOWN_KEY, at.as_millis().to_string()],
        )
        .map_err(|e| crate::schema::classify(e, "record the clean-shutdown marker"))?;
        Ok(())
    });
    await_write(future)
}

/// Drive one [`WriteFuture`] to completion on the calling thread: a
/// thread-park waker, as in tests, since `close` is synchronous and
/// the future works under any executor (a wake from the writer thread
/// unparks this one; a park before the wake keeps its permit). A
/// publication waits on its reservation commit the same way.
/// Blocking; refuse it on the writer thread first (see
/// [`Store::is_writer_thread`]), or the write queues behind itself.
pub fn await_write<T>(future: WriteFuture<T>) -> Result<T, StoreError> {
    use std::task::{Context, Poll, Wake, Waker};

    /// Wakes by unparking the blocked closing thread.
    struct ThreadParker(std::thread::Thread);

    impl Wake for ThreadParker {
        fn wake(self: Arc<Self>) {
            self.0.unpark();
        }
    }

    let waker = Waker::from(Arc::new(ThreadParker(std::thread::current())));
    let mut cx = Context::from_waker(&waker);
    let mut future = std::pin::pin!(future);
    loop {
        match future.as_mut().poll(&mut cx) {
            Poll::Ready(output) => return output,
            Poll::Pending => std::thread::park(),
        }
    }
}

/// A store opened for reading only (spec/02 "Migrations", plan M0.6):
/// an existing store — newer or current — under the lease, served by
/// the reader pool. No writer, no migrations: `state.sqlite` and its
/// WAL keep their bytes. Like any WAL reader, SQLite may create its
/// shared-memory index (`-shm`) and an empty WAL.
pub struct ReadOnlyStore {
    readers: Readers,
    lease: Box<dyn Lease>,
}

impl ReadOnlyStore {
    /// Run one read through the reader pool, as [`Store::read`].
    pub fn read<T>(
        &self,
        f: impl FnOnce(&rusqlite::Transaction) -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        self.readers.read(f)
    }

    /// Close the readers — none of them checkpoints, by construction —
    /// then release the lease. Nothing reaches `state.sqlite` or the
    /// WAL.
    pub fn close(self) -> Result<(), StoreError> {
        let Self { readers, lease } = self;
        let closed = readers.close();
        drop(lease);
        closed
    }
}

/// The connection and lease aren't printable; the type name is all a
/// test needs.
impl std::fmt::Debug for ReadOnlyStore {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("ReadOnlyStore")
    }
}

/// Open an existing store for reading only (spec/02 "Migrations"): a
/// store newer than this app opens here — the writable open refuses
/// it with `NewerStore` — and a current one passes the usual checks;
/// version 0 or foreign is `Corrupt`. The layout must already exist
/// (`NotFound` otherwise) and is never created; `state.sqlite` is
/// examined read-only and left byte-for-byte unchanged, WAL frames a
/// crash left included.
pub fn open_read_only(paths: &StorePaths, seams: &Seams) -> Result<ReadOnlyStore, StoreError> {
    open_read_only_with(paths, seams, READER_PRAGMAS, &PINNED_SQLITE, MIGRATIONS)
}

/// `open_read_only` with the settings table, pinned version and
/// migration list as parameters, so tests can vary them as for
/// [`open_with`].
pub(crate) fn open_read_only_with(
    paths: &StorePaths,
    seams: &Seams,
    reader_pragmas: &[PragmaSpec],
    pinned: &PinnedSqlite,
    migrations: &[Migration],
) -> Result<ReadOnlyStore, StoreError> {
    let fs = seams.fs();
    // A pending restore swap needs a writable open to resolve it, even
    // when its first rename already moved the data root away. The
    // marker sits beside the resolved root, as the lock does; resolving
    // creates nothing.
    let refuse_pending = |paths: &StorePaths| match resolve_root(fs, paths) {
        Ok(resolved) if crate::restore_pending::is_pending(fs, &resolved)? => Err(
            StoreError::unavailable("a restore swap is pending; a writable open finishes it"),
        ),
        _ => Ok(()),
    };
    refuse_pending(paths)?;
    // No creation, not even the lock file: an absent store (or an
    // absent parent) is `NotFound` before anything is touched. A swap
    // that started since the check above may have moved the root
    // away: that is still a pending swap, not an absent store.
    if let Err(absent) = require_existing(fs, paths) {
        refuse_pending(paths)?;
        return Err(absent);
    }
    let paths = &resolve_root(fs, paths)?;
    check_location(fs, paths.data_root())?;
    let lease = take_lease(fs, paths.lock_file())?;
    // Again under the lease, which a swap holds throughout.
    refuse_pending(paths)?;
    // Again under the lease: it may have changed meanwhile.
    require_existing(fs, paths)?;
    examine_read_only(fs, paths, pinned, migrations)?;
    let readers = Readers::open(paths.state_db(), reader_pragmas)?;
    Ok(ReadOnlyStore { readers, lease })
}

/// The store's identity (spec/03): the data root with symlinks
/// resolved through the seam, so every spelling of one store derives
/// one lock (`alias -> store` locks `store.lock`). A root that doesn't
/// exist yet resolves through its parent, which must exist.
fn resolve_root(fs: &dyn Fs, paths: &StorePaths) -> Result<StorePaths, StoreError> {
    // Walk up to the nearest level that exists; the levels above it
    // that don't are appended as spelled.
    let mut existing = paths.data_root();
    let mut missing = Vec::new();
    while fs
        .metadata(existing)
        .map_err(fs_err("stat", paths))?
        .is_none()
    {
        let (Some(name), Some(parent)) = (existing.file_name(), existing.parent()) else {
            return Err(StoreError::unavailable(format!(
                "no level of {} exists",
                paths.data_root().display()
            )));
        };
        missing.push(name);
        existing = parent;
    }
    let mut resolved = fs
        .canonicalize(existing)
        .map_err(fs_err("resolve", paths))?;
    for name in missing.iter().rev() {
        resolved.push(name);
    }
    StorePaths::new(resolved)
}

/// A writable open's data root may sit under directories that don't
/// exist yet, such as a fresh system's `~/.local/share` (spec/03):
/// create each missing ancestor, flushing it into its parent, so the
/// lock file and the root have somewhere to live. Run after the
/// location check and before the lease; an absent ancestor means no
/// other process can hold the lock beside the root.
fn create_missing_ancestors(fs: &dyn Fs, paths: &StorePaths) -> Result<(), StoreError> {
    let mut missing = Vec::new();
    let mut dir = paths
        .data_root()
        .parent()
        .expect("StorePaths guarantees a final name");
    while fs.metadata(dir).map_err(fs_err("stat", paths))?.is_none() {
        missing.push(dir);
        dir = dir.parent().expect("the filesystem root exists");
    }
    for dir in missing.into_iter().rev() {
        match fs.create_dir(dir) {
            Ok(()) => {}
            // Another process got there first: fine, it's a directory.
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {}
            Err(e) => return Err(fs_err("create", paths)(e)),
        }
        let parent = dir.parent().expect("a created level has a parent");
        fs.sync_dir(parent).map_err(fs_err("flush", paths))?;
    }
    Ok(())
}

/// Step 1 (spec/03): the data root lives on a local filesystem. Not
/// `Local` is refused with an explanation; nothing is created.
fn check_location(fs: &dyn Fs, data_root: &Path) -> Result<(), StoreError> {
    match fs.location(data_root).map_err(|e| {
        StoreError::unavailable(format!("cannot classify {}: {e}", data_root.display()))
    })? {
        Location::Local => Ok(()),
        Location::Synced { service } => Err(StoreError::unavailable(format!(
            "the data root is inside {service}, a synced folder; choose a directory on a local filesystem"
        ))),
        Location::Network { filesystem } => Err(StoreError::unavailable(format!(
            "the data root is on a network filesystem ({filesystem}); choose a local directory"
        ))),
    }
}

/// Step 2 (spec/03): one process owns the store, holding
/// `<data root>.lock` for its lifetime. `Held` is `Locked`; nothing
/// else is created.
fn take_lease(fs: &dyn Fs, lock_file: &Path) -> Result<Box<dyn Lease>, StoreError> {
    fs.lock_exclusive(lock_file).map_err(|e| match e {
        LockError::Held => StoreError::Locked,
        // e.g. the data root's parent is missing and the sibling lock
        // file cannot be created.
        LockError::Io(e) => {
            StoreError::unavailable(format!("cannot take {}: {e}", lock_file.display()))
        }
    })
}

/// Step 3 (spec/03 "On-disk layout").
fn ensure_layout(fs: &dyn Fs, paths: &StorePaths) -> Result<(), StoreError> {
    match fs.metadata(paths.state_db()).map_err(fs_err("stat", paths)) {
        Ok(None) => create_layout(fs, paths),
        // Empty is fine: SQLite creates the database in it (a creation
        // interrupted right after SQLite made the file).
        Ok(Some(md))
            if md.kind() == FileKind::File && !md.is_empty() && md.len() < SQLITE_HEADER_LEN =>
        {
            Err(StoreError::corrupt(format!(
                "{} is {} bytes, shorter than a SQLite header",
                paths.state_db().display(),
                md.len()
            )))
        }
        Ok(Some(md)) if md.kind() == FileKind::File => check_layout(fs, paths),
        // A state.sqlite that isn't a file can never open as a database.
        Ok(Some(_)) => Err(StoreError::corrupt(format!(
            "{} is not a file",
            paths.state_db().display()
        ))),
        Err(e) => Err(e),
    }
}

/// With `state.sqlite` present, every layout directory must exist as a
/// directory; a missing one is `Corrupt` and is not recreated — that
/// would hide data loss.
fn check_layout(fs: &dyn Fs, paths: &StorePaths) -> Result<(), StoreError> {
    for dir in paths.layout_dirs() {
        match fs.metadata(dir).map_err(fs_err("stat", paths))? {
            Some(md) if md.kind() == FileKind::Directory => {}
            _ => {
                return Err(StoreError::corrupt(format!(
                    "{} is missing or not a directory",
                    dir.display()
                )));
            }
        }
    }
    Ok(())
}

/// Without `state.sqlite`, the data root must be absent, empty, or
/// hold only layout directories and no files (an interrupted
/// creation); anything else is `Unavailable`. Then the missing
/// directories are made in spec order, each is flushed, then the data
/// root and its parent — all before `state.sqlite` exists.
pub(crate) fn create_layout(fs: &dyn Fs, paths: &StorePaths) -> Result<(), StoreError> {
    let root = paths.data_root();
    match fs.metadata(root).map_err(fs_err("stat", paths))? {
        None => fs.create_dir(root).map_err(fs_err("create", paths))?,
        Some(md) if md.kind() == FileKind::Directory => check_partial_layout(fs, paths)?,
        Some(_) => {
            return Err(StoreError::unavailable(format!(
                "{} exists and is not a directory",
                root.display()
            )));
        }
    }

    // The missing layout directories in spec order, then the flushes:
    // each layout directory, the data root, its parent.
    for dir in paths.layout_dirs() {
        if fs.metadata(dir).map_err(fs_err("stat", paths))?.is_none() {
            fs.create_dir(dir).map_err(fs_err("create", paths))?;
        }
    }
    for dir in paths.layout_dirs() {
        fs.sync_dir(dir).map_err(fs_err("flush", paths))?;
    }
    fs.sync_dir(root).map_err(fs_err("flush", paths))?;
    flush_root_chain(fs, paths)
}

/// Flush the data root's entry into its parent, and every ancestor's
/// into its own, up to the filesystem root. Any of them may have been
/// created for this store, by this open or an earlier one whose flush
/// failed (spec/03: each created ancestor flushed into its parent), and
/// existing alone doesn't prove a directory entry durable. A store is
/// created once, so the extra flushes cost nothing that matters.
fn flush_root_chain(fs: &dyn Fs, paths: &StorePaths) -> Result<(), StoreError> {
    let mut level = paths.data_root().parent();
    while let Some(dir) = level {
        fs.sync_dir(dir).map_err(fs_err("flush", paths))?;
        level = dir.parent();
    }
    Ok(())
}

/// The data root may hold only the layout directories themselves —
/// nothing else, and no files. Anything else is a root the store
/// didn't create: refuse rather than take it over.
fn check_partial_layout(fs: &dyn Fs, paths: &StorePaths) -> Result<(), StoreError> {
    let allowed: Vec<PathBuf> = paths
        .layout_dirs()
        .iter()
        .map(|d| d.to_path_buf())
        .collect();
    let mut pending = vec![paths.data_root().to_path_buf()];
    while let Some(dir) = pending.pop() {
        for entry in fs.read_dir(&dir).map_err(fs_err("list", paths))? {
            let layout_dir = allowed.contains(&entry)
                && matches!(
                    fs.metadata(&entry).map_err(fs_err("stat", paths))?,
                    Some(md) if md.kind() == FileKind::Directory
                );
            if !layout_dir {
                return Err(StoreError::unavailable(format!(
                    "{} is not part of the store layout; refusing the data root",
                    entry.display()
                )));
            }
            pending.push(entry);
        }
    }
    Ok(())
}

/// How the one connection constructor opens `state.sqlite` (spec/03
/// "Connections"): the writer read-write, every reader and the
/// examination before it read-only, so nothing but the writer can
/// write or checkpoint.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Access {
    /// The store's one writer connection.
    ReadWrite,
    /// A reader: opened with `SQLITE_OPEN_READ_ONLY`, so SQLite
    /// itself refuses any write through it.
    ReadOnly,
}

/// Step 4 (spec/03 "SQLite configuration"): the one connection
/// constructor. Open `state.sqlite`, apply each setting and read it
/// back; a `state.sqlite` SQLite can't read as a database is `Corrupt`
/// and stays byte-for-byte untouched. An existing database reaches it
/// only after [`examine_existing`] accepted it.
pub(crate) fn open_connection(
    state_db: &Path,
    access: Access,
    pragmas: &[PragmaSpec],
) -> Result<Connection, StoreError> {
    let flags = match access {
        Access::ReadWrite => {
            OpenFlags::SQLITE_OPEN_READ_WRITE
                | OpenFlags::SQLITE_OPEN_CREATE
                | OpenFlags::SQLITE_OPEN_NO_MUTEX
        }
        Access::ReadOnly => OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    };
    open_connection_with_flags(state_db, flags, pragmas)
}

/// SQLite's own open of `state.sqlite`, through the default VFS. A test
/// that armed a power supply over the store's root opens through the
/// power-loss VFS instead (spec/11 "Power loss").
fn open_raw(state_db: &Path, flags: OpenFlags) -> rusqlite::Result<Connection> {
    #[cfg(test)]
    if let Some(vfs) = crate::power_vfs::name_for(state_db) {
        return Connection::open_with_flags_and_vfs(state_db, flags, vfs);
    }
    Connection::open_with_flags(state_db, flags)
}

/// The same connection settings, with caller-selected SQLite open flags.
/// The verifier ledger also refuses links at SQLite's own open, rather
/// than relying on a path check before the connection is created.
pub(crate) fn open_connection_with_flags(
    state_db: &Path,
    flags: OpenFlags,
    pragmas: &[PragmaSpec],
) -> Result<Connection, StoreError> {
    let conn = open_raw(state_db, flags).map_err(sqlite_err)?;
    conn.set_prepared_statement_cache_capacity(PREPARED_STATEMENT_CACHE_CAPACITY);
    // Closing doesn't checkpoint until the caller lifts this (`open_with`
    // on success): a failed open leaves the file as its steps left it,
    // with WAL frames a crash left behind still in the WAL (spec/02).
    conn.set_db_config(DbConfig::SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, true)
        .map_err(sqlite_err)?;
    for spec in pragmas {
        // The table's `set` values are constants, so interpolating the
        // pragma line is safe.
        conn.execute_batch(&format!("PRAGMA {} = {}", spec.name, spec.set))
            .map_err(|e| setting_err(spec.name, e))?;
        let got: Value = conn
            .pragma_query_value(None, spec.name, |row| row.get(0))
            .map_err(|e| setting_err(spec.name, e))?;
        if !spec.expect.matches(&got) {
            return Err(StoreError::unavailable(format!(
                "PRAGMA {} reads back {got:?}; expected {:?}",
                spec.name, spec.expect
            )));
        }
    }
    // DQS off via sqlite3_db_config, both flags, read back with
    // db_config.
    for config in [
        DbConfig::SQLITE_DBCONFIG_DQS_DML,
        DbConfig::SQLITE_DBCONFIG_DQS_DDL,
    ] {
        conn.set_db_config(config, false).map_err(sqlite_err)?;
        if conn.db_config(config).map_err(sqlite_err)? {
            return Err(StoreError::unavailable(format!(
                "{config:?} reads back enabled; expected disabled"
            )));
        }
    }
    Ok(conn)
}

/// The read-only open's look at the layout (plan M0.6): create
/// nothing. A missing data root or `state.sqlite` is `NotFound`; one
/// that exists answers to the writable open's rules — short or
/// non-file databases and missing layout directories are `Corrupt`.
fn require_existing(fs: &dyn Fs, paths: &StorePaths) -> Result<(), StoreError> {
    match fs
        .metadata(paths.data_root())
        .map_err(fs_err("stat", paths))?
    {
        Some(md) if md.kind() == FileKind::Directory => {}
        _ => {
            return Err(StoreError::not_found(format!(
                "the data root {} does not exist",
                paths.data_root().display()
            )));
        }
    }
    match fs
        .metadata(paths.state_db())
        .map_err(fs_err("stat", paths))?
    {
        None => Err(StoreError::not_found(format!(
            "{} does not exist",
            paths.state_db().display()
        ))),
        Some(md)
            if md.kind() == FileKind::File && !md.is_empty() && md.len() < SQLITE_HEADER_LEN =>
        {
            Err(StoreError::corrupt(format!(
                "{} is {} bytes, shorter than a SQLite header",
                paths.state_db().display(),
                md.len()
            )))
        }
        // An empty file is left to the examination: SQLite reads it as
        // an empty database, which no store lives in, and reports that.
        Some(md) if md.kind() == FileKind::File => check_layout(fs, paths),
        Some(_) => Err(StoreError::corrupt(format!(
            "{} is not a file",
            paths.state_db().display()
        ))),
    }
}

/// Before the writer touches an existing `state.sqlite`, judge it
/// through a read-only connection (spec/02 "Migrations", spec/03): the
/// SQLite build first, as spec/02 orders it, then not WAL, a newer
/// store, or not a Sweetbriar store is refused untouched. A read-write
/// connection would write even if it only read: closing it checkpoints
/// WAL frames a crash left behind into the file. A read-only one never
/// does.
fn examine_existing(
    fs: &dyn Fs,
    paths: &StorePaths,
    pinned: &PinnedSqlite,
    migrations: &[Migration],
) -> Result<(), StoreError> {
    let existing = fs
        .metadata(paths.state_db())
        .map_err(fs_err("stat", paths))?
        .is_some_and(|md| !md.is_empty());
    if !existing {
        return Ok(());
    }

    let conn = verdict_connection(paths.state_db())?;
    check_sqlite_version(&conn, pinned)?;
    refuse_other_journal_modes(&conn)?;
    check_existing(&conn, migrations)
}

/// The read-only open's examination of an existing `state.sqlite`
/// (spec/02 "Migrations", plan M0.6): as [`examine_existing`], except
/// a newer `user_version` is accepted (a newer app may have changed
/// `store_meta`'s shape). Still read-only, still WAL-only, still
/// version-checked against the pin — so nothing is written either way.
fn examine_read_only(
    fs: &dyn Fs,
    paths: &StorePaths,
    pinned: &PinnedSqlite,
    migrations: &[Migration],
) -> Result<(), StoreError> {
    let existing = fs
        .metadata(paths.state_db())
        .map_err(fs_err("stat", paths))?
        .is_some_and(|md| !md.is_empty());
    if !existing {
        // `require_existing` allowed an empty file through; SQLite
        // reads it as an empty database, which no store lives in.
        return Err(StoreError::corrupt(format!(
            "{} is empty; not an existing store",
            paths.state_db().display()
        )));
    }

    let conn = verdict_connection(paths.state_db())?;
    check_sqlite_version(&conn, pinned)?;
    refuse_other_journal_modes(&conn)?;
    check_existing_read_only(&conn, migrations)
}

/// The connection the examinations judge through: read-only, so it
/// never writes or checkpoints, and not trusting the schema of a file
/// that may not be ours, so no schema-defined function runs.
fn verdict_connection(state_db: &Path) -> Result<Connection, StoreError> {
    let conn = open_raw(
        state_db,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .map_err(sqlite_err)?;
    conn.execute_batch("PRAGMA trusted_schema = OFF")
        .map_err(sqlite_err)?;
    Ok(conn)
}

/// `journal_mode=WAL` persists in the file, so the constructor sets it
/// only on a new, empty database (spec/03). An existing database in
/// another mode isn't a Sweetbriar store, and switching it would
/// rewrite it: refuse it, as `Corrupt`.
fn refuse_other_journal_modes(conn: &Connection) -> Result<(), StoreError> {
    let mode: String = conn
        .query_row("PRAGMA journal_mode", [], |row| row.get(0))
        .map_err(sqlite_err)?;
    if mode.eq_ignore_ascii_case("wal") {
        return Ok(());
    }
    Err(StoreError::corrupt(format!(
        "state.sqlite uses journal mode {mode}; a Sweetbriar store is always WAL, so this isn't one"
    )))
}

/// Step 5 (spec/03): `sqlite_version()` and `sqlite_source_id()` equal
/// the pinned constants, else `Internal`. The release bounds (floor,
/// withdrawn) get their own message so a mis-linked build names the
/// right reason.
pub(crate) fn check_sqlite_version(
    conn: &Connection,
    pinned: &PinnedSqlite,
) -> Result<(), StoreError> {
    let version: String = conn
        .query_row("SELECT sqlite_version()", [], |r| r.get(0))
        .map_err(sqlite_err)?;
    let source_id: String = conn
        .query_row("SELECT sqlite_source_id()", [], |r| r.get(0))
        .map_err(sqlite_err)?;
    let number = rusqlite::version_number();
    if number < SQLITE_VERSION_FLOOR {
        return Err(StoreError::internal(format!(
            "linked SQLite {version} is below the supported floor 3.51.3"
        )));
    }
    if number == SQLITE_VERSION_WITHDRAWN {
        return Err(StoreError::internal(
            "linked SQLite 3.52.0 was withdrawn; rebuild with the pinned rusqlite".to_owned(),
        ));
    }
    if number == pinned.version_number && version == pinned.version && source_id == pinned.source_id
    {
        return Ok(());
    }
    Err(StoreError::internal(format!(
        "linked SQLite is {version} ({source_id}, #{number}); this build pins {} ({}, #{})",
        pinned.version, pinned.source_id, pinned.version_number
    )))
}

/// An unreadable database or a link explicitly refused by the open is
/// `Corrupt` (untouched); every other SQLite failure is `Unavailable`.
fn sqlite_err(e: rusqlite::Error) -> StoreError {
    match e {
        rusqlite::Error::SqliteFailure(ref err, _)
            if err.extended_code == rusqlite::ffi::SQLITE_CANTOPEN_SYMLINK =>
        {
            StoreError::corrupt(format!("SQLite refused a symbolic link: {e}"))
        }
        rusqlite::Error::SqliteFailure(ref err, _)
            if matches!(
                err.code,
                ErrorCode::NotADatabase | ErrorCode::DatabaseCorrupt
            ) =>
        {
            StoreError::corrupt(format!("state.sqlite is not a readable database: {e}"))
        }
        _ => StoreError::unavailable(format!("cannot open state.sqlite: {e}")),
    }
}

/// `sqlite_err` with the setting's name attached; `Corrupt` stays
/// `Corrupt`.
fn setting_err(name: &'static str, e: rusqlite::Error) -> StoreError {
    if matches!(
        e,
        rusqlite::Error::SqliteFailure(ref err, _)
            if matches!(err.code, ErrorCode::NotADatabase | ErrorCode::DatabaseCorrupt)
    ) {
        sqlite_err(e)
    } else {
        StoreError::unavailable(format!("PRAGMA {name}: {e}"))
    }
}

/// A filesystem failure while preparing the store is environmental:
/// `Unavailable`, naming the operation and the path.
fn fs_err<'a>(
    op: &'static str,
    paths: &'a StorePaths,
) -> impl FnOnce(io::Error) -> StoreError + 'a {
    move |e| {
        StoreError::unavailable(format!(
            "cannot {op} under {}: {e}",
            paths.data_root().display()
        ))
    }
}

/// One row of the connection-settings table (spec/03): `PRAGMA <name>
/// = <set>`, and the value it must read back as.
#[derive(Debug, Clone)]
pub(crate) struct PragmaSpec {
    name: &'static str,
    set: &'static str,
    expect: Expect,
}

/// A pragma's expected read-back value; read-back types differ
/// (`wal` is text, `synchronous` an integer).
#[derive(Debug, Clone)]
pub(crate) enum Expect {
    Int(i64),
    Text(&'static str),
}

impl Expect {
    fn matches(&self, got: &Value) -> bool {
        match (self, got) {
            (Self::Int(want), Value::Integer(got)) => *want == *got,
            (Self::Text(want), Value::Text(got)) => *want == got,
            _ => false,
        }
    }
}

/// The writer connection's settings in spec order (spec/03). macOS
/// adds its two fullfsync rows — the only `cfg(target_os)` in this
/// crate.
pub(crate) const WRITER_PRAGMAS: &[PragmaSpec] = &[
    PragmaSpec {
        name: "journal_mode",
        set: "WAL",
        expect: Expect::Text("wal"),
    },
    PragmaSpec {
        name: "synchronous",
        set: "FULL",
        expect: Expect::Int(2),
    },
    PragmaSpec {
        name: "foreign_keys",
        set: "ON",
        expect: Expect::Int(1),
    },
    PragmaSpec {
        name: "busy_timeout",
        set: "5000",
        expect: Expect::Int(5000),
    },
    PragmaSpec {
        name: "trusted_schema",
        set: "OFF",
        expect: Expect::Int(0),
    },
    PragmaSpec {
        name: "wal_autocheckpoint",
        set: "1000",
        expect: Expect::Int(1000),
    },
    #[cfg(target_os = "macos")]
    PragmaSpec {
        name: "fullfsync",
        set: "ON",
        expect: Expect::Int(1),
    },
    #[cfg(target_os = "macos")]
    PragmaSpec {
        name: "checkpoint_fullfsync",
        set: "ON",
        expect: Expect::Int(1),
    },
];

/// The reader connections' settings (spec/03 "Connections"): the
/// writer's rows, except readers never checkpoint on their own
/// (`wal_autocheckpoint = 0`; only the writer checkpoints), plus
/// `query_only`, so a read can't write even by accident, and a 64 MiB
/// page cache (`cache_size` in negative KiB). SQLite's 2 MB default
/// made nearly every row lookup of a 100k Search first page an OS
/// read (M1.6r4c); the cache fills only as reads touch pages, up to
/// 256 MiB over the pool's four readers. The
/// constructor sets and reads back each one; `NO_CKPT_ON_CLOSE`
/// stays on for readers, so closing one never checkpoints either.
pub(crate) const READER_PRAGMAS: &[PragmaSpec] = &[
    PragmaSpec {
        name: "journal_mode",
        set: "WAL",
        expect: Expect::Text("wal"),
    },
    PragmaSpec {
        name: "synchronous",
        set: "FULL",
        expect: Expect::Int(2),
    },
    PragmaSpec {
        name: "foreign_keys",
        set: "ON",
        expect: Expect::Int(1),
    },
    PragmaSpec {
        name: "busy_timeout",
        set: "5000",
        expect: Expect::Int(5000),
    },
    PragmaSpec {
        name: "trusted_schema",
        set: "OFF",
        expect: Expect::Int(0),
    },
    PragmaSpec {
        name: "wal_autocheckpoint",
        set: "0",
        expect: Expect::Int(0),
    },
    PragmaSpec {
        name: "query_only",
        set: "ON",
        expect: Expect::Int(1),
    },
    PragmaSpec {
        name: "cache_size",
        set: "-65536",
        expect: Expect::Int(-65536),
    },
    #[cfg(target_os = "macos")]
    PragmaSpec {
        name: "fullfsync",
        set: "ON",
        expect: Expect::Int(1),
    },
    #[cfg(target_os = "macos")]
    PragmaSpec {
        name: "checkpoint_fullfsync",
        set: "ON",
        expect: Expect::Int(1),
    },
];

#[cfg(test)]
mod tests;

/// The start of the UTC week (Monday 00:00) holding `millis`, as
/// retention buckets weeks.
fn week_start(millis: i64) -> i64 {
    const DAY: i64 = 24 * 60 * 60 * 1000;
    let day = millis.div_euclid(DAY);
    // 1970-01-01 was a Thursday; Monday is three days earlier.
    (day - (day + 3).rem_euclid(7)) * DAY
}
