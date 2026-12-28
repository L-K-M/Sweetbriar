# M2 — Proton Mail read-only through Sweetbriar's Proton API client

**Revised 2026-11-15 (owner decision):** Sweetbriar implements the Proton
API itself and doesn't depend on Proton Mail Bridge (spec/04-sync-proton,
research/proton-api).

**Revised 2026-12-04 (owner decision):** generic IMAP accounts are in
scope again. M2.5 and M2.6 are un-deferred and run as a core lane on
top of M2.4's merged code; M3.3 adds the generic policy's flags and
M5.3 its filing; M2.18 adds the account setup that reaches them from
the app. Until M2.18 lands the lane is exercised against the fake
server and the Dovecot suite. Sending stays Proton-only.

- **Merged and kept as tested code:** M2.1 and M2.2 (the generic IMAP
  transport), M2.3 (secret store seam, Bridge account setup and sheet)
  and M2.4a–d (provider policy, discovery, header columns, account
  worker, sync pass, IDLE watcher). The secret store, the account worker
  and the pass framework carry over to Proton accounts; the Bridge
  policy and sheet are no longer reached by new accounts (M2.14 removes
  the sheet from the app).
- **Un-deferred 2026-12-04:** M2.5 and M2.6, which are IMAP-specific.
  Their Proton counterparts are M2.15 and M2.16.
- **Cancelled:** M2.8, the real-Bridge CI lane; M2.17 replaces it with
  Proton's own MIT-licensed development server.
- **New:** M2.11–M2.17 below, then M2.7 (adapted) and M2.Q (revised).
  Order: M2.11 → M2.12 → M2.13 → M2.14 (native lane) and M2.15 (core
  lane) in parallel → M2.16 → M2.7; M2.17 may start after M2.15.

**Outcome:** the owner's Proton account syncs read-only through
Sweetbriar's own client: mailboxes, headers, bodies, search, coverage
and account health. No remote changes yet.

**Prerequisite (owner, O6):** a Proton account with Mail. The agent asks
the owner to sign in on this Mac when M2.Q starts; nobody else enters
the owner's credentials.

### M2.1 IMAP crate spike — M, linux

- **Goal:** choose `io-imap` 0.7.1 or `async-imap` 0.12.0 on evidence.
- **Spec:** 01 (Crates: IMAP), 04 (Connections, Bridge facts).
- **Depends on:** M1 complete.
- **Deliverables:**
  - **M2.1a — the permanent fake server (this change):** in
    `sb-test-support`, the scripted fake IMAP server with the
    **Bridge profile** (capabilities without CONDSTORE, NAMESPACE or
    LITERAL+; LIST with `Folders/` and `Labels/` and role attributes;
    the same message in several mailboxes with `X-Pm-Internal-Id`;
    UIDPLUS receipts) and every fault knob (11), with tests for each;
    the raw-UTF-8 ENVELOPE fault fixture (`RAW_UTF8_ENVELOPE`), kept
    public for M2.1b and undecodable by imap-codec;
  - **M2.1b — the crate spike (follows):** a throwaway spike client
    with each crate doing: STARTTLS with a custom verifier, LOGIN,
    CAPABILITY, ID, LIST, EXAMINE,
    `UID FETCH … BODY.PEEK[HEADER.FIELDS (…)]`, `UID FETCH 1:* (FLAGS)`,
    IDLE, and a raw UTF-8 ENVELOPE fault, committed as
    `crates/sb-imap/tests/spike_operations.rs`; the same suite against
    Dovecot (Docker, pinned digest) through `cargo xtask ci --docker`
    and the `dovecot` CI job; a decision note in the PR, plus updates
    to spec/01.
- **Acceptance:**
  - **M2.1a:** every knob and the Bridge profile have tests that fail
    if the behaviour breaks; `cargo test -p sb-test-support` passes;
  - **M2.1b:** the chosen crate passes every spike operation against
    the fake server and Dovecot (Docker, pinned digest); a malformed
    response closes the connection without applying later data; and
    the decision is recorded in spec/01.

### M2.2 IMAP transport — L, linux

- **Goal:** `sb-imap` provides connections and read operations, with
  pinned-certificate TLS.
- **Spec:** 04 (Structure, Connections), 10 (TLS and the Bridge
  certificate).
- **Depends on:** M2.1b.
- **Prerequisite split (2026-11-07):** extract **M2.2a0 Pinned TLS and
  secret primitives (M)** before integrating the connection artifact.
  This keeps its cancellation regression and all existing proof within
  the 1,450-line limit. a0 provides the exact DER SHA-256 pin, the private
  rustls verifier/configuration with validity and handshake-signature
  checks, and the non-cloning redacted password wrapper. Native tests
  cover exact pins, mismatch evidence, validity and secret formatting.
  No socket, credential exchange or complete transport is exposed by a0;
  the following connection, STARTTLS, read and lifecycle artifacts retain
  every deliverable and acceptance check below.

The whole is larger than the size limit, so it runs as four steps,
each with its own PR. Every deliverable and acceptance item is kept;
the provider policies (`proton_bridge`, `generic_imap`) live in
`sb-engine` (module `policy`) (04) and arrive in M2.4.

#### M2.2a1 Implicit pinned-TLS connection — L, linux

- **Goal:** `sb-imap::Connection` sets up an implicit pinned-TLS session.
- **Deliverables:** loopback policy, SHA-256 leaf pin and validity and
  handshake signature checks, strict response gate, greeting, CAPABILITY,
  LOGINDISABLED refusal, LOGIN, post-login CAPABILITY, ID, best-effort
  LOGOUT, typed errors and redacted credentials.
- **Acceptance**, against the fake server:
  - a wrong pin is rejected before LOGIN;
  - a non-loopback host is rejected for the Bridge preset;
  - a malformed response closes the connection and nothing after it is
    delivered;
  - credentials never appear in formatted output (the log-scan test).

#### M2.2a2 STARTTLS and Dovecot setup — L, linux

- **Deliverables:** STARTTLS capability, command and pinned upgrade;
  refusal of trailing plaintext; Dovecot setup wiring.
- **Acceptance**, against the fake server and Dovecot:
  - a missing STARTTLS is rejected before credentials;
  - plaintext injected after the tagged OK is refused;
  - setup, ID and best-effort LOGOUT succeed against Dovecot.

