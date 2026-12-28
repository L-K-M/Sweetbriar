# 06 — Search

Rests on research [05-search](../research/05-search.md) and D7 in
[debate/04-resolution](../research/debate/04-resolution.md). The engine
is **SQLite FTS5**. Tantivy may replace it only by passing the bars
registered in the resolution.

## Extraction

- **Inputs:** a background index job extracts searchable text from each
  acquisition's parsed MIME tree, **independently of how the reader
  renders it**.
- **Fields extracted:**

  | Field | Contents |
  |---|---|
  | `subject` | decoded root Subject header |
  | `from` | address and display name |
  | `to_text` | decoded root To mailboxes: display names and addresses |
  | `cc_text` | decoded root Cc mailboxes: display names and addresses |
  | `body_authored` | text outside positively detected quotes and signatures |
  | `body_quoted` | quoted text |
  | `body_signature` | signature |
  | `attachment_names` | decoded MIME attachment filenames, in part order |
  | `attachment_text` | later; PDF via PDFKit on macOS |

- **When quote detection is unsure,** the text goes into `body_authored`.
  Nothing extractable is dropped.
- **Sources:** the `text/plain` part when present, and text extracted
  from HTML parts by stripping markup (`html5ever`). If both exist, both
  are indexed, deduplicated by normalized paragraph.
- **Limits:**
  - at most 1,000,000 UTF-8 bytes per message and 64,000 per attachment
    name list (decimal units);
  - parsing runs with depth and size caps (10-security).
  - A message hitting a cap is marked `partial` in coverage.
- **Versioning:** the `extractor_version` is stored. A version bump
  re-queues every document.

### Extraction v1 details (M1.6a)

- `from` maps to `from_text`; flatten all root From mailboxes, including
  groups, with names and addresses separated by newlines. These fields
  come from the acquisition, not the display snippet or the sanitized
  reader. Missing fields are empty, not extraction failures.
- Traverse inline plain and HTML body candidates in MIME part order,
  including both alternatives; exclude attachment bodies and nested
  `message/rfc822` contents. Attachment names include attached messages,
  but no file contents. `attachment_text` has no pilot column or predicate.
- Decode transfer encodings and charsets with the MIME parser's limits
  (10); decode format=flowed before partitioning plain text. For HTML,
  `html5ever` emits text nodes with block boundaries; script/style contents
  are omitted, entities decoded and no URLs fetched. Parse with scripting
  disabled so `noscript` fallback markup contributes text, not raw tags.
  No reader cache is read.
- Bound HTML tree building independently of the MIME byte limits. Feed at
  most 1,024 UTF-8 bytes at a time. Stop between chunks after 10,000 arena
  nodes, 4,000,000 work units, or 16,384 input bytes without a tree mutation.
  Charge input/text bytes, node/name comparisons, per-tag attribute counts
  squared (n² for a tag carrying n attributes),
  and the length of sibling lists scanned or shifted. At the tokenizer boundary,
  also charge attribute scans using a conservative tag-span bound (including
  ignored tags), and potential formatting-list comparisons before tree building.
  This bounds tree repair
  and unfinished tokens without approximating HTML context. On exhaustion,
  omit that candidate's body and mark all three body fields partial; keep
  decoded headers, filenames and other candidates. No time-based cutoff.
- Normalize line endings to LF. For paragraph deduplication, a blank line
  separates paragraphs; collapse Unicode whitespace to one ASCII space
  and trim for comparison, case preserved. Keep the first equal paragraph
  across plain/HTML candidates, with its first classification and text.