#### M2.2a3 Correlated setup exchanges — M, linux

- **Correctness prerequisite (2026-11-07):** native regressions show the
  pinned sender can replace a LOGIN or CAPABILITY refusal with a later
  tagged OK, and does not check the tag. Before b1, feed setup coroutines
  one complete response at a time and correlate the first tagged reply
  with the encoded command. Keep synchronizing literals, legitimate
  unsolicited updates, cancellation ownership and STARTTLS's stricter
  plaintext boundary. This adds no read observations or provider policy.
- **Acceptance:** native tests reproduce refusal replacement before the
  fix, reject mismatched completions and prevent buffered extra tagged
  replies from authorizing a following command; implicit TLS, STARTTLS,
  LOGIN literals, ID and best-effort LOGOUT still pass the fake server
  and pinned Dovecot suite. Malformed replies and cancelled futures close
  the connection. Run the full local gate and Dovecot suite.

#### M2.2a4 Single decoded setup boundary — L, linux

- **Correctness prerequisite (2026-11-08):** native public probes reproduce
  setup stalls for legal brace-ending greeting text under both implicit TLS
  and STARTTLS. The strict gate proves a complete response, but the pinned
  setup coroutines independently misinterpret its text as a literal. Consume
  validated gate frames directly with the pinned codecs, retaining the
  encoder's actual literal fragments and original response bytes. No text
  rewriting or speculative brace scanning. Preserve first-tag correlation,
  refusals, cancellation-owned sockets, ID and best-effort BYE-first LOGOUT.
  Implicit-TLS PREAUTH skips LOGIN; STARTTLS requires an unauthenticated
  greeting. Every setup exchange retains the 50 MiB resource budget; buffered
  predecessor data cannot supply the new command's response evidence.
- **Acceptance:** native RED then GREEN for brace-ending greetings,
  continuations and tagged setup replies, with coalesced following data kept;
  multiple synchronizing credential literals each require permission. All
  existing fake-server malformed/refusal/tag/cancellation/plaintext tests and
  actual pinned Dovecot setup suites remain required. No credential is sent
  before TLS or after a known fault, and STARTTLS rejects all buffered trailing
  plaintext. Run the full local gate and actual pinned Dovecot suite.

#### M2.2b Read operations — L, linux

- **Split before implementation (2026-11-07):** retain the complete read
  artifact as four bounded PRs. **b0 Strict mailbox-name codec (M)** supplies
  private Unicode/modified-UTF-7 conversion with RFC 3501 section 5.1.3
  vectors, lossless round trips, and rejection of malformed/noncanonical
  encodings instead of replacement characters or aliases. It opens no socket
  and yields no read observation. **b1 Mailbox observations (L)** adds LIST
  and EXAMINE with decoded UTF-8 names and checked epoch fields; **b2 Header,
  UID-set and flag observations (L)** adds the corresponding reads; **b3 Body
  streams (L)** adds bounded literal streaming under the full message budget.
  Every read must correlate its first tagged completion, fail closed on
  malformed/cancelled exchanges, and keep the fake-server and Dovecot
  acceptance below. b1-b3 consume the preceding merged contracts; no provider
  policy or store writes enter this leaf.
- **b1 contract:** `list_mailboxes` and `examine` return owned observations
  together with coalesced reconciliation notices. Buffered pre-command data,
  including a partially received frame, stays under its previous selection
  context and cannot supply a new selection's epoch. Unsolicited data is
  preserved as invalidation evidence, not applied as a row journal. Each new
  selection must supply FLAGS, EXISTS, RECENT, UIDVALIDITY and the tagged
  READ-ONLY code; absent newer optional codes remain explicitly unknown.
  Selection switches first use a correlated UNSELECT barrier when advertised;
  otherwise the transport requires a fresh connection. This excludes old
  in-flight epoch data as well as buffered frames, without CLOSE or EXPUNGE.
  Conflicting epochs and decreasing UIDNEXT are refused. A metadata exchange
  has a bounded response budget; the separate b3 streaming contract is kept.
- **b2 split before implementation (2026-11-07):** **b2a UID inventory and
  flags (L)** precedes **b2b Header observations (L)** so their independent
  wire and coverage proofs stay within the artifact limit. b2a requires an
  explicit UID SEARCH ALL response, distinguishing an empty set from missing
  evidence. Its flag sweep pairs that inventory with UID FETCH 1:* (UID FLAGS),
  keyed only by the UID item, never the FETCH sequence number. Missing flags
  remain unknown; mismatched inventories, unkeyed or repeated FETCH updates
  and mailbox-change hints produce explicit incomplete coverage. These are
  observations, never authority to delete rows. Contradictory or malformed
  epoch evidence closes the session. Buffered data remains a notice under
  the established selection. b2b retains every header-field/literal
  deliverable; b3 retains the full body budget and streaming requirement.
  Both b2 artifacts keep the first-tag, cancellation, fake Bridge profile
  and actual pinned Dovecot checks, with no provider policy or store writes.
  While selected, CAPABILITY refreshes use the same epoch checks and retain
  reconciliation notices for the next read; a refresh cannot hide an epoch
  change from a later UID observation or leave the capability cache stale.
- **b2b prerequisite split (2026-11-07):** **b2b0 Typed metadata limits
  (M)** precedes **b2b1 Header observations (L)**. A valid header batch can
  exceed the metadata budget; callers need a typed resource cause for
  adaptive batching instead of parsing error text or treating it as malformed
  mail. Distinguish frame and aggregate limits, stop on an oversized literal
  announcement or unfinished frame without waiting for its end, and close
  the failed exchange without returning partial observations. Keep the
  existing 50 MiB metadata limits, all tag/cancellation checks and b3's
  separate 100 MB body-stream budget. Native regressions must prove early
  refusal without EOF, persistent failure and the exact size boundary;
  full local CI and the actual pinned Dovecot suites remain required.