- V1 detects only explicit quotes (plain lines whose first non-space
  character is `>`, HTML `blockquote`) and signatures (a plain `-- ` line
  starts a signature through that candidate's end, excluding quoted text).
  Everything else is authored. Delimiters stay with their classified text;
  uncertain reply headings and signatures stay authored. No stemming.
- Caps count UTF-8 bytes: 1,000,000 total across the eight columns, of which
  at most 64,000 are attachment names. Fill in schema column order, cutting
  at a character boundary. `truncated_fields` is a sorted, unique JSON
  array of column names whose text may be missing, including later fields
  starved of budget. A MIME limit marks every potentially affected field;
  use all eight when the affected set is unknown. `partial` requires a
  nonempty mask. A parser failure is `failed`, with empty columns; an I/O
  failure is reported and never published as a successful empty document.

### Preparation boundary (M1.6e)

- Capture pending tokens through a short store read. Before object I/O or MIME
  work, inspect the current target, epoch, both pauses and rebuild phase in a
  short read snapshot. A newer target, a pause, reset/enqueue, stale capture
  and cancellation are explicit outcomes, never a successful empty batch.
  The raw pending view remains readable while blocked. Version orchestration
  raises older targets before this boundary runs.
- Acquisition lookup is by queue acquisition id. Delete requests need no
  acquisition lookup or body read; normal fenced publication also handles a
  legacy delete whose acquisition is absent. Missing metadata for another
  request is an invariant failure, not a transient file-read retry or a reason
  to invent an unfenced delete.
- Read one object at a time through full EOF verification outside SQLite.
  Retain bytes only within the MIME message cap; reject a retention limit above
  the 100,000,000-byte ceiling (10). A known oversized object is
  streamed and verified without retaining its body, then yields an empty
  `partial` document with all eight fields unknown. An I/O or verification
  failure remains an error with its captured fence/token and lookup/read stage;
  it never becomes empty extraction success. The existing reader's early size
  refusal is unchanged.
- Check cancellation before I/O and between chunks/candidates; discard the
  unsubmitted preparation on cancellation. Preparation writes no SQLite state
  and acknowledges no queue entry. Keep at most 200 candidates and 2,000,000
  new-column bytes for the next publication, leaving other work queued. It may
  return a valid prefix with the first contextual failure; e1b owns publication,
  stale-failure checks and pause/retry policy.

### Runtime control transactions (M1.6e1)

- A read observation of a missing or durably quarantined object rechecks the
  captured queue revision/reason and the published acquisition. A current
  observation changes only availability, supersedes the request with a fresh
  `delete` revision preserving age, and advances search generation once.
  Republished or requeued input makes an old observation a no-op. Identity,
  provenance, docs and postings are retained. This source bookkeeping remains
  allowed during a pause/rebuild; it is not index publication or phase progress.
- I/O-pause writes recheck epoch/target, user hold, existing I/O hold and any
  captured document token before storing the error/deadline/history. A document
  failure also requires the publication phase; phase-level failures may arise
  in reset/enqueue. Stale or blocked attempts cannot overwrite newer status.
- Retry request and retry begin are distinct. A request brings an existing I/O
  deadline to now and records one status generation, preserving the error,
  attempts and user hold. Begin rechecks the current fence, due deadline and
  user hold before clearing the I/O error/deadline and recording one generation.
  Begin applies to any phase; the runtime caller must be able to start that
  permitted phase's retry. Neither operation releases a user hold. Without an
  I/O pause they are no-ops.
- Successful attempts may clear retry history only under a current unpaused
  context, without clearing holds or changing data. A changed history advances
  generation once; stale/blocked/unchanged calls are no-ops. Failure history
  persists across retry begin until success is recorded.
- Read recovery after a failed writer validates and republishes the current
  operational status generation before reads resume, preserving holds, errors,
  history, epoch, target and cursors. This named recovery event is not a bare
  public counter increment. Missing/corrupt state fails explicitly.
- The facade maps only typed unavailable causes to I/O-pause codes. Full and
  denied/read-only storage get their specific codes; known unavailable paths/
  connections use `storage_unavailable`; ambiguous/unknown causes use `other_io`.
  Non-unavailable failures are not reclassified as I/O. Fixed actionable text
  avoids persisting raw paths/content and fits the 512-byte bound.

Every accepted control transaction advances search generation once, including
status-only events. SQL failure rolls the whole operation back. Runtime worker,
timers, receipts and rebuild orchestration remain in their later steps.

### Publication I/O reports (M1.6e1a)

- Resources bridges current control state and extractor capability into typed
  I/O-report outcomes. Context distinguishes uncaptured metadata from a captured
  batch fence or document fence/token. Only typed unavailable causes are reported;
  fixed messages and the 1s exponential/60s capped, saturating retry deadline
  contain no raw error data. Scheduling and actual attempts stay in the engine.
- User hold and unsupported target block retries; reset/enqueue also block
  document-context publication retries. Once M1.6e2 drives those phases,
  metadata and captured-batch contexts can retry the supported phase instead.
  An existing future I/O hold retains its error/deadline/history. A due metadata
  retry may begin atomically; an old captured failure instead requests a fresh
  capture. New reports recheck their original fence/token, increment persisted
  attempts with saturation, and advance generation once only when recorded.
  A superseded captured report is explicit and cannot strand queued input.
- A bulk SQLite write can fail as full while small status writes still fit.
  Recovery must preserve that original typed cause and capture: validate current
  status/target/latest-job metadata and atomically record the permitted I/O pause
  or republish unchanged protected status. Exactly one recovery generation
  commits, even when the old cause is stale or a hold blocks overwriting it.
  Only after that commit may a failed-writer read gate clear. A probe is not
  successful indexing and must not discard failure history or its retry deadline.
- Report/recovery SQL failure rolls the whole transition back; failure never
  acknowledges data or reports success. Owned writer page-count bounds test real
  SQLITE_FULL separately from failed status persistence. They alter no host-wide
  storage limit and make no native filesystem-full or power-loss claim.

### Runtime publication worker (M1.6e1b)

- One counted engine worker coalesces startup and committed-work wakeups.
  The writer tells it after every commit that queued index work, whichever
  producer made it: an import, any account's sync, a repair or a rebuild. A
  producer needs no wake of its own.
  A wake arriving during a pass or just before parking is retained. Capture,
  object reads and extraction use the blocking pool outside the writer;
  publication uses Index priority and retains the 200-document/2,000,000-byte
  bounds. Recapture stale or zero-accepted work before another attempt.
- Publish a valid prepared prefix before handling its contextual failure.
  Current Read NotFound/Corrupt observations use the conditional availability
  transaction; Lookup NotFound and other invariant failures surface an explicit
  read error and stop automatic extraction, never acknowledge or invent data.
  Only typed Unavailable causes become durable I/O pauses, with fixed facade
  messages. Recheck the captured fence/token before recording a failure.
- Consecutive failures increment persisted attempts with saturation. Backoff is
  1 second doubled per attempt, capped at 60 seconds. A due retry first commits
  retry begin; immediate requests move the deadline and wake the worker without
  clearing either hold. Only actual successful work resets history. Reopen
  retains the error and deadline until a permitted retry starts.
- User hold, newer extractor target and reset/enqueue prevent document extraction.
  A retry can begin only for work the worker can drive; M1.6e2 supplies the phase
  driver. Check current state after every wake instead of trusting
  the parked snapshot. Clock-controlled tests advance time and use normal wakes.
- A failed publication/status write latches actionable read unavailability.
  Preserve the captured typed cause when bulk writes fail but status still fits.
  Bounded recovery commits a validated typed I/O report, or unchanged current
  status for a non-I/O failure, before clearing the latch or resuming work.
  A probe is not successful indexing and must not hide failure history/deadline.
  Failed recovery keeps the latch and pending work.
  Terminal metadata errors are not disguised as timed I/O retries.
- Explicit shutdown and Drop wake parked waits before waiting for counted work.
  Cancellation discards unsubmitted extraction; already submitted transactions
  retain the normal writer commit boundary. No timer keeps shutdown alive.

Worker integration tests exercise real imports, bounded publication, stale
republication/failures, both holds, retries/reopen, failed status persistence,
recovery and shutdown. Test-only boundary callbacks may coordinate races and
process kills; they must not supply results or bypass production decisions.
SQLite fixture triggers exercise real failed transactions; typed filesystem
faults separately prove I/O classification. Neither is native SQLite VFS fault
injection. Process-kill tests cover both sides of worker publication, while the
storage suite covers internal transaction cuts; neither proves physical loss.

### Runtime rebuild driver (M1.6e2)

- Use the same counted worker, wake/stop mechanism and validated read gate.
  Read status, target and latest-job metadata consistently. Reject contradictory
  active-job/epoch metadata explicitly; never busy-loop an unchanged invalid job.
- Reconcile an older supported target through a durable reset job before any
  preparation. Keep active id/singleton semantics and both holds; never downgrade
  a newer target. Startup resumes an uncancelled stored job at its committed
  phase/cursors and leaves a user-held job parked. Version reconciliation's
  private available-version input is tested separately from extraction; do not
  fabricate version0 (invalid) or pretend the current extractor emits version2.
- Capability and user/I/O holds gate every phase. A due permitted retry commits
  begin first, then attempts current work. Reset and enqueue use existing bounded
  200-row store operations, each a separate Index-priority submission that yields
  to User/Sync writes. Object/MIME work starts only in Index. Completion uses the
  current job/epoch and an empty-queue check in the same writer transaction.
- After a stale/zero-progress/rejected completion, recapture status and inputs;
  a concurrent producer need not send an additional wake. Committed phase changes
  and progress retain their store generation semantics. Keep independent input
  revisions, global status and authoritative mail/provenance intact.
- A phase-write failure retains its ORIGINAL phase fence. Typed I/O reports and
  validated recovery must not replay it onto a newer epoch; failed persistence
  retains read unavailability. Metadata faults without a captured phase remain
  distinct. No error/probe resets history without successful work.
- A durable user-hold write at User priority is the cancellation boundary: an
  already submitted transaction may finish BEFORE that write commits, but ZERO
  batches or phase advances may commit after its receipt. Resume of the same
  stored phase works only when the hold is explicitly released; startup/version
  changes never release it. Public engine command/receipt routing is M1.6e2b.

Same-slice real-worker tests cover phase progress/limits and standalone status
generations, identical same-version field/state/FTS results, concurrent enqueues
behind the cursor, foreground interleaving, persisted hold/reopen/resume and
crash/restart boundaries across all phases including completion. Preserve lower
internal transaction cuts; runtime callbacks only observe/coordinate/kill, never
replace decisions/results. Native SQLite-full and SQL-failure fixtures remain
distinct; no physical-power-loss or owner qualification claim.

## Schema

```sql
CREATE TABLE d_search_docs (             -- one row per acquisition with extracted text
  doc_id            INTEGER PRIMARY KEY, -- = acquisitions.acquisition_id
  extractor_version INTEGER NOT NULL,
  state             TEXT NOT NULL CHECK (state IN ('indexed','partial','failed')),
  truncated_fields  TEXT NOT NULL DEFAULT '[]', -- JSON array of field names cut by a cap
  subject           TEXT,
  from_text         TEXT,
  to_text           TEXT,
  cc_text           TEXT,
  body_authored     TEXT,
  body_quoted       TEXT,
  body_signature    TEXT,
  attachment_names  TEXT
) STRICT;

CREATE VIRTUAL TABLE d_search_fts USING fts5(
  subject, from_text, to_text, cc_text, body_authored, body_quoted, body_signature, attachment_names,
  content='d_search_docs', content_rowid='doc_id',
  tokenize = "unicode61 remove_diacritics 2",
  prefix = '2 3'
);

CREATE TABLE d_index_queue (              -- work for the index job; durable watermark
  doc_id      INTEGER PRIMARY KEY,
  reason      TEXT NOT NULL CHECK (reason IN ('new','reextract','delete')),
  enqueued_at INTEGER NOT NULL,
  revision    INTEGER NOT NULL DEFAULT 1 CHECK (revision >= 1)
) STRICT;

CREATE INDEX d_index_queue_oldest ON d_index_queue(enqueued_at, doc_id);

-- Driven reads (M1.6r2) enumerate unusable documents and probe versions.
CREATE INDEX acquisitions_unpublished ON acquisitions(acquisition_id)
  WHERE object_state <> 'published';
CREATE INDEX d_search_docs_unusable ON d_search_docs(doc_id)
  WHERE state <> 'indexed' OR truncated_fields <> '[]';
CREATE INDEX d_search_docs_by_version ON d_search_docs(extractor_version);
```

- **Driven-read indexes (M1.6r2):** an additive migration indexes
  unpublished acquisitions and documents not indexed or with a mask other
  than `[]` (partial indexes), and `d_search_docs(extractor_version)`.
  `logical_messages_by_acquisition` already finds messages without an
  acquisition, and the queue is keyed by acquisition.
- **Placement (pilot):** FTS5 lives in the same database file as derived
  tables. Index writes go through the writer task at low priority, in
  batches of at most 200 documents. Moving FTS5 to a separate derived
  database is a measured option (research D7). The queue table makes
  that move mechanical.
- **Enqueueing:** acquisitions are queued in the same transaction that
  inserts them, so the index can never silently miss one.
- **Keeping FTS5 in step:** `d_search_fts` is an external-content table,
  so SQLite doesn't index `d_search_docs` changes by itself. In one writer
  transaction per batch, the index job:
  1. when replacing an indexed/partial row, issues FTS5's `'delete'`
     command with the old values;
  2. writes the `d_search_docs` row;
  3. inserts the new values into `d_search_fts` unless extraction failed;
  4. deletes the `d_index_queue` entry.
  - A crash before commit leaves the queue entry and the batch reruns;
    after commit the complete batch is already visible.
- **Tokenizer:** plain `unicode61`, so `alice@example.com` indexes as
  `alice`, `example`, `com` and `A-1234` as `a`, `1234`. Searching for
  `example` or `1234` finds them.
  - **Exact identifiers:** the query parser turns any term containing
    punctuation (`alice@example.com`, `A-1234`, `2026-001`) into an FTS5
    **phrase** of its tokens, so it matches them adjacent and in order.
    (Tested: `"A-1234"` and `"alice@example.com"` match;
    `"paid invoice"` matches "Paid invoice.".)
  - An earlier draft used `tokenchars`; it was dropped because it glued
    sentence punctuation into tokens and broke substring matches.
  - **Exact address equality** (`from.is:…`) uses `message_headers`
    for synced mail, else `d_message_summary`, never FTS.
  - A second, trigram-tokenized table for substring and CJK search is
    *later*, behind the Tantivy-or-trigram decision.
  - **Pilot limitation:** CJK text is indexed by `unicode61`, which
    doesn't segment words, so CJK search is weak. This is stated in the
    coverage UI.
- **Ranking:** `bm25(d_search_fts, 4.0, 2.0, 1.0, 1.0, 1.0, 0.25, 0.1, 0.75)`
  weights subject, from, to, cc, authored, quoted, signature and
  attachment names. These are starting values, validated against the
  judged task set.
- **Rebuild:** derived search state is reproducible from acquisitions
  and the target extractor version. Clearing it and re-queueing every
  acquisition must reproduce the index. The visible, resumable rebuild
  protocol below preserves the table layout and queue revision counter.

### Queue, versions and recovery (M1.6a)

The SQL block above is the implemented schema, used by the schema-drift
test. Migration 5 adds queue revisions and the oldest-first index, initializes
`search_generation` and `search_extractor_version` to 1, and backfills every
acquisition with a distinct fresh revision. `index_inputs` becomes the largest
assigned revision (0 for no work), independently of `search_generation`. Existing
pending times are preserved; otherwise the acquisition time supplies the age.
The column default is only for the additive migration; every runtime enqueue
assigns a fresh revision. Migration 6 adds the durable rebuild/worker
record specified in 07 (the SQL block at the end of this section),
initializing the monotonic epoch to 0 with no rebuild job or pause.

- The tables above already exist in schema v1. Do not edit that migration.
  An additive migration adds queue revisions, initializes the metadata
  below, assigns distinct revisions to existing pending entries and queues
  every acquisition lacking current extraction. Set `index_inputs` to the
  largest assigned revision (0 for no work). Enqueue new acquisitions
  even if summary parsing failed; summary insertion is not the enqueue
  condition. The queue key is an acquisition, never an occurrence or a
  logical message.
- `store_meta.index_inputs` is a monotonically increasing integer, initially
  0. Every enqueue/upsert increments it and copies it into `revision`.
  `enqueued_at` is the oldest still-pending request time, for progress,
  not a correctness watermark. Requeue replaces the reason from current
  source state: `delete` removes a derived document, never an acquisition.
  Restored published bytes enqueue `reextract` and supersede `delete`.
- The queue is the durable watermark: there is no "largest processed id"
  that could skip older requeued work. Workers read `(doc_id, revision)`
  ordered by `enqueued_at ASC, doc_id ASC` using that index, and extract
  outside write transactions. In the writer they publish only if that
  revision, rebuild epoch and target extractor version still match, and
  indexing is not paused. A stale result writes nothing, including no queue
  deletion. Accepted publication deletes only that revision. This avoids
  acknowledging newer work that arrived during extraction.
- `store_meta.search_extractor_version` holds the target version (v1 starts
  at 1). An app unable to read that target version never downgrades it
  or runs indexing. Coverage reports `BlockedNewerExtractor` with the
  target version (07); Search opens return `Unavailable` explaining that
  an app update is required. Other list windows remain available. This is
  an index capability state, not a schema migration error.
- Runtime version changes and explicit rebuilds use the same durable,
  bounded protocol. A short start transaction sets the target version,
  increments a monotonic rebuild epoch, creates a singleton rebuild job
  (07), and records phase `reset` with empty cursors (or restarts the active
  job on a version change, preserving its user pause). It does not scan,
  clear or enqueue the corpus. Every worker captures the epoch as well as
  revision/version; publication rechecks all three in the writer. Starting
  a reset therefore rejects already-extracted work, even at the same version.
- During `reset` and `enqueue`, extraction/publication is suspended.
  Search reads/opens return `Unavailable` explaining the rebuild phase;
  existing handles invalidate. Coverage remains readable, with all scoped
  messages pending throughout reset/enqueue; it never reports old documents
  as current. Ordinary lists remain usable. No old FTS corpus participates
  in ranking during reset. Starting a version change also makes old-version
  documents unknown immediately.
- Reset keyset-scans derived docs by doc id. Each low-priority transaction
  removes at most 200 documents, issuing FTS's external-content `'delete'`
  with each old indexed/partial row's values before deleting its docs row
  (failed rows have no FTS entry). It commits its cursor and progress with
  those changes. No runtime `delete-all` or corpus-wide DELETE is allowed.
  Reset and enqueue scan limits must be 1–200; reject a zero-sized batch
  instead of advancing generation without doing work or changing phase.
  After docs drain, persist phase `enqueue` and an acquisition cursor.
- Enqueue keyset-scans acquisitions in batches of at most 200. In each
  transaction, queue/upsert each acquisition from its current availability
  (`reextract` for published bytes, `delete` otherwise), assign fresh queue
  revisions, and commit the cursor/progress. Preserve the revision counter
  and existing pending entries. New acquisitions and availability changes
  still enqueue in their own publication transactions, including behind
  the scan cursor; they cannot be missed. End-of-scan switches atomically
  to phase `index`, enabling ordinary queue processing. Queue membership,
  not a scan cursor, remains the extraction acknowledgement watermark.
- Each phase transition, batch and completion checks the active epoch/job
  and pause state in the writer; stale or paused work cannot move cursors,
  publish documents or acknowledge requests.
  Cursors and phase changes commit with their effects, so crash/open resumes
  exactly that phase. Yield to foreground writes between every batch; all
  reset/enqueue/publication transactions obey 03's bounds. Completion is a
  writer transaction observing an empty queue in phase `index`. Progress
  exposes phase, committed phase document count and global live queue length,
  including increments of the index-phase count with accepted publication,
  not an unbounded pre-count or a misleading fixed-total percentage.
  Cancellation and explicit resume use 07's durable job controls; cancelled
  work does not restart on open. An uncancelled job resumes on open.
- Batch publication is all-or-nothing, including FTS delete/insert, docs,
  queue acknowledgements and search generation (07). A delete removes the
  old FTS values before its docs row; failed documents have no FTS row.
  Replacing a failed row therefore needs no FTS delete. SQL/I/O failure
  leaves work pending and reports an error, with retry backoff; a permanent
  parse failure publishes `failed` and acknowledges only that revision.
  Failed/partial documents retry after a version change, restored bytes
  or an explicit rebuild, not in a tight loop. Startup after any crash
  sees either the old batch and queue or the complete new batch.
- Missing or quarantined acquisitions cannot use stale indexed text:
  search treats them as unknown immediately, and the state-change
  transaction queues `delete`. Re-publication queues extraction. Rebuilds
  and retries never touch authoritative rows or `seen_addresses` history.

Migration 6 adds the durable records as kept operational state, so no `d_`
prefix. `search_index_state` is one checked singleton row: the monotonic
rebuild epoch, the user pause and the I/O pause fields (code, bounded
caller-sanitized message, UTC-millisecond retry deadline, persisted
attempt count). Messages are bounded to 512 UTF-8 bytes; the attempt count
remains readable independently of whether an I/O pause is active.
`search_rebuild_jobs` is the kept job record: table
membership is the durable job kind, a unique monotonic epoch makes the
latest row the active-or-last job, and the partial unique index enforces
at most one non-complete rebuild. The triggers make the same id unable to
name both kinds; UUID rarity is not the invariant.

```sql
CREATE TABLE search_index_state (           -- exactly one row, id = 0
  id           INTEGER PRIMARY KEY CHECK (id = 0),
  epoch        INTEGER NOT NULL CHECK (epoch >= 0),
  user_paused  INTEGER NOT NULL DEFAULT 0 CHECK (user_paused IN (0,1)),
  io_code      TEXT CHECK (io_code IS NULL OR io_code IN
                 ('storage_full','permission_denied','storage_unavailable','other_io')),
  io_message   TEXT CHECK (io_message IS NULL OR length(CAST(io_message AS BLOB)) <= 512),
  io_retry_at  INTEGER CHECK (io_retry_at IS NULL OR io_retry_at >= 0),
  io_attempts  INTEGER NOT NULL DEFAULT 0 CHECK (io_attempts >= 0),
  CHECK ((io_code IS NULL) = (io_message IS NULL)
     AND (io_code IS NULL) = (io_retry_at IS NULL))
) STRICT;
INSERT INTO search_index_state (id, epoch) VALUES (0, 0);

CREATE TABLE search_rebuild_jobs (          -- table membership is the durable job kind
  job_id      TEXT PRIMARY KEY,
  epoch       INTEGER NOT NULL UNIQUE CHECK (epoch >= 1),
  phase       TEXT NOT NULL CHECK (phase IN ('reset','enqueue','index','complete')),
  doc_cursor  INTEGER NOT NULL DEFAULT 0 CHECK (doc_cursor >= 0),
  acq_cursor  INTEGER NOT NULL DEFAULT 0 CHECK (acq_cursor >= 0),
  phase_count INTEGER NOT NULL DEFAULT 0 CHECK (phase_count >= 0)
) STRICT;

-- At most one non-complete rebuild job (07).
CREATE UNIQUE INDEX search_rebuild_jobs_one_active
  ON search_rebuild_jobs((phase <> 'complete')) WHERE phase <> 'complete';

-- The same id never names both kinds; UUID rarity is not the invariant.
CREATE TRIGGER import_jobs_search_rebuild_id BEFORE INSERT ON import_jobs
  WHEN EXISTS(SELECT 1 FROM search_rebuild_jobs WHERE job_id = NEW.job_id)
BEGIN SELECT RAISE(ABORT, 'job id already names a search rebuild job'); END;
CREATE TRIGGER search_rebuild_jobs_import_id BEFORE INSERT ON search_rebuild_jobs
  WHEN EXISTS(SELECT 1 FROM import_jobs WHERE job_id = NEW.job_id)
BEGIN SELECT RAISE(ABORT, 'job id already names an import job'); END;
CREATE TRIGGER import_jobs_search_rebuild_id_update BEFORE UPDATE OF job_id ON import_jobs
  WHEN EXISTS(SELECT 1 FROM search_rebuild_jobs WHERE job_id = NEW.job_id)
BEGIN SELECT RAISE(ABORT, 'job id already names a search rebuild job'); END;
CREATE TRIGGER search_rebuild_jobs_import_id_update BEFORE UPDATE OF job_id ON search_rebuild_jobs
  WHEN EXISTS(SELECT 1 FROM import_jobs WHERE job_id = NEW.job_id)
BEGIN SELECT RAISE(ABORT, 'job id already names an import job'); END;

-- Export capture IDs share this namespace (M1.7b2a).
CREATE TRIGGER export_jobs_foreign_id BEFORE INSERT ON export_jobs
  WHEN EXISTS(SELECT 1 FROM import_jobs WHERE job_id = NEW.job_id)
    OR EXISTS(SELECT 1 FROM search_rebuild_jobs WHERE job_id = NEW.job_id)
BEGIN SELECT RAISE(ABORT, 'job id names another kind'); END;
CREATE TRIGGER import_jobs_export_id BEFORE INSERT ON import_jobs
  WHEN EXISTS(SELECT 1 FROM export_jobs WHERE job_id = NEW.job_id)
BEGIN SELECT RAISE(ABORT, 'job id names an export'); END;
CREATE TRIGGER search_rebuild_jobs_export_id BEFORE INSERT ON search_rebuild_jobs
  WHEN EXISTS(SELECT 1 FROM export_jobs WHERE job_id = NEW.job_id)
BEGIN SELECT RAISE(ABORT, 'job id names an export'); END;
CREATE TRIGGER import_jobs_export_id_update BEFORE UPDATE OF job_id ON import_jobs
  WHEN EXISTS(SELECT 1 FROM export_jobs WHERE job_id = NEW.job_id)
BEGIN SELECT RAISE(ABORT, 'job id names an export'); END;
CREATE TRIGGER search_rebuild_jobs_export_id_update BEFORE UPDATE OF job_id ON search_rebuild_jobs
  WHEN EXISTS(SELECT 1 FROM export_jobs WHERE job_id = NEW.job_id)
BEGIN SELECT RAISE(ABORT, 'job id names an export'); END;
```

## Query AST v1

One typed representation, serialized as JSON with a version. It is
shared by the search field, saved views and, later, rules.

```json
{"v": 1, "q": {"and": [
  {"field": "from", "op": "contains", "value": "alice@example.com"},
  {"text": "invoice"},
  {"not": {"flag": "seen"}},
  {"date": {"after": "2026-01-01", "tz": "Europe/Zurich"}},
  {"account": "12345678-1234-4234-8234-123456789abc"}, {"mailbox": 42}
]}}
```

**Node types:**

| Node | Meaning |
|---|---|
| `text` | Full-text query (FTS5) |
| `field` | `from`, `to` and `cc` take `contains`, `is` or `domain`; `subject`, `body` and `attachment` take `contains` only. `contains` uses FTS5 on the field's columns (`body`: `body_authored`, `body_quoted` and `body_signature`). `is` and `domain` match parsed address lists exactly, never the tokenized text: from `message_headers` for synced mail, else `d_message_summary` |
| `flag` | `seen`, `flagged`, `answered`, `draft` |
| `tag`, `has` | `has` takes `attachment` or `note` |
| `date` | `before`, `after`, `on`, `within_days`; always with an explicit IANA timezone; relative dates also carry the evaluation clock |
| `size` | exact byte length comparison (`lt`, `eq`, `gt`) |
| `account`, `mailbox` | account or present-mailbox membership predicate; outer scope is in 07 |
| `and`, `or`, `not` | Combinators |

**Rules:**

- **Unknown under negation.** A message whose body isn't downloaded or
  indexed is `unknown` for every FTS predicate (`text`, and `contains`
  on any field), and for `is`/`domain` when neither `message_headers`
  nor a complete summary exists (partial summaries follow the conservative
  rule below). So is a document
  indexed as `partial` (an extraction cap was hit), for the fields that
  were truncated: a term beyond the cap may still be in the message.
  `not unknown` stays `unknown`, so it never matches. Results show a count of messages
  excluded as unknown ("312 messages not yet searchable").
- **Per-use subsets:** search may use every node. Saved views may use
  every node. Rules (*later*) may not use ranked or fuzzy constructs.
- **Exactness:** `field … is` and quoted phrases are never stemmed or
  rewritten.
- **Front ends (pilot):**
  - a text syntax: `from:`, `to:`, `subject:`, `body:`, `has:attachment`,
    `is:unread`, `is:flagged`, `before:`, `after:`, `in:`, `tag:`,
    quoted phrases, `-term`, `OR`, parentheses;
  - chips that round-trip with that syntax.
  - Natural-language queries are *later* (D15).
- **Parser:** a hand-written parser in the core, used by both shells.
  Invalid syntax returns an error with a position, never a silent
  reinterpretation.

### V1 wire types and text grammar (M1.6a)

The JSON envelope is exactly `{ "v": 1, "q": Node }`. Reject unknown
versions, duplicate/unknown keys, enum values and mixed node forms.
Canonical JSON follows 02 (sorted keys, no insignificant whitespace).
Nodes have these shapes:

| Shape | Operands |
|---|---|
| `{"text": string}` | literal term or phrase, never raw MATCH syntax |
| `{"prefix": string}` | the same, its last token matching every term it starts |
| `{"field": field, "op": op, "value": string}` | fields/operators from the table above |
| `{"flag": flag}` | `seen`, `flagged`, `answered`, `draft` |
| `{"tag": uuid}`, `{"has": kind}` | tag id; `attachment` or `note` |
| `{"date": {op: value, "tz": zone}}` | exactly one of `before`, `after`, `on` (ISO civil date) or `within_days` (positive u32); the last also requires `clock` (UTC i64 milliseconds) |
| `{"size": {"op": op, "bytes": n}}` | `lt`, `eq`, `gt`; nonnegative i64 bytes |
| `{"account": uuid}`, `{"mailbox": id}` | canonical UUID; positive i64 mailbox id |
| `{"and": [Node, ...]}`, `{"or": [Node, ...]}` | empty AND is true (empty search); OR is nonempty |
| `{"not": Node}` | one operand |

`from`/`to`/`cc` `is` compares a parsed addr-spec's local part exactly and
domain case-insensitively; `domain` compares the entire domain,
not its suffix. Domain keys use Unicode lowercase, without IDNA or other
rewriting in v1; local parts are never case-folded or Unicode-normalized.
Reject invalid addresses/domains. For imports the summary
contains only the first From mailbox; that is v1's exact-From source,
whereas FTS includes all From mailboxes. Empty known lists give false;
missing headers and absent/failed summaries give unknown. A partial summary
has no field-level completeness information in v1: all summary-backed
address `is`/`domain` predicates are conservatively unknown, including when
some addresses were retained. A complete `message_headers` source may still
supply a known result. Never infer a negative from an incomplete list.
`size` uses acquired byte length, else the chosen occurrence's RFC822.SIZE;
absent size is unknown.
Attachment presence uses a complete summary, else unknown. In particular,
a partial MIME walk can stop before an attachment, so a retained
`has_attachments=false` cannot prove absence. V1 treats attachment presence
from any partial summary as unknown even when its retained value is true;
future field-level completeness must be explicit before relaxing this rule.
Thus `NOT has:attachment` and negated address equality/domain stay unknown
for partial summaries unless a complete header source supplies the address
result. Candidates whose final expression is unknown contribute to
excluded-unknown counts. Note/tag predicates read authoritative local
metadata. Flags use the chosen occurrence, like its display row.

```text
query   := or_expr | empty
or_expr := and_expr ("OR" and_expr)*
and_expr:= unary (("AND")? unary)*
unary   := ("-" | "NOT") unary | "(" query ")" | atom
atom    := value | key ":" value
key     := [a-z]+ ("." [a-z]+)?
value   := (bare | '"' quoted '"') "*"?
```

- Whitespace is Unicode whitespace. Uppercase `AND`, `OR`, `NOT` are
  reserved whole tokens; precedence is unary, AND, OR. Keys are lowercase
  and case-sensitive. Bare values exclude whitespace, parentheses, quotes,
  backslashes and colons. A colon after a key introduces its value with no
  surrounding whitespace; an unknown well-formed key is `unknown_key` at
  that key. A recognized field with an unsupported operator suffix is
  `invalid_operator` at the suffix. A malformed key prefix is
  `unexpected_token` at that prefix (`12:30` points at `12`); an extra
  colon in a value is `unexpected_token` at the colon. Quote literal colons,
  reserved words or an unqualified leading minus.
  `()` is an explicit empty AND (true), so even nested empty AND nodes
  round-trip. Inside quotes only `\"` and `\\` are escapes; no other
  escapes: `"\q"` is `invalid_value` at the two-byte escape, not literal
  text. A missing value points at the next token or EOF (`from.is:` uses
  `[8,8)`). A value must be nonempty and full-text values must contain a
  tokenizer token. JSON validation rejects the same invalid field/operator
  pairs as text validation.
- Keys: `from`, `to`, `cc`, `subject`, `body`, `attachment` mean `contains`;
  `from.is`, `to.is`, `cc.is` mean `is`; `.domain` selects `domain`.
  Invalid pairs such as `body.is:x` fail at the operator. `has` accepts
  `attachment`/`note`; `is` accepts `unread` (NOT seen), `read`, `flagged`,
  `answered`, `draft`. `tag` and `account` take UUIDs; `in` takes a mailbox
  id, never an ambiguous display name. Chips show resolved names but
  serialize ids. `size.lt`, `size.eq`, `size.gt` take decimal bytes.
- `before`, `after`, `on` take `YYYY-MM-DD@IANA-zone`; `within` takes
  `days@IANA-zone@clock-ms`. The parser also accepts a date without `@zone`
  or days without context using its required `ParseContext`'s zone and clock.
  The canonical formatter always emits explicit context, so reopening never
  changes relative dates. Validate zone names and dates; never use the
  machine's timezone implicitly. `before` is strictly before local day
  start, `after` is at or after next local day start, `on` is that local
  day, and `within_days` is `[clock - days*86,400,000, clock]`.
  Day start is the earliest instant on that civil date; a skipped civil
  date or arithmetic overflow is invalid input. Predicates use sort_date.
- Each text value is one literal token sequence; multiple tokens in one
  value are a phrase. Thus punctuation identifiers and quoted phrases use
  the same unicode61 tokenization as the index. No fuzzy match or raw FTS
  operators in v1.
- **Turkish `i` and `ı`:** the tokenizer folds the capitals `I` and `İ` to
  `i` and keeps the small `ı`, so the capitals don't say which letter was
  meant. A value matches with either letter in every place: `ısparta`,
  `isparta` and `ISPARTA` find the same mail, and so do `diyarbakır` and
  `DİYARBAKIR`. One with more than four of these letters matches as it is,
  with every `ı` as `i` and with every `i` as `ı`. The index and the
  parsed query stay as they are; only the match expression names the
  other spellings.
- **Prefixes:** a `*` right after a bare or quoted text value (`invo*`,
  `"tax invo"*`) makes its last token match every term it starts; the
  tokens before it stay whole. It is part of `text` and `contains` values
  only: elsewhere it is an `invalid_value`. Anywhere else in a value `*`
  is punctuation. In JSON a prefix is `{"prefix": string}`, or a field with
  the op `prefix`; canonical text always quotes the value.
- **Text still being typed:** the last word of a search field may be
  unfinished. With `ParseContext.typing`, a bare text value that ends the
  input is a prefix once its last token has three characters, so results
  appear before the word is complete. A quoted value, a word followed by a
  space and a negated word stay whole. The parsed query says what matched:
  its JSON, and a view saved from it, hold the prefix.
- Canonical formatting preserves tree order and groups expressions as
  needed; parsing it reconstructs the same tree modulo flattened AND/OR
  groups, singleton AND/OR and `is:unread`'s NOT spelling. Chips edit this
  tree, not SQL.
- Limits: 16,384 UTF-8 input bytes (text or JSON), 256 nodes, depth 32.
  Canonical text and JSON must also fit the byte limit; reject a conversion
  that would exceed it with `limit`, rather than emit an unreadable query.
  Return `SearchParseError { start, end, code }`: zero-based, half-open
  UTF-8 byte offsets at character boundaries, EOF `[len,len)`. Codes are
  `unexpected_token`, `missing_value`, `unclosed_quote`, `unclosed_group`,
  `unknown_key`, `invalid_operator`, `invalid_value`, `limit`. Point at the
  offending token; an unclosed construct points at its opening delimiter.
  JSON errors use the offending value span. Never fall back to text on an
  error. Service/FFI preserve the span; shells convert to native indices.

### Zoned date operands (M1.6f0)

`sb-store::query` first supplies a complete validated date boundary for the
JSON/text parsers to reuse. `DateValue` holds `Before`, `After` or `On` with a
date string, or `WithinDays { days: u32, clock: Timestamp }`. The immutable
`DatePredicate::new(value, zone)` validates both operands and keeps the original
value/zone plus its UTC-millisecond `DateBounds`. No Jiff type crosses this API.
Errors distinguish the invalid date, timezone, days or clock operand so the
later parser can preserve its exact input span. This step supplies no parser,
SQL compiler, schema, service, DTO, FFI or UI entrypoint.

- Absolute dates use exactly ten ASCII bytes `YYYY-MM-DD`, a real proleptic
  Gregorian date in years 0000 through 9999. Extra time/offset/calendar syntax
  is invalid. Zones are case-sensitive names or aliases in the bundled IANA
  database (including `UTC`); offsets, arbitrary POSIX expressions, file paths
  and the library's unknown-zone sentinel are not implicit fallbacks.
- Use pinned Jiff with default features disabled and its always-bundled data,
  explicitly selecting that database. No system timezone, host zoneinfo files,
  environment-selected database, current clock or filesystem seam is consulted.
- A day's start is its earliest actual instant. A midnight fold chooses the
  earlier instant; a gap containing midnight chooses the transition ending
  that gap, not midnight shifted by the gap's duration. Reject a requested
  civil date absent entirely from that zone. The upper boundary is the earliest
  instant at or after the following civil midnight, skipping an absent next
  date rather than rejecting the existing requested day.
- Bounds are `Before(end)` (exclusive), `After(start)` (inclusive),
  `On { start, end }` (half-open), or `WithinDays { start, end }` (closed).
  `On` uses the requested day's start and upper boundary; `After` uses that
  upper boundary. A 23/25-hour local day is not forced to 86,400,000 ms.
- Relative days are positive u32 and always exactly 86,400,000 ms each, even
  across DST. Their explicit UTC clock is any i64 millisecond timestamp whose
  checked subtraction fits; keep a closed interval without overflowing `end+1`.
  Negative/pre-epoch clocks are valid. Reject invalid days and arithmetic or
  required civil-boundary overflow. Reconstructing the same value and zone
  never re-evaluates a relative clock.

Same-slice tests cover every bound, strict inputs, aliases/unknown zones,
DST and midnight gaps/folds (including a gap straddling midnight), entirely
skipped requested dates and skipped next dates, integer/civil limits and
independence from child-process timezone/zoneinfo environment settings. Reuse
the datetime implementation; no handwritten timezone rules or weaker lexical
zone check substitutes for this boundary.

### Address operands (M1.6f0b)

The owner's v1 policy is modern bare addresses with **local-as-written**
matching. `AddressOperand::parse(value)` and `DomainOperand::parse(value)`
validate immutable operands, keep the original `value()` and expose their
comparison `key()`; an address also exposes `local_key()` and `domain_key()`.
The parser/received-address paths reuse these keys rather than growing another
split/fold implementation. This step implements no ingestion, schema, SQL,
query parser, service, FFI or UI changes.

- An address is one dot-atom or quoted local part, then `@`, then a domain.
  A dot-atom uses ASCII atext or non-ASCII non-control/non-whitespace scalars,
  separated by single dots, with no leading/trailing/empty atom. A quoted local
  part keeps its surrounding quotes and quoted-pair backslashes. It permits
  printable ASCII (space included) and non-control Unicode; backslash pairs
  escape one printable ASCII character. Empty quoted content is valid syntax.
  Unescaped inner quotes, controls, tabs/newlines, unterminated quotes/escapes,
  comments, display names, lists, folding whitespace and obsolete routes fail.
- The local key is the exact written local part: preserve quoting, escapes,
  case and Unicode without unquoting, case folding or normalization. Thus
  `"Foo"@example.com` and `Foo@example.com` are DISTINCT, as are different
  quoted-pair spellings of the same logical local value.
- Domain names use existing `idna` UTS46 STD3/hyphen/DNS-length validation,
  allowing a single trailing root dot but not a root-only or empty name.
  Unicode mapping is used for validity only. Discard that mapped output:
  comparison uses `str::to_lowercase()` on the ORIGINAL domain, with no IDNA
  conversion, Unicode normalization, trailing-dot removal or suffix matching.
  Unicode and its A-label spelling remain distinct keys.
- Address literals are bracketed IPv4, or bracketed `IPv6:` followed by a valid
  IPv6 address (tag case-insensitive). Use the standard IP parser for validity
  but keep original literal spelling, Unicode-lowercased, as the domain key;
  do not compress/expand/canonicalize it. Other bracket contents fail. Unquoted
  outer whitespace, controls and address/header syntax are not domain names.
- The address key joins its original local key, `@` and domain key. Preserve
  original operand values separately for lossless AST/text formatting. Reject
  more than 16,384 UTF-8 INPUT bytes with a distinct limit error before parsing;
  the query's standard byte ceiling is shared. Do not impose SMTP envelope or
  64-byte local delivery limits on archive-query operands.

Same-slice tests cover exact local spelling/case/escaping, Unicode originals
and non-normalization, mapped-IDNA output refusal as a comparison key, aliases
of IP spelling without canonicalization, real invalid domains/literals and
modern grammar refusals, and ASCII/multibyte byte limits. Static errors identify
invalid address/domain or limit for later exact parser spans. The permissive
MIME header parser is not a strict validator; source/partial-summary unknown
semantics remain their existing consumer contracts.

Before the predicate compiler trusts summary address identities, the producer
must preserve the quoted-local spelling it promises (maintenance address
fidelity). MIME parser-version 1 may already have changed quoted pairs or lost
a bare quoted local; exact-address leaves treat those legacy summaries as
unknown until refreshed, not as authoritative false/true comparisons. Version
2 preserves modern local quoting/escaping/case/Unicode. The M1.6m bounded
summary/address backfill refreshes older rows from retained source bytes.
This does not weaken complete-header precedence or partial-summary unknown.

### Remaining operands (M1.6f0c)

Before the complete AST, `TextOperand::parse(value)` supplies a validated,
immutable literal term/phrase with original `value()` and exact native
normalized `tokens()` in phrase order, including repetitions. It shares the
query input byte ceiling, rejects empty/NUL/tokenless input explicitly, and
never treats operator-like text as query syntax or assumes a Rust Unicode
character classifier matches the index. Canonical shared `Uuid::from_str`
accepts only lowercase 36-byte hyphenated hexadecimal, reconstructing every
byte without the random-id constructor's version/variant mutation; nil and
all canonical version spellings remain valid syntax.

- Use shipped SQLite unicode61/remove_diacritics2 in a private in-memory
  FTS5/fts5vocab instance oracle; fixed SQL and bound input, memory-only temps,
  no raw MATCH or source database/schema/filesystem side effects. The exact
  token sequence is reusable for literal matching and ranking deduplication.
- A reusable private validator retains one oracle across values; state from
  an earlier value cannot leak into the next. The public operand has only
  checked construction and immutable getters, no unchecked source/tokens API.
- Check the 16,384-byte raw UTF-8 ceiling and empty/NUL conditions before any
  native initialization. Report invalid/limit as static operand errors and
  native initialization/SQL errors as typed store failures, never false token
  absence or empty successful text. Later parsers attach their own spans.
- Same-slice tests cover ASCII/Unicode/case/diacritics, punctuation/operators,
  unknown Unicode6.1/private-use/CJK/combining sequences, phrase order/repeated
  tokens and state reuse, NUL and byte edges, actual failed private SQL, and
  UUID exact canonical roundtrip/refusal/no-bit-rewriting. No partial AST,
  JSON/text parser, SQL compiler, worker or service/UI surface ships here.

### Strict JSON AST boundary (M1.6f)

`sb-store::query::Query::parse_json(input)` is the complete validating boundary
for the v1 envelope and every node above. A `Query` is immutable, exposes its
typed `root()` and checked `canonical_json()`, and cannot be produced by an
unchecked public constructor. The public node vocabulary is a typed view of
validated queries; no partial/unvalidated AST is returned. Text parsing, SQL,
storage lookup, windows and service/FFI/UI integration remain their later steps.

- Reuse validated date/address operands and canonical shared UUID parsing;
  UUID text is exactly lowercase 36-byte hyphenated hexadecimal, with no
  version/variant rewriting. Nil and syntactically valid unknown ids are valid
  input, not a store lookup. Mailbox ids are positive i64; sizes nonnegative
  i64; within-days positive u32 and clocks i64. Integer slots reject floating
  or exponent spellings such as `1.0` and `1e3`, not just out-of-range values.
- Decode JSON with existing Serde/serde_json. Preserve duplicate member
  observations until explicit rejection, including escaped-equivalent names;
  a normal Value map that silently overwrites duplicates is not validation.
  Unknown keys, mixed forms, missing fields, wrong types/enums/versions and
  unsupported field/operator pairs all fail. Never reinterpret bad JSON as text.
- Every full-text value is nonempty, contains an actual tokenizer token and
  excludes NUL. A bound quoted MATCH carrier cannot represent NUL even when
  FTS tokenization finds terms; reject it as `invalid_value`, never truncate.
  Use the shipped SQLite unicode61/remove_diacritics2 tokenizer in a private
  in-memory validation oracle, with bound input and memory-only temp storage.
  Reuse it within one parse; filter-only queries need none. No raw MATCH, source
  database/schema, filesystem or SQL-compiler side effects participate.
- Native oracle initialization/SQL failure is a typed store/native failure,
  distinct from `SearchParseError`; it is never false token absence or invalid
  user syntax. The parser does not conceal native failure as an empty query.
- Enforce 16,384 UTF-8 input/output bytes, 256 AST nodes and node-depth32
  (root depth1). Semantic members/operands do not count as extra AST nodes.
  Empty AND remains true, empty OR fails; preserve explicit group/order/values
  in canonical JSON, with sorted object keys and no insignificant whitespace.
- Parse errors expose byte `start`, `end` and one of the existing eight codes.
  JSON semantic errors point to the offending VALUE (including its quotes),
  missing fields to their parent value, and mixed forms to the node object.
  Unknown members use `unknown_key`, duplicate/mixed/type/enum/version/operand
  faults `invalid_value`, unsupported field/operator pairs `invalid_operator`
  at the op value, absent fields `missing_value`, and exceeded bounds `limit`.
  Malformed syntax uses `unexpected_token`; unclosed strings/containers point
  to their opening delimiter, missing values at EOF use `[len,len)`. Every
  span is half-open at UTF-8 boundaries, including oversized multibyte input.

Same-slice tests cover every typed node and operand, exact canonical roundtrip,
unknown/duplicate/mixed/malformed JSON, UTF-8 spans, all size/depth/node/integer
edges, native token-presence differences and NUL refusal, literal operator data,
explicit date context and original address spelling. Token-oracle failure proof
uses a real failed private SQL operation; no fake parser/native result. Parser
fuzzing follows M1.6n; no critical validation check is deferred to it.

### Text boundary and canonical formatter (M1.6g)

`Query::parse_text(input, &ParseContext)` implements the grammar above and
returns the same immutable checked Query as JSON. `ParseContext::new(tz, clock)`
borrows its explicit timezone and takes a typed UTC-millisecond Timestamp;
it reads no host state. Defaults are consulted only by date values that omit
context. An explicit date/zone or days/zone/clock never uses those defaults.
An invalid consumed context is an invalid value at that input value token.

- Keep lexical tokens and parser mechanics private. Check raw input bytes
  before scanning/native work; retain zero-based half-open UTF8 source spans.
  Decode only the two text escapes above, never JSON escapes or normalization.
  Scalar failures point to the entire value token (quotes included), including
  a date/within context spelled as one value. Unknown keys point to the key;
  invalid field/size suffixes point after the dot (a missing size suffix points
  to its key). A malformed key prefix points to that prefix; whitespace before
  a colon fails at the colon, whitespace after it
  leaves a missing value at the following token/EOF.
- All thirteen JSON node forms have text spellings. Canonical flags use is:read,
  is:flagged, is:answered and is:draft; NOT seen may also parse from is:unread.
  Known field stems with unsupported suffixes, and size without lt/eq/gt,
  are invalid_operator. Other well-formed unknown keys are unknown_key.
  Date values take exactly date or date@zone; within takes exactly days or
  days@zone@clock. Integer values are ASCII decimal, optional minus only for
  signed slots, no plus/fraction/exponent; leading zeroes are valid values.
  Minus before an atom is unary NOT; after a key's colon it is value data,
  subject to the selected operand's validity, not another unary expression.
  Structured scalar validators retain their existing bounds and policies.
- Empty input and () produce true/empty AND. Parentheses are grouping, not
  extra AST nodes; redundant grouping must not exhaust the Rust call stack.
  Bound normalized construction to 256 AST nodes and depth 32 before exposing
  a Query or recursively formatting it. Unary NOT/minus each count as a node. Preserve
  group/child order modulo the existing flattening/singleton rules; never
  discard explicit empty AND children during flattening.
- Missing operands after a key/operator/NOT point to the next token or EOF.
  At EOF a pending operand is missing_value; otherwise an unmatched opening
  parenthesis is unclosed_group at its opener. A stray closing parenthesis or
  leading binary operator is unexpected_token. Unterminated quoted input points
  to its opening quote; bad escapes point to the backslash plus escaped scalar.
  All eight existing codes and UTF8 boundary guarantees remain unchanged.
- Reuse the checked scalar leaves and one lazy private native token oracle per
  parse. Keep typed native failure distinct from SearchParseError; filter-only
  input needs no oracle. No raw MATCH, source database, environment or I/O seam.
  The existing checked Query finish also bounds canonical JSON output; an
  expansion failure is limit at the converted text expression.
- `Query::canonical_text()` returns checked text or `TextFormatError::Limit`.
  This formatter consumes a typed Query, not a source string, so its size error
  invents no source span. It may consistently quote all values and parenthesize
  groups. It escapes only quote/backslash, retains every original scalar and
  always emits explicit date context. Its output also fits 16384 UTF8 bytes.

Same-slice proof covers precedence/implicit and explicit AND/OR/NOT/minus,
all forms and field/operator refusals, exact Unicode/escape/key/value/EOF
spans, explicit/default date context, whole-token reserved words, native
literal/state/failure semantics, byte/node/depth/formatter edges and deeply
redundant grouping, plus text/JSON/format roundtrips modulo the stated rules.
No partial parser/formatter, new dependency, compiler, service or UI ships here.

## Execution

- Filters (account, mailbox, flags, dates) are applied **inside** the SQL
  query before ranking and limit, so a small account's hits can't vanish
  under a large one's.
- **Grain:** one row per logical message, its representative occurrence
  (02, `d_list_rows`). With a `mailbox` scope, rows are that mailbox's
  occurrences instead (one chosen per message; detailed below). Counts
  are messages. A message with no present occurrence isn't a hit; it
  appears in the Recovery list (04).
- **Results stream:** the first 50 hits are ranked or date-sorted; more
  are fetched on scroll with keyset paging.
  - Date-sorted results page by `(sort_date, occurrence_id)`.
  - Relevance results page by `(bm25 score, occurrence_id)`, within the
    same query generation. A new generation restarts paging.
  - The cursor is opaque to the shell (07).
- **Freshness:** a newly acquired message is searchable within 2 s at
  p95 while the index job keeps up. Flag and mailbox predicates read live
  authoritative tables, so they are always current.
- **Server search** (IMAP `SEARCH` on Bridge) is *later*. Bridge
  searches Proton's encrypted store with limitations (04).

### SQL and ordering details (M1.6a)

- Compile node results as true/false/unknown (SQL NULL), with Kleene
  AND/OR/NOT: false AND unknown is false, true OR unknown is true. Only
  true is a hit; count final unknown separately. A truncated-field FTS
  leaf is unknown even if its retained prefix contains the term, retaining
  v1's conservative rule above. Unqualified text depends on all eight
  columns; `body` depends on all three body columns. No summary fallback
  for an unindexed FTS predicate. Queueing a same-version re-extraction
  keeps the last committed document usable until replacement, unless its
  object is unavailable. Target-version changes make old versions unknown.
- Bind all operands, including quoted/escaped MATCH literals. Never
  interpolate user FTS or SQL. Apply the full Boolean predicate and scope
  before score, keyset boundary and limit. Use EXISTS for membership/tag
  filters rather than multiplying hits through joins. Well-formed AST
  account/mailbox/tag ids with no stored entity yield false; they are not
  syntax errors or unknown data. Unknown outer scope ids are errors (07).
- Never run an FTS leaf's MATCH once per candidate. Membership tests the
  candidate's acquisition against the leaf's matching rowids, a list built
  once per statement where it is used, and relevance reads each distinct
  positive leaf's BM25 from one materialized pass over its matches
  (M1.6r1). Hits, unknowns and score bits equal the per-candidate form's.
- Driven reads (M1.6r2) may skip scoped candidates a driver proves false.
  A driver is a positive FTS leaf that is the root or is reached from it
  through AND nodes only. Its non-false candidates are the messages of its
  matching acquisitions plus those of its unusable classes (below); every
  other candidate makes that conjunct, hence the tree, false, so it is
  neither a hit nor unknown. With several drivers, keep the intersection of
  their non-false sets. A leaf under OR or NOT drives nothing; a tree with
  no driver scans the whole scope (a limitation M1.6r2c records, not a
  coverage limitation).
- A leaf's unusable classes are exactly the cases its FTS read treats as
  unknown: no acquisition, an unpublished object, no document at the target
  version (none yet, failed or another version) or a partial document
  truncating a column the leaf needs. Each acquisition fans out to every
  message on it; a queued same-version re-extraction leaves a usable
  document usable. Enumerate messages without an acquisition, unpublished
  acquisitions, every queued acquisition (`d_index_queue` is keyed by it)
  and every document whose state is not `indexed` or whose stored mask is
  not `[]`. Enumeration never calls the mask callback; the callback runs
  only inside the evaluated predicate, under its existing preconditions.
  So each malformed mask a full read rejects still fails the read.
- Hits need only the drivers' matches; unknown counts also need the unusable
  classes. Enumerate the kept messages and seek their scope rows, never
  probe every scoped candidate (only an ordered walk below tests kept
  membership row by row). The restriction is a membership filter in
  the scope relation every read builds (counts, pages, ids and the row and
  anchor lookups inside them), never a join that multiplies candidates.
  Each read that does not evaluate every scoped candidate (a driven,
  class-restricted or walked read, below) checks every scoped binding's
  validity (02) itself, at a cost proportional to bindings.
- A full read evaluates each candidate's leaves only until Kleene AND/OR
  settle its value, in an order SQLite chooses, so it may already skip a
  leaf's decoder. A driven read does not evaluate a candidate a driver
  proves false at all: decoder corruption confined to it, such as a
  malformed address another leaf would decode, never fails the read. Its
  value cannot depend on that data; other reads of it still report the
  corruption.
- Two unknown classes no index enumerates cannot arise at a readable
  snapshot: a dangling acquisition reference (a foreign key) and a published
  object with neither a document nor a queue row (enqueue shares the
  inserting transaction; reset/enqueue are unreadable). Coverage counts both
  classes over the read's scope and snapshot, outside reset/enqueue, as
  internal guard state that 07's coverage does not expose. A nonzero count
  of either class, or any unqueued document in the store at a non-target
  extractor version (probed through `d_search_docs(extractor_version)`; a
  queued one is kept), stops FTS leaves driving; other drivers still may,
  since intersecting fewer drivers stays exact. A read whose kept set has a
  store-wide count of at least half coverage's count of the scope
  reads without a kept restriction: a kept candidate, sought by message,
  costs about twice a scanned one (M1.6r2d, seeded 100k archive). Driven
  and full reads of one snapshot return identical hits, unknown counts,
  scores and order, and differ in errors only as stated above.
- Address drivers (M1.6r2d): an `is` or `domain` leaf on From, To or Cc
  reached from the root through AND only also drives, through 02's address
  keys. Every message with a header row is kept and evaluated: header rows
  have no keys until header sync records them. Otherwise its hits can only
  be messages whose binding's assembly, at the binding's
  `(acquisition_id, parser_target)`, holds the leaf's key in that field
  (`address_key` for `is`, `domain_key` for `domain`), and unbound
  messages whose summary holds it. Its unknowns add
  messages on a source with an unidentified entry in that field, messages
  without an acquisition, unbound messages whose summary is not `ok` or
  below parser 2, and messages bound to an assembly below parser 2. Keys come from
  the reader's address decoder and the strict received-address keys, so a
  stored key matches exactly when the leaf does; an undecodable list is
  unidentified, so its messages are evaluated and still fail as `Corrupt`.
  An invalid binding is no class here: the per-read binding check reports it.
  Coverage also counts scoped messages with an acquisition but no header
  row, binding or summary; a nonzero count stops address leaves driving.
- Unknown classes (M1.6r3b): a candidate is unknown only if one of its
  leaves is, and each leaf kind is unknown only in its own classes. An FTS
  leaf's are its unusable classes (above). An address leaf's are its
  driver unknowns (above) plus every message with a header row.
  `has:attachment` shares the address classes except unidentified
  entries: it decodes no address list, so they cannot make it unknown or
  fail. `size` is unknown only without an acquisition: `byte_length` is
  NOT NULL, and a dangling reference, which foreign keys forbid, is in
  coverage's forbidden count. Flag, tag, note, account, mailbox and date
  leaves are never unknown. The exact unknown count evaluates only scoped
  candidates in the union of its leaves' classes, intersected for a
  driven read with its non-false kept set (matches plus unusable classes,
  above), and seeks them by message; matching counts and hits still read
  every candidate that may be true. Each class needs a proof from this
  snapshot: FTS classes the FTS guards (coverage's counts and the version
  probe), address and attachment classes no summaryless message (above),
  `size` a zero forbidden count. If any class of the tree lacks its proof,
  the count evaluates every scoped, or kept, candidate; a tree no leaf of
  which can be unknown counts none and needs no proof. The restriction
  changes no count. Each candidate whose evaluation can fail as `Corrupt`
  through a decoder the classes anticipate lies in them (an undecodable
  list is unidentified, a malformed mask is not `[]`, header rows are
  included), and invalid bindings fail the read's own check (above).
  Corruption neither covers, such as a completed assembly missing pieces
  its lengths declare, fails only reads that evaluate that candidate, as
  for candidates a driver proves false (above).
- Certain unknowns (M1.6r4c): when every leaf of the tree is an FTS leaf
  and no AND is empty (an empty AND is always true; an empty OR is
  invalid input), a candidate on which every leaf is unknown whatever
  its phrase and mask is unknown, since Kleene AND, OR and NOT keep
  unknown. These are the
  messages without an acquisition, on an unpublished object, or whose
  document's state is neither `indexed` nor `partial`. Under the FTS
  guards, the exact unknown count counts these scoped candidates without
  evaluating them and evaluates only its other candidates (queued
  documents, partial documents and other stored masks); a candidate in
  both counts once. Every driver
  keeps them, so their count needs no kept set. Skipping them changes no
  error: an FTS leaf calls no decoder on them, and the read's binding
  check covers their bindings. Any other tree counts as above.
- Ordered walks (M1.6r3c–d): a page needs its first limit + 1 hits in
  page order, not every hit. A date page walks the scope's rows in date
  order, from its anchor's key for After, Before and Around (each side of
  Around up to its own limit), through an index in that order
  (`d_list_rows_window` for a mailbox, whose rows each still pass the
  lowest-occurrence choice; `d_list_rows_account_by_date` for an account;
  `d_list_rows_by_date` otherwise, 02), evaluates each until the page
  fills and never sorts. A
  full read always walks. A driven read walks, testing each row against
  the drivers' matches before it evaluates it, when its kept set's
  store-wide count (the count the half-scope fallback above reads) is at
  least a sixteenth of coverage's count of the scope: a walked row costs
  about a sixteenth of an evaluated one (seeded 20k archive, M1.6r3), so
  even a walk through the whole scope adds at most what evaluating every
  kept candidate costs. Otherwise it seeks its kept candidates and sorts
  them. A relevance page whose tree has one score leaf (one positive FTS
  leaf), reached from the root through AND only, and no other driving
  leaf streams that leaf's
  matches in FTS5 rank order (`rank MATCH 'bm25(…)'` per statement with
  the weights above, which gives identical score bits), filtered by its
  anchor's key, evaluates each until the page fills, then reads on
  through the last hit's score so ties keep their `occurrence_id` order;
  rows read past the page are dropped, and a later page re-ranks the
  matches and skips to its cursor, re-entering their tie group. A tie run
  longer than the page (a seeded archive's uniform documents share one
  score by the thousand) is completed in `occurrence_id` order instead:
  the page keeps its hits above that score, then walks the scope's
  occurrence order (the score-less walk's index, below) among that
  score's matches, from the key when it holds that score, evaluating
  until the page fills. A
  relevance page with no score leaf orders by `occurrence_id` descending
  alone and walks under the date page's rules, threshold included
  (`occurrence_id` is `d_list_rows`'s rowid: rowid descending, each row
  passing `representative = 1`, for All; `d_list_rows_account_order` for
  an account; `d_list_rows_mailbox_order` for a mailbox). Other relevance
  pages sort every hit. Walks change no hit, order, score, cursor or count. A walk
  evaluates fewer candidates than a sort, so corruption past the page
  fails a first page through its unknown count, which evaluates every
  candidate that can fail and that the read does not skip (above); a
  later page at that generation reuses a count that read succeeded. Id
  reads still evaluate every candidate.
- Search scope (07) selects candidates first. All/Account choose the
  ordinary representative. Mailbox chooses the lowest-id present
  occurrence of each message in that mailbox. An AST `mailbox` node tests
  whether that message has a present occurrence there; it does not change
  the display occurrence, including under OR/NOT. This explicitly refines
  "that mailbox's occurrences" above to one hit per message even when
  a mailbox holds several copies of the same provider message. Different
  logical messages sharing one acquisition still give separate hits.
- Date order is `(sort_date DESC, occurrence_id DESC)`. Relevance is
  `(score ASC, occurrence_id DESC)`: SQLite BM25's smaller score is better.
  For a Boolean tree, sum the weighted BM25 values of matching FTS leaves
  in positive polarity (under an even number of NOTs), once per distinct
  `(column set, token sequence)`. Negated/unknown/nonmatching leaves add
  zero. No positive leaves means score 0. Filter-only hits in a mixed OR
  also score 0; no recency boost or score rounding. Corpus statistics are
  those of the whole current FTS table; scope filters precede result limit,
  not BM25's corpus statistics. Rebuild with unchanged input/version must
  reproduce scores, order and coverage as well as the matching ids.

### Predicate reads (M1.6h)

`sb-store::query::counts(&Transaction, &Query, SearchScope)` executes the
complete checked tree. `SearchScope` is `All`, `Account(Uuid)` or `Mailbox(i64)`;
nonpositive outer mailbox ids are `InvalidInput`, missing outer entities
`NotFound`. `QueryCounts` has private fields and immutable `matching_messages()`
and `excluded_unknown()` u64 getters plus `search_generation()` (stored i64).
Use the existing Store::read transaction boundary, not a public SQL/plan API.

- Keep the scoped source relation, parameters, compiler and callbacks private.
  All/Account choose the ordinary representative; Mailbox chooses its lowest
  present occurrence per message. AST membership never changes that choice.
  Compile all twelve node forms into bound SQL before LIMIT; metadata uses
  the chosen occurrence and authoritative tables, without multiplying rows.
  Aggregate true and final-unknown over every scoped candidate, never a page;
  a candidate a driver proves false counts as neither (M1.6r2), and one no
  leaf can make unknown is not evaluated for the unknown count (M1.6r3b),
  nor is a certain unknown, which it counts (M1.6r4c).
- Validate the outer scope, then read phase, target, generation and counts in
  one snapshot. Reset/enqueue return `Unavailable`, even for an empty scope or
  filter-only query. Standalone coverage and runtime newer-extractor capability
  gates belong to M1.6j. No count cache or paging/ranking surface ships here.
- Bind one escaped quoted phrase built from TextOperand's native tokens in
  fixed column syntax. FTS uses only current-target indexed/partial documents
  with published objects and complete relevant columns, per the rules above.
  No raw MATCH, SQL lower() substitute, Rust post-limit filter or summary FTS
  fallback. Validate relied-on masks against the sorted eight-field vocabulary
  and state/completeness invariants; malformed stored masks are `Corrupt`.
- Complete header rows win for exact address leaves, including known-empty
  NULLs (02). Otherwise require complete parser-version>=2 summaries; legacy1,
  partial/failed/absent summaries are unknown even with retained matches.
  Summary From is only its first mailbox. Both NULL from_addr/from_name mean
  an empty list; otherwise adapt that mailbox as one entry. Name-only recovery
  is unidentifiable. Any unidentifiable entry makes the entire exact leaf
  unknown, even with another retained match; empty known lists are false.
- Reuse the reader's address JSON decoder and typed `Corrupt` policy for bad
  JSON/shapes/types. Reuse the strict modern addr-spec grammar and original
  comparison keys; its 16KiB query-input ceiling is not a received-local limit.
  Complete retained summary metadata remains usable without fetching its raw
  object. Attachment presence still requires a complete summary, including
  when a partial walk retained true; legacy complete attachment metadata is
  unaffected by the address-identity floor.
- Use private fixed-name UTF8/DETERMINISTIC/INNOCUOUS SQLite scalar callbacks
  for address comparison and mask validation (`rusqlite` functions, same pin).
  Keep a query-local typed error relay through execution: abort SQL on decoder
  corruption and return the original `StoreError::Corrupt`; classify other
  native errors normally. Never infer error type from text or fake a native
  corruption code. Freshly prepare and drop owned UDF-bearing statements for
  each registration; never cache them or leak error state into the next query.

Same-slice proof uses real SQLite stores for every leaf and Kleene composition,
all column masks/unknown classes, scope/membership/copies/flags/shared bytes,
literal identifiers/phrases, dates/sizes, malformed/unidentifiable/legacy sources,
and same-source SQL before LIMIT. Actual resources MIME walks prove partial
address/attachment negatives and retained positives unknown, with complete
controls/header precedence. Repeated callback error recovery, real native SQL
failure and a concurrent writer prove typed failures and snapshot consistency.

## Coverage

The core exposes, per account and per mailbox:

- headers synced;
- bodies acquired;
- documents indexed, partial or failed;
- queue length.

The search UI shows coverage whenever it is below 100% for the current
scope.

Coverage's scope counts depend only on scope, search generation and
extractor target, so a reader may reuse them for every read of that scope
at that generation (07, M1.6r2). Every read still checks the scope's
binding validity, at a cost proportional to bindings, and reads the global
index state afresh.

## Acceptance targets (pilot)

On the owner's Mac with 100k messages:

- cached exact search, p95 ≤ 100 ms and p99 ≤ 250 ms during background
  sync;
- new mail searchable within 2 s at p95;
- index rebuild ≤ 15 min.