- **b2b1 implementation split (2026-11-08):** **b2b1a Header request
  and row validation (L)** supplies the private validated request/command
  factory and pure FETCH-frame builder with complete native codec tests.
  Preserve numeric UID 4294967295 through the pinned codec's automatic
  sequence normalization; the header driver must consume the exact encoder.
  **b2b1b Header command integration (L)** consumes that merged boundary,
  exposes the owned observations through Connection, and owns all fake-server
  and actual Dovecot, epoch/cancellation/old-data and unseen-PEEK proofs below.
  b2b1a code merged in #285; connection and protocol qualification remain.
  The driver must use the exact UID encoder and report reconciliation for
  missing, unavailable or ambiguous rows, without treating a requested
  prefix alone as a mailbox change.
  No wire acceptance is waived; the first artifact opens no socket and its
  types remain private until the connection driver provides their consumer.
- **b2b1 Header-observation contract (2026-11-08):** accept a validated,
  nonempty explicit UID batch of at most 250 and caller-supplied ASCII header
  field names. Fetch UID, FLAGS, INTERNALDATE, RFC822.SIZE and the exact
  BODY.PEEK[HEADER.FIELDS (...)] literal together; no ENVELOPE or provider
  policy enters this leaf. Each row takes all required attributes from one
  FETCH frame, keyed by its UID item even when UID follows the literal.
  Validate the echoed field set (case/order may vary), section and origin.
  Duplicate attributes or wrong echoes fail the exchange without partial
  results. Missing, repeated, unkeyed and unrelated updates produce explicit
  incomplete coverage; never stitch rows across frames. Preserve raw bytes,
  flags, UTC milliseconds and size, distinguishing NIL from real empty bytes.
  Full reads and bounded first-prefix reads return distinct evidence; prefixes
  never imply complete headers and cannot be persisted as complete raw_fields
  by the later Engine. Requested prefixes alone do not imply a mailbox change.
  Keep the selected epoch, first-tag, predecessor-data, cancellation and typed
  50 MiB metadata guards. Full body streams retain their separate 100 MB budget.
  Native proof must include Bridge-profile and actual Dovecot observations,
  correct PEEK encoding and an unseen message remaining unseen after the read,
  UID-after-literal, echo/attribute failures, NIL/empty/prefix, local request
  validation, incomplete batches, epoch/tag/fault/cancellation and old-data
  boundaries. No store writes or checkpoint/deletion authority are added.
- **b3 split before implementation (2026-11-08):** **b3a Bounded body
  response framing (L)** adds a private reader that streams one full
  BODY[] value into an owned unpublished sink, retaining only bounded
  metadata and fixed I/O buffers. Support the exact 100,000,000-byte
  message budget for literal and quoted/escaped UTF-8 values; preserve NIL
  versus empty bytes, reject oversized announcements before payload reads,
  and validate the complete codec-decoded FETCH frame, including a UID
  after its body, the full section, absent origin and duplicate attributes.
  Never interpret body bytes as response framing. Preserve coalesced bytes
  after a frame, retain the 50 MiB metadata bound, and make failure or a
  cancelled read permanently unusable. Native proof includes exact budgets,
  payloads above 50 MiB with bounded writes, fragmentation, UID/echo/tail
  failures, quoting/UTF-8, NIL/empty, I/O/cancellation and coalesced data.
  This prerequisite opens no connection and yields no completed command or
  acquisition authority. **b3b Body command integration (L)** consumes it
  and owns the unpublished sink until the first matching tagged OK and all
  received tail validation succeed. Retain the selected epoch, predecessor
  drain, reconciliation notices, cancellation/socket ownership and typed
  failure semantics, with fake Bridge and actual Dovecot unseen-PEEK proof.
  No partial UID chunk fetch, provider policy, Store or MIME parsing enters
  either artifact; later body acquisition owns publication and coverage.
- **b3b command contract (2026-11-08):** fetch one explicit nonzero UID
  with UID and BODY.PEEK[] through the exact numeric encoder. Return the
  mailbox epoch and UID with complete byte-counted sink evidence, including
  a real empty body, or explicit missing-frame/NIL unavailability; drop an
  unused or failed sink. It must start private and unpublished, and transport
  completion grants no storage durability or publication authority. Keep
  the socket and sink owned by the command future through predecessor drain,
  first matching tagged OK, every epoch check and received-tail validation.
  Charge original framing bytes to the aggregate 50 MiB metadata budget.
  Complete received tail frames supply notices only and must be checked before
  returning the sink; preserve a partial tail for the next predecessor drain.
  Native proof includes fake Bridge exchanges, a payload above 50 MiB,
  exact MAX UID, absence/empty distinctions, early bounds, sink/I/O faults,
  cancellation, tag/epoch/tail and old-data boundaries. Append a seventh
  actual Dovecot suite after the unchanged six: full raw body bytes and
  an unseen message remaining unseen before, after and across reconnect.
- **Goal:** the dialect-free command interface returns the read
  observations.
- Body streaming must support spec/10's 100 MB message budget without
  inheriting setup's 50 MiB response-framing cap; oversized MIME still
  needs partial-parse/coverage evidence, not an endless reconnect loop.
- **Deliverables:**
  - a dialect-free command interface;
  - read operations returning observations (mailbox list, epoch, UID
    sets, header literals, flags, body literals as streams).
- **Acceptance**, against the fake server and Dovecot:
  - each observation is returned from the fake server's Bridge profile
    and from the container.

#### M2.2c IDLE, timeouts and reconnect — L, linux

- **Split before implementation (2026-11-08):** **c1 Operation deadlines
  (L)** bounds each TCP/TLS/greeting/setup/metadata exchange at 30 s and
  each full-body command at 120 s, including predecessor drain and sink
  writes. Large body deadlines extend from the original start using a
  monotonic bounded size hint: 120 s through 1 MiB, plus one second per
  additional 256 KiB, capped by the 100,000,000-byte body limit. Progress
  never renews the start time. A timeout is typed, drops the owned socket
  and unpublished sink, and returns no partial observation; local request
  refusals remain local. Native virtual-clock and fake Bridge proofs cover
  setup, selected commands, body scaling, pending sinks, predecessor waits,
  completion and cancellation. Append an actual Dovecot timeout/reconnect
  witness after the unchanged seven suites, retaining unseen PEEK behavior.
  This slice closes timed-out sessions; reconnection policy follows in c3.
  **c2a Bounded notice and received-frame primitives (S)** precedes the
  watcher after the complete c2 implementation and proof measured 1,454
  gross lines. Return stable indices into the existing bounded per-exchange
  notice cache so repeated triggers can borrow one mailbox name. Expose
  the Gate's complete received unsolicited queue without waiting on a
  partial tail, sharing the checks with the existing body-tail handoff.
  Include native long-name cache and complete/partial queue proof plus all
  existing malformed/illegal-tail cases. No public watcher or protocol
  authority is introduced here; no proof is cut to fit.
  **c2b Correlated IDLE watcher (L)** consumes c1/c2a, retaining epoch, tag,
  received-tail and cancellation checks through continuation, DONE and
  matched completion; renew at 25 min with virtual-clock and actual
  Dovecot proof. The selected-only watcher owns its wire through all rounds,
  emits borrowed ready/notice events, and retains only a bounded notice
  cache, without cloning long mailbox names on every update. Readiness
  follows a validated continuation and already-received tail. A graceful
  stop sends DONE only after continuation, then awaits the matching OK;
  dropping the watcher closes the wire. Entry and exit waits each use c1's
  30 s deadline, including predecessor completion. Check all known frames
  and epochs before new IDLE/DONE writes; retain incomplete post-OK tails
  for the next pre-command drain. Reject unsupported IDLE locally. Keep
  RFC 2177's continuation/DONE boundary and renew at 25 min, never the
  dependency's 29-second default. Append a ninth actual Dovecot renewal,
  graceful-stop, connection-reuse and unseen witness after the unchanged
  eight suites. Fake/duplex proof includes wrong/early/duplicate tags and
  continuations, before/after-DONE updates, epochs, partial predecessors,
  both deadline waits, cancellation and bounded floods.
  **c3 Reconnect/backoff (L)** consumes c1/c2 through an
  owned connector boundary, with exponential 1 s to 5 min backoff,
  cancellation, reset on success and explicit retryable versus paused
  failures. The owned `Connector` returns a borrowing boxed Send future;
  each attempt obtains fresh credentials and owns its socket until completion
  or drop. `Reconnector::retry` consumes a failed operation, waits 1 s before
  its first new attempt, doubles to 5 min, and resets only after success.
  Retry closed sessions, deadlines and transient network I/O kinds; pause
  certificate/authentication/configuration, protocol, resource and unknown
  failures for caller action. A ready stop prevents even a connector call;
  cancellation during a wait or connect drops the attempt before returning.
  Report borrowed typed causes and delays without retaining credentials or
  parsing error strings. Native proof owns the complete delay/cap/reset and
  drop schedule, pause matrix, real TLS timeout-to-fresh-session path, and a
  tenth actual Dovecot reconnect/PEEK/unseen witness after the unchanged nine.
  Budget 1,250 gross: driver/API 220, native proof 720, Dovecot/runner 140,
  prose/reserve 170; split before exceeding 1,450 with all proof.
  Do not retain or clone credentials for retries, silently accept
  certificates or add provider mutation policy. Each artifact includes its
  complete native proof within 1,450 changed lines; split again before
  exceeding it. Account/worker integration remains in the following steps.

- **Goal:** the connection stays live and recovers.
- **Deliverables:**
  - an IDLE watcher (renewed at 25 min);
  - timeouts and backoff (30 s per command, 120 s per body fetch,
    scaled for large literals; reconnects back off exponentially, 1 s
    to 5 min).
- **Acceptance**, against the fake server and Dovecot:
  - command timeouts trigger a reconnect;
  - IDLE is renewed at 25 min (virtual clock).

### M2.3 Bridge account setup and secrets — M, linux + macos-ci + owner

- **Goal:** add a Bridge account with its credentials stored in the
  platform secret store and its certificate pinned.
- **Spec:** 02 (`accounts`, `imap_endpoints`, `identities`), 10
  (Credentials, TLS), 07 (`add_bridge_account`).
- **Depends on:** M2.2.
- **Deliverables:**
  - `sb-platform::SecretStore`: `keyring-core` with the Apple
    `protected` store on macOS and Secret Service on Linux, plus a fake
    store for tests;
  - `add_bridge_account`: probe the endpoint, import `cert.pem` or
    confirm the fingerprint, verify login, store the credential by
    reference, create identities;
  - the macOS onboarding sheet: Bridge instructions with host and ports
    prefilled, username, Bridge password, certificate import, test
    connection.
- **Acceptance:**
  - setup against the fake server stores no secret in SQLite (schema
    test plus log scan);
  - a Keychain error pauses rather than deletes (fault test with the
    fake store);
  - **owner (O6):** adding the real Bridge account succeeds;
  - **data-protection Keychain:** the `protected` store needs an
    entitlement-signed app. With ad-hoc builds this may fail with
    `-34018`. If it does, the step falls back to the file-based Keychain
    item **for the pilot only**, flagged in Settings, until O8 provides
    a signing identity. Record which happened.

### M2.4 Discovery and header sync — L, linux

- **Goal:** mailboxes and headers sync with checkpoints, grouped into
  logical messages by `X-Pm-Internal-Id`.
- **Spec:** 04 (Sync loop steps 1–3 and 8, Account states), 02
  (`message_headers`, occurrences).
- **Depends on:** M2.3.
- **Deliverables:**
  - engine per-account tasks (IDLE watcher, worker);
  - mailbox discovery and mapping (kinds and roles: Starred `flagged`,
    All Mail `all`, Scheduled `virtual` without a role);
  - header batches with `uidnext` checkpoints in one transaction;
  - the provider policy modules (`sb_engine::policy::proton_bridge`,
    `generic_imap`) with their mailbox mapping and grouping rules; later
    steps add their mutation rules;
  - logical message grouping with evidence;
  - account state transitions.
- **Acceptance:**
  - **UID reuse:** the old occurrence becomes `superseded` and the new
    one is inserted;
  - `message_headers` persists the header literal and parsed fields,
    including `Delivered-To` and `X-Original-To`, in the batch's
    transaction;
  - crash cuts during header batches resume without gaps or
    duplicates;
  - M1.8's restore test now also stops an active account worker before
    the swap;
  - schema-level cross-account rejection: inserting an occurrence whose
    message belongs to another account fails.

### M2.5 Flag sweep, inventory, breaker and epochs — L, linux

- **Goal:** flags converge, disappearances are confirmed safely, and
  epoch changes and mass disappearances stop for review.
- **Spec:** 04 (Sync loop steps 5–7, Epoch changes, The breaker).
- **Depends on:** M2.4.
- **Deliverables:**
  - the worker takes its policy from the account's provider
    (`proton_bridge` or `generic_imap`), so a generic account syncs
    under its own dialect;
  - the flag sweep; inventory with `vanish_pending` and `vanished`;
  - the Proton identity re-check (step 7, `proton_bridge` only);
  - the breaker with `breaker_events`;
  - epoch-change handling with quarantine.
- **Acceptance:**
  - a proptest model against an in-memory IMAP model with random
    sequences of server changes (new, flag change, move between
    mailboxes, expunge, epoch change, disconnects) converges to the
    model's state;
  - an occurrence never vanishes on an incomplete observation;
  - the breaker opens on the default thresholds;
  - **UID reused below `uidnext`:** with UIDNEXT and flags unchanged and
    A's body already acquired, the identity re-check finds B at A's UID,
    supersedes A and inserts B, with no mutation or body fetch;
  - an epoch change quarantines targeting intents (inserted directly in
    the test).
- **Split (2026-12-04):** the step is estimated at about 2,500 changed
  lines (tests included), so it lands as three PRs, each keeping its
  own acceptance checks:
  - M2.5a (measured about 800): the worker's policy from the account's
    provider, and the flag sweep (step 5) with the flag-conflict rule.
    Acceptance: a later pass converges the flags the server changed,
    and a pending local intent keeps its flag;
  - M2.5b (about 900): the inventory (step 6) with `vanish_pending`
    and `vanished`, and the breaker with `breaker_events`. Acceptance:
    an occurrence never vanishes on an incomplete observation, and the
    breaker opens on the default thresholds;
  - M2.5c (measured about 1,100): epoch changes with quarantine, the
    identity re-check (step 7) and the proptest model over the whole
    step. Acceptance: the UID-reuse and epoch-quarantine checks above,
    and the model converging.

### M2.6 Body acquisition and coverage — M, linux

- **Goal:** bodies download once per logical message, and coverage and
  recovery are queryable.
- **Spec:** 04 (Sync loop step 4, Epoch changes: Recovery), 06
  (Coverage).
- **Depends on:** M2.5.
- **Deliverables:**
  - the body queue (opened messages first, then newest) using
    `BODY.PEEK[]`, publish, link and index;
  - `coverage()`;
  - the "Recovery: messages no longer on the server" list (`epoch_stale`,
    `vanished` and `superseded` occurrences with no present
    counterpart, each with its reason); a message all of whose
    occurrences were superseded keeps its body, tags and notes there.
- **Acceptance:**
  - a message in INBOX plus two labels is fetched exactly once (fake
    server counts fetches);
  - **UID reuse between header and body fetch:** message B's body,
    fetched at A's old UID, is never attached to A's logical message;
  - the body-attach identity check per policy: on the Bridge profile a
    different `X-Pm-Internal-Id` is refused; on Dovecot a body whose
    `Message-ID` differs from `message_headers` is refused;
  - with headers but no body, `from:` `is`/`domain` predicates match
    from `message_headers`, and `contains` and `text` count the message
    as unknown, also under negation;
  - complete header rows preserve 02/06's absent-versus-unidentifiable JSON
    convention; a present invalid field cannot become a known-empty NULL;
  - reading never sends `\Seen` (command trace);
  - coverage numbers match fixture expectations.

### M2.11 Proton transport and SRP sign-in — L, linux

- **Goal:** the `sb-proton` crate signs in to the fake Proton server and
  keeps a session, with honest identity and paced, bounded traffic.
- **Spec:** 04-sync-proton (Facts, Sign-in steps 1–3, Connections and
  pacing), 10 (The Proton API), 01 (Crates: HTTP, Proton auth), 11 (The
  fake Proton API server).
- **Depends on:** spec revision (this PR).
- **Deliverables:**
  - `sb-proton` at L5 in `layers.toml`; `hyper` client over
    `tokio-rustls` with the platform verifier; the honest headers;
    per-account pacing, timeouts, `Retry-After` and backoff; the
    response-code table with citations;
  - SRP sign-in with `proton-srp` (modulus signature, server proof),
    2FA TOTP, human-verification and mailbox-password challenges,
    FIDO2-only refusal, refresh and logout;
  - the fake server's auth half in `sb-test-support`;
  - `deny.toml`: the new crates, the `rsa` advisory exception with its
    reasoning, licence clarifications; regenerated notices.
- **Split** (over the PR size limit as one): **M2.11a1** the HTTP
  transport (client, pacing, response codes, the fake's generic half,
  dependencies); **M2.11a2** SRP sign-in, refresh and logout with the
  fake's auth routes (other challenges are a typed refusal);
  **M2.11b** the 2FA, human-verification and mailbox-password
  challenges and the FIDO2-only refusal.
- **Acceptance:**
  - a wrong modulus signature or server proof aborts before any token
    is used;
  - every request the fake sees carries `x-pm-appversion: Other` and the
    Sweetbriar user agent;
  - 429 and 503 honour `Retry-After`; no more than two requests are in
    flight per account (request log);
  - each challenge and refusal maps as 07 says; no secret appears in
    logs (redaction scan);
  - `cargo deny` passes.

### M2.12 Keys and addresses — L, linux

- **Goal:** a signed-in session unlocks the user's keys in memory and
  lists addresses as identities.
- **Spec:** 04-sync-proton (Sign-in: keys, identities; Restore on start),
  10 (Proton private keys).
- **Depends on:** M2.11.
- **Deliverables:** salts and the key passphrase; user and address key
  unlocking (token-encrypted and legacy) with `proton-crypto-account`
  and `proton-crypto`'s `rustpgp` feature; address listing; message and attachment
  decryption primitives used by M2.16; the fake server's keys,
  addresses and encrypted fixtures, generated by a committed script.
- **Acceptance:** a key that fails to unlock is reported without failing
  the sign-in unless none unlock; decrypted key material is zeroized on
  drop (test with an observable buffer); a restored session unlocks
  keys without the password; damaged ciphertext is a typed failure.

### M2.13 Proton accounts in the core — L, linux

- **Goal:** the sign-in conversation creates a Proton account through
  the public API, durably and idempotently.
- **Spec:** 02 (Proton accounts, Migrations), 07 (Proton sign-in), 04-sync-proton
  (Sign-in, Disconnect).
- **Depends on:** M2.12.
- **Deliverables:** the Proton migration (moving 02's pending blocks
  into SQL, rebuilding `accounts`, `acquisition_sources` and `intents`,
  and the first `VACUUM INTO` snapshot); `begin_proton_sign_in`,
  `continue_proton_sign_in` and `cancel_proton_sign_in` through engine
  and service; the secret item; session restore on start; disconnect
  revoking the session.
- **Split** (over the PR size limit as one): **M2.13a** the Proton
  migration with the store's `proton_accounts` and
  `proton_body_failures` accessors (the migration and drift checks
  below); **M2.13b**, on M2.12, the sign-in conversation through engine
  and service, the secret item, restore on start and disconnect (the
  other checks). M2.13b is split again (1,566 lines measured): **M2.13b1**
  a new account's conversation through engine and service, idempotency
  and the secret item; **M2.13b2** an existing account's session: sign
  in again (and another Proton user refused), restore, disconnect.
- **Acceptance:** nothing is stored before `Complete` (schema and secret
  store inspected after each refusal); a repeated idempotency key
  answers the receipt without contacting the fake; signing in as
  another Proton user is refused; the migration keeps every row and id
  and the drift test passes; a secret-store failure leaves the account
  `needs_attention`, never deleted.

### M2.14 Sign-in sheet — M, macos-ci

- **Goal:** the owner can add a Proton account from the app.
- **Spec:** 08 (Proton sign-in), 07 (FFI), 10 (Human verification).
- **Depends on:** M2.13.
- **Deliverables:** FFI exports and Swift bridge types for the
  conversation; the sheet with its steps, the risk note and inline
  refusals; the human-verification `WKWebView` child sheet; "Sign in
  again"; File → Add Proton Account…, with the Bridge sheet removed from
  the menu.
- **Split** (over the PR size limit as one): **M2.14a** the FFI
  exports and the bridge's sign-in model; **M2.14b** the sheet, the
  human-verification web view, "Sign in again" and the menu.
- **Acceptance:** native tests drive each step against a fake Proton
  sign-in source; secure fields are cleared after each step; the web view is
  non-persistent and refuses other hosts (unit-tested navigation
  policy).

### M2.15 Bootstrap, events and refresh — L, linux

- **Goal:** labels and message metadata sync with checkpoints, follow
  the events stream, and survive refreshes.
- **Spec:** 04-sync-proton (Mailbox mapping, Sync loop steps 1–2,
  Refresh, The breaker, Coverage), 02 (Proton occurrences).
- **Depends on:** M2.13.
- **Deliverables:** the `proton_api` policy; the account worker driving
  `sb-proton` for Proton accounts; bootstrap listing with page
  checkpoints; event polling and application; refresh handling;
  Proton's breaker classes; the coverage counts.
- **Split** (over the PR size limit as one): **M2.15a** the transport's
  read calls (labels, message pages, counts, events) and the fake
  server's support; **M2.15b** the `proton_api` policy, label mapping,
  the account worker's bootstrap listing with page checkpoints and
  coverage; **M2.15c** events application, Refresh, the breaker classes
  and the proptest model. M2.15b is split again (1,596 lines measured
  for the store writes, keyset listing and metadata mapping alone,
  before the policy and the worker): **M2.15b1** the store's bootstrap
  writes, that is label reconciliation by label id, page commits with
  their checkpoint, finishing with Proton's per-label totals (migration
  29) and the coverage read; **M2.15b2** keyset listing in the
  transport and the fake server, the metadata mapping, the `proton_api`
  policy and the account worker's bootstrap. M2.15c is split again
  (the breaker exists only as its table, so it is new code):
  **M2.15c1** event polling and application: message changes, labels
  and deletes applied with the cursor (long responses in chunks), the
  `Refresh` bit running the bootstrap again, and the worker following
  the events after it. Until M2.15c2 a delete only withholds the
  message's occurrences as `vanish_pending`, and until M2.7b reports the
  app's activity the worker polls at the 2-minute cadence;
  **M2.15c2** the breaker: Proton's classes for deletes, the
  thresholds and `breaker_events`, the pause, Accept, Keep and
  `cleared`, and `resolve_breaker_event` (the Activity window shows
  events in M2.7; the Explained class waits for M3's Proton intents);
  **M2.15c3** the rest of Refresh (`vanish_pending` after
  a complete listing, confirmed by a second one or a delete event, and
  `epoch_change`); **M2.15c4** address and user events refreshing
  identities and keys, and the proptest model. M2.15c4 is split again
  (the model is its own suite): **M2.15c4a** address, user and key
  events, the keys unlocked again with the passphrase kept in memory
  and the identities refreshed; **M2.15c4b** the proptest model.
- **Acceptance:** a proptest model of server changes (new, label
  changes, deletes, refreshes, disconnects) converges to the model's
  state; crash cuts during listing and event batches resume without
  gaps or duplicates; a cursor read before listing loses no change made
  during it; a mass delete opens the breaker; retention deletes don't;
  the one-current-occurrence invariant holds.

### M2.16 Bodies, decryption and reconstruction — L, linux

- **Goal:** bodies download once per message, decrypt, and become
  deterministic originals that search and the reader use.
- **Spec:** 04-sync-proton (Sync loop step 3, Reconstruction), 02
  (`proton_fetch`, `proton_body_failures`), 06 (Coverage).
- **Depends on:** M2.15.
- **Deliverables:** the body queue; `sb_mime::reconstruct` with its
  fixtures; acquisition, header refresh and search queueing; decryption
  failures and their retry on key change.
- **Split** (over the PR size limit as one; estimated 1,200 lines for
  the reconstruction, the transport's full-message and attachment
  reads and the fake server's support, and about 1,400 more for the
  store writes and the worker's queue): **M2.16a** `sb_mime::
  reconstruct` with its fixtures and the determinism proptest, the
  transport's `GET /mail/v4/messages/{id}` and attachment download,
  and the fake server's bodies and attachments (the first two checks;
  measured at 1,666 lines, it lands as **M2.16a1**, the reconstruction,
  and **M2.16a2**, the transport's reads and the fake server);
  **M2.16b** the store's body writes: the `proton_fetch` acquisition
  linked to the logical message, `message_headers` refreshed from the
  stored header block, search queueing, `proton_body_failures` and
  the queue's order (opened first, then newest); **M2.16c** the
  worker's body queue, decryption failures and their retry on key
  change (the last three checks); **M2.16d** the metadata re-read
  after a refused response (spec/04 step 3), which needs a by-id
  metadata read whose wire shape research `mail-sync.md` §3 leaves
  unverified. M2.16d also adds the transport's by-id metadata read,
  which M3.1's live target check reuses.
- **Acceptance:** the same parts always give the same bytes (proptest);
  each fixture shape reconstructs and parses back to the same structure;
  a message in three labels is fetched once (request log); a wrong id
  in a response is refused; reading sends no mutation.

### M2.17 `go-proton-api` lane — M, linux (nightly)

- **Goal:** run the read-only sync suite against Proton's own
  development server.
- **Spec:** 11 (The fake Proton API server: the lane).
- **Depends on:** M2.15 (bodies once M2.16 lands).
- **Deliverables:** a CI-only directory with the pinned `go-proton-api`
  commit and a small Go driver (MIT) that seeds users and messages; the
  nightly job; the documented differences from production.
- **Acceptance:** the lane runs green and records a dated artifact.

### M2.18 Generic IMAP account setup — M, linux + macos-ci

- **Goal:** add a generic IMAP account from the app, with its
  credential in the platform secret store and the platform verifier for
  TLS (spec/10 "Generic IMAP").
- **Spec:** 02 (`accounts`, `imap_endpoints`), 07 (`add_imap_account`),
  10 (Credentials, TLS and the Bridge certificate), 04 (Connections,
  Compatibility ledger).
- **Depends on:** M2.4, M2.5.
- **Deliverables:**
  - `add_imap_account`: host, port, security (`tls` or `starttls`),
    username and password; the password goes to the secret store by
    reference, and no secret reaches SQLite (schema test plus log
    scan);
  - the connection path of a `generic_imap` endpoint: the stored host,
    `HostPolicy::Any` and the platform verifier instead of a pin; a
    certificate error is never accepted silently;
  - the compatibility ledger's first baseline (capabilities and mailbox
    roles) recorded at setup;
  - the macOS sheet: host, port, security, username, password and a
    test connection.
- **Acceptance:**
  - against the fake server and Dovecot, setup succeeds and the account
    syncs under `generic_imap`; a wrong password or an untrusted
    certificate ends setup with an explanation and stores no secret;
  - a Bridge account keeps its pin and its loopback-only policy;
  - the log-scan test shows no credential in formatted output.

### M2.19 Import IMAP account settings (native, macos-ci)

- **Goal:** reuse account settings from MailMaven and Apple Mail.
  MailMaven's Microsoft 365 accounts lead to the Graph sign-in.
- **Spec:** 08 (Importing account settings), 10 (Credentials).
- **Depends on:** M2.18.
- **Deliverables:** native settings readers, preview and handoff to
  the IMAP sheet through File and Settings.
- **Acceptance:** synthetic tests cover both formats, filtering, errors,
  duplicate addresses, the password-free handoff and explicit submission.
  Test menu write admission. Manually check source choice, preview, Back,
  Cancel and the editable form with a synthetic backup. Live client
  compatibility and login are separate owner qualification.

### M2.7 Account health and the Activity window — L, linux + macos-ci

- **Goal:** accounts can be managed and repaired, and their health is
  visible in the app.
- **Spec:** 04-sync-proton (Account states and health, the breaker's
  Recovery note), 07 (Account management, `account_health`, `intents`,
  `recovery`, `diagnostics_package`, `subscribe_new_mail`), 08
  (Activity / account health window, Settings), 10 (diagnostics,
  notifications), 02 (`accounts.restore_pending`,
  `notifications.previews`), 03 (Restore steps 4 and 5).
- **Depends on:** M2.16 (revised 2026-11-15; was M2.6).
- **Split (2026-11-18):** a survey of the code measured the step at
  about 4,500 to 5,500 changed lines, so it lands as five PRs in this
  order; M2.7d and M2.7e may run in parallel once their cores merge.
  The plan's earlier `health()` deliverable is `account_health()`:
  spec/07's `health()` is the store's integrity, delivered by M1.8h5b2.
  Intent actions (`release_intents`, `cancel_intents`) stay with M3.1;
  `retarget_intent` is needed only by IMAP epoch changes (later).

#### M2.7a Account commands — linux

- **Deliverables:** `update_account`, `pause_account`, `resume_account`
  and `disconnect_account` with idempotency keys and receipts (07),
  through store, engine, service and FFI with regenerated bindings;
  per-account worker stop and start; launch skips paused accounts; and
  the reconcile `restore_pending` triggers when the account next
  becomes active, by resume or by signing in again (03 step 5; a
  Proton account restarts with the bootstrap). The migration adding
  `restore_pending`, set by a restore on every account other than the
  local archive (pausing only `active` ones), lands with the spec PR,
  since the spec's schema and the migrated one must agree.
- **Split (2026-11-18):** the implementation measured about 1,570
  changed lines without the generated bindings, over the 1,450 limit,
  so it lands as M2.7a1, the commands, worker stop and start, launch
  skips and the reconcile through store and engine (about 1,150), and
  M2.7a2, their service and FFI exports with regenerated bindings, the
  bridge's disconnect call site and the tests against the fake (about
  430).
- **Acceptance:** pausing stops the account's requests to the fake
  before the receipt and survives a reopen; resuming a restored IMAP
  account clears its cursors and a restored Proton account
  bootstraps without losing tags, notes or bodies; repeated keys answer
  the stored receipt; signing in again keeps the account's UUID and
  data.

#### M2.7b Account health core — linux

- **Deliverables:** `account_health()` and `subscribe_account_health()`
  (state, condition by 04-sync-proton's table, retry times from the
  worker, open breaker events, coverage, last sync time);
  `resolve_breaker_event` with a key and receipt, exported over FFI;
  `set_app_active` and the 30-second active cadence it selects
  (M2.15c1); the worker recording refusals in `diagnostics_json` with
  Proton's numeric code, and setting `needs_attention` for human
  verification and refused app identity.
- **Acceptance:** each row of 04-sync-proton's table is produced by a
  fake fault; Accept and Keep leave the event `accepted` or `kept`
  through the FFI surface, and an event whose messages reappear becomes
  `cleared`; the active signal changes the poll interval.
- **Split (2026-11-19):** the step lands as M2.7b1, the signals the
  health query reads: `resolve_breaker_event`'s key and FFI export,
  `set_app_active` and its cadence, and the worker's refusal
  diagnostics and `needs_attention` (about 1,120 changed lines without
  the generated bindings); and M2.7b2, `account_health()` and
  `subscribe_account_health()` over them, with the table's rows from
  fake faults. Together they were estimated past the 1,450-line limit.

#### M2.7c Intents, Recovery and diagnostics core — linux

- **Deliverables:** `intents(filter)`, `recovery(account_id?)` and
  `diagnostics_package()` through service and FFI; the package's
  content and redaction (10); `subscribe_new_mail` fed by the event
  loop's Inbox arrivals only; the `notifications.previews` setting.
- **Acceptance:** the diagnostics package contains no secret, address
  or subject (log-scan test, 10); a bootstrap and a resumed account's
  resync emit no new mail; the Recovery list holds a message whose last
  occurrence vanished and drops it when the message reappears.
- **Split (2026-11-19):** `intents` and `recovery` through store,
  engine, service and FFI measured 2,752 changed lines, so the step
  lands as four PRs:
  - M2.7c1: `intents(filter)` through store, engine and service,
    with spec/02's payload shapes (about 1,300 lines);
  - M2.7c2: `recovery(account_id?)` through the same layers (about
    930);
  - M2.7c3: both queries' FFI exports and regenerated bindings
    (about 530);
  - M2.7c4a: `subscribe_new_mail` and the `notifications.previews`
    setting through engine, service and FFI (847 lines, so it splits
    from the package);
  - M2.7c4b: `diagnostics_package()` and its log-scan test.
  M2.7c1 to M2.7c3 follow one another; M2.7c4a needs only M2.7b2, and
  M2.7c4b follows the rest. M2.7c2 carries the Recovery acceptance,
  M2.7c4a the new-mail one and M2.7c4b the diagnostics one.

#### M2.7d Activity window — macos-ci

- **Deliverables:** the Activity window (08): per-account state and
  condition with "Sign in again", coverage, breaker events with Accept
  and Keep, parked and quarantined intents (read only until M3.1), the
  Recovery list; the Window menu item; the sidebar's health row
  (`SidebarViewController`); `set_app_active` from the app's
  activation notifications.
- **Acceptance:** breaker Accept and Keep work end to end (UI test with
  the fake), leaving the event `accepted` or `kept`.
- **Split (2026-11-19):** the bridge and model halves alone measured
  1,597 changed lines, so the step lands as three PRs:
  - M2.7d1a: the bridge's account-health, intents and Recovery types
    and their `CoreBridge` calls, with a real-core test of breaker
    Accept and Keep over FFI (about 640 lines);
  - M2.7d1b: the Activity model and its spec/04 strings over a fake
    source (about 960);
  - M2.7d2: the window, its Window menu item, the sidebar's health
    row, `set_app_active` and the UI acceptance.
  The PRs follow one another in order.

#### M2.7e Account settings, diagnostics and notifications — macos-ci

- **Deliverables:** Settings → Accounts (rename, pause and resume,
  disconnect with confirmation, sign in again, notification previews);
  diagnostics preview and save through a save panel; new-mail
  notifications through `UNUserNotificationCenter`, naming the account
  in text, with sender and subject only when previews are on.
- **Acceptance:** UI tests rename and pause an account and show the
  diagnostics preview; a notification's text without previews holds no
  sender or subject (unit test on the formatter).
- **Split (2026-11-20):** the step lands as two PRs, following one
  another:
  - M2.7e1: Settings → Accounts (rename, pause and resume, disconnect
    with confirmation, sign in again) and the notification previews
    toggle, with the rename-and-pause UI test (about 900 changed
    lines; with the diagnostics window and notifications the step
    would pass the 1,450-line limit);
  - M2.7e2: the diagnostics preview and save panel, new-mail
    notifications through `UNUserNotificationCenter`, and the
    notification formatter unit test.

### M2.8 Real-Bridge CI lane — cancelled 2026-11-15 (replaced by M2.17)

Not built. It would have run the engine against a pinned GPL Bridge
checkout with Proton's mock API; the app no longer talks to Bridge, so
M2.17 runs the same idea against `go-proton-api`'s server instead. Do
not start this step.

### M2.Q Qualification (read-only)

Agent-run on the owner's Mac (plan/README.md), recorded in
`plan/qualification/M2.md` with counts and pass/fail only. The owner
signs in; the agent never handles the owner's password.

1. **Sign-in and lifecycle:** sign-in with the account's real 2FA;
   relaunch restores the session without the password; sleep and wake,
   network loss and offline reading; "Sign in again" after revoking the
   session from Proton's web settings.
2. **Identity and refusals:** Proton accepts `Other`; any human
   verification is completed in the sheet; the diagnostics export
   records Proton's codes, redacted.
3. **Coverage:** local per-folder and per-label totals equal Proton's
   counts; a known message in a folder, two labels, Starred and All
   Mail is one logical message with five occurrences.
4. **Refresh:** if Proton sends one during the period, the account
   resyncs without losing local data and its occurrences match
   Proton's again (observed, not provoked).
5. **MIME:** reconstructed PGP-signed, encrypted, HTML with CID, nested
   and bad-charset messages open in the reader and parse.
6. **Pacing and performance:** request rate within 04-sync-proton's
   limits over the initial sync (request log); time to first inbox,
   headers complete, bodies complete, RAM and disk, and new-mail latency
   at p50 and p95.

