# Sweetbriar, analysis backlog

The open findings from every review pass, one section per finding,
ordered by severity (blocking, important, nice-to-have) and within a
severity by focus area: bugs, general issues, performance, missing
features, visual and layout, usability, aesthetics and theming, ideas.
Each entry names the file and line, or a reproducible symptom, and the
suggested fix, so an agent can pick it up cold. Line numbers were
checked on the commit the pass reviewed; confirm them on your branch.

An entry leaves this file once its change is merged to `main` or open as
a pull request; `git log` and the PR list hold that history. The
verified non-bugs and the notes for agents at the end are kept so later
passes don't redo the work.

Sources: the full review of `19fde48e` (2026-11-26) and its further
passes (opencode, synthetic-mail, friendly-wasp, LongCat), the Opus
review of `2ab99fe0` (2026-12-01), and the Longcat1 pass of `2ab99fe0`
(2026-12-01). The Opus review read the code and drove a Debug build over
a 240-message synthetic import in Dark Mode; the Longcat1 pass built
the app and ran the app-hosted suites, and its findings are open as PRs
#632, #633, #636, #637, #640, #642, #646, #648 and #651.

No blocking finding is open: the one the Opus review found, cargo-deny
failing every PR on RUSTSEC-2026-0620, is PR #635.

---

## Important

### HTML-derived text joins adjacent blocks into one word

Bugs — important

HTML-only list snippets join adjacent headings, divs, list items or
table cells into one word, and the same `html_to_text` conversion feeds
the plain-text rendition. Seen live: a newsletter's `<h2>This week</h2>`
followed by a paragraph shows "This weekCovers …" in the list. The
full-message and extent snippet paths differ, so both need the fix.
Files: `crates/sb-mime/src/lib.rs:138` (summary),
`crates/sb-mime/src/extract.rs:142` (extent snippet),
`crates/sb-mime/src/rendition.rs:218` (plain rendition),
`crates/sb-mime/src/search_document/html.rs` (search text walker, which
already gets this right).

Fix: Use block-aware HTML extraction that preserves inline adjacency,
decodes HTML5 legacy entities and keeps the byte and resource limits.
Test minified headings, nested lists and tables, inline spans, Unicode,
malformed HTML, and full versus partial input. Decide separately whether
stored snippets are rebuilt. Consider preferring authored text over
quoted replies and signatures, with a fallback.

### A selection keeps ids that have left the list

Bugs — important

`AppKitPrototypeList.swift:269` (`restoreSelection`) drops ids that are
absent from the new index from the table, but not from
`selectedOccurrenceIDs`, which the command path reads. Until
reconciliation finishes, `perform(.open)` can open a message that has
left the list, and filing commands refuse with a spurious "list
changed". `model.onSelectionChanged` now corrects the property once
`reconcileSelection` lands, so the window is the interval between the
index change and that reconciliation.

Fix: Assign the mapped id set in `restoreSelection`, and test an index
change that removes a selected row before reconciliation lands.

### Mark as Read and Star disable for a selection whose rows aren't cached

Bugs — important

`flagTargets` and `flagWindowSelection`
(`apps/macos/Sweetbriar/MainWindowController.swift:681`) validate against
`ListWindowModel.row(at:)`, which answers only for the three cached
pages. A shift-click across pages, or Select All followed by scrolling,
leaves selected ids uncached. Both commands then disable with no
explanation, and the whole-window path needs `row(at: 0)`, which is gone
once page 0 is evicted. `ListWindowModel.applyVisibility` derives its
wanted pages from the visible range only, and `reconcileSelection`
discards the row it looked up, so a selection held by occurrence id can
point at pages that are never requested. spec/08 disables these commands
only for local-archive rows or selections over 1,000 rows.

Fix: Decide enablement from the selection's ids or its window token,
not from cached rows. Either make paging selection-aware, or give the
flag commands an async account query like `filingSelection`'s. A
mailbox window's rows all belong to one account, so its uncached
selection can be enabled from the mailbox; a mixed window needs the
core's account query. Test a shift-click across two pages, and Select
All in a long mailbox followed by a scroll.

### Reading-view sender preferences can persist the opposite of the last click

Bugs — important

`apps/macos/SweetbriarBridge/ReadingViewMemory.swift:48`, `:53`, `:63`:
membership is checked before the settings write returns.
`removeSender` returns early when `senders` lacks the address, so an
OFF click landing while an ON write is in flight writes nothing, and the
ON write persists: the opposite of what the user asked. Two senders can
also start from the same array. `reload()` has the mirror hazard: a read
resolving after a write replaces `senders` with the stale stored list.

Fix: Serialize the three operations through one task or actor, applying
each against the last committed set, and keep the immediate rendition
switch. With a gated source, test on and off during a pending write, two
senders across windows, a write failure and archive retirement during a
write.

### Sidebar account names go stale after a Settings rename, pause or disconnect

Bugs — important

`AccountsSettingsModel` re-reads accounts and notifies nobody, and the
core bumps only the account revision on a rename, so the generation
`mailboxes()` watches doesn't move. The sidebar heading, the window
subtitle and the account chips keep the old value until an unrelated
event or a restart.

Fix: Wire an `onAccountsChanged` closure from the settings model to
`reloadSidebar()`, and test rename, pause and disconnect with the main
window open.

### Keep Both drops uncommitted recipient input and in-flight inline images

Bugs — important

`ComposeWindowController.swift:672` excludes marked text from the
conflict copy, but not pending recipient input, and `captureEdit()`
never captures recipients. An address typed in the quiet period is
missing from the copy. The same freeze drops an inline image whose
publication finishes during `publications.settle()`.

Fix: Commit pending recipient tokens and await settled publications
before taking the Keep Both copy, and test both cases.

### A refused close or quit leaves the autosave timer stopped

Bugs — important

`ComposeWindowController.swift:800` cancels the autosave debounce and,
when the flush fails, aborts the close without restarting it. Dirty text
is then never autosaved again until the user types.

Fix: Restore the timer in both abort paths when the draft is still
dirty, as the abandon alert's Keep Editing branch does, and test a
failed flush on close and on quit.

### Pressing Send while an inline image publishes can drop the image

Bugs — important

Inline-image admission is evaluated when the bytes arrive, after the
editor is frozen for Send, so whether the image goes with the message is
nondeterministic.

Fix: Decide admission when the publication starts, and have Send wait
for, or refuse with, publications still in flight. Test a slow
publication racing Send.

### Message-row VoiceOver labels omit attachments

Bugs — important

`apps/macos/Sweetbriar/MessageRowPresentation.swift:179` builds the row's
label from sender, subject, date, unread and flagged. PR #572 added
", N more tags" for collapsed tags, but the paperclip is still
visual-only and the drawn chips are not accessibility elements, so a
VoiceOver user cannot tell that a message has an attachment.

Fix: Append an unambiguous attachment cue, and the visible tags if an
audit of verbosity allows, keeping sender, subject and date first. Test
both lists.

### Complete the existing pilot gates

General issues — important

Record warm launch, cached reader, compose, filing and search
percentiles on the current build, with commit, hardware, archive size,
refresh rate and sync state. Run the VoiceOver reading, reply, From
choice, filing and Out Box tasks, plus the dark appearance, contrast,
transparency, keyboard, RTL and Japanese input gates, on synthetic data
first. [M6.4 qualification](plan/qualification/M6.4.md)

Fix: Follow the plan's approval and evidence rules for real-account
effects and the separately scheduled power cut.

### Search misses its 100 ms budget; remeasure after the delivery changes

Performance — important

Historical app p95 was 145.8 and 150.0 ms for a 100,000-message archive
against spec/08's 100 ms. Later M1.6r4 changes affect the result.
[Recorded benchmark](plan/qualification/M1.6q2.md),
[M1.6r4](plan/M1-local-archive.md#L773),
`apps/macos/Sweetbriar/MessageListViewController.swift:295`.

Fix: Repeat the five query classes on the same fixture and record field,
opening-page, delivery and first-frame timings, including refresh rate.
If replacing the AppKit table dominates, keep the table while changing
the query model (see "A Search change rebuilds the whole list table").
Preserve handle retirement, the 30 ms debounce and selection semantics.

### Relevance searches score and materialise every hit

Performance — important

`crates/sb-store/src/query/counts/paging.rs:661`/`:669`: a relevance page
with more than one positive leaf builds
`s{i} AS MATERIALIZED (SELECT rowid, bm25(...) FROM d_search_fts WHERE MATCH ?)`
per leaf. Each phrase's whole match set is scored and stored on every
page read and keystroke, 100k+ rows for a common term, while the page
needs only its limit plus a tie run. `paging.rs:396` (`search_ids`)
builds the whole relevance-sorted id index even when one driving FTS
leaf could stream in rank order. `paging.rs:686` re-evaluates each
leaf's `check` (the `sb_query_complete_fields` UDF plus a correlated FTS
MATCH) in the SELECT list after the WHERE clause already did.

Fix: Score only the documents the page fetches, carry the check outcome
through the materialised score CTE, and give `search_ids` a streaming
reader for the single-leaf case.

### Every message open renders the body twice

Performance — important

`crates/sb-resources/src/bodies.rs:230` renders once with the placeholder
token `"0".repeat(64)` to measure sizes, drops the rendition, then
renders again with the reservation's real token. Every open pays two
MIME parses, two sanitisation passes, two manifest builds and two HTML
serialisations, on the path spec/08 budgets at 100 ms.

Fix: Render once into owned buffers with the 64-byte placeholder, then
substitute the real token with one byte-level pass over the HTML and the
manifest.

### Re-opening the same message re-renders it from scratch

Performance — important

`crates/sb-engine/src/bodies.rs:100` (`Engine::open_body`) goes straight
to `resources.publish_body(message_id, preferred)` on every call; the
`Leases` registry only tracks cleanup. Re-selecting the shown row, ⌘O on
it, toggling View → Message Source and back, or arrowing between two
messages each re-acquire the bytes, re-parse, re-render and re-publish.
Arrow-key navigation pays it twice per row.

Fix: Index leases by `(message_id, BodyKind)` and hand back the live
`PublishedBody`, invalidating on a new acquisition.

### Reader latency waits on optional work; measure by rendition

Performance — important

The reader model awaits semantic extraction before showing the body,
source included (`apps/macos/SweetbriarBridge/ReaderModel.swift:237`,
`:240` starts and awaits `readingDocument(messageId:)` even for View
Source, which never uses it), and native styling runs on the main actor.

Fix: Profile short plain, long quoted, large HTML and semantic messages
with the M6.4 log, recording first body, document-ready and
arrow-navigation p95 separately. Skip the reading-document fetch for
source. If optional parsing dominates, show Sender Layout first when the
sender has no Reading-view preference, with the toggle loading until
ready. Keep remembered-sender behaviour and verify lease retirement on
navigation.

### No signatures

Missing features — important

Nothing in the composer or Settings writes a signature per identity; for
a daily driver this is a blocker. Reusable draft templates are a
separate decision once identity, recipients, attachments and private
source text retention are specified.

Fix: Spec a per-identity signature (plain and Markdown), inserted on new
messages and replies above the quote, editable in Settings → Sending,
never re-inserted when the identity changes after editing.

### A saved draft cannot be discarded from the UI

Missing features — important

`DraftModel.discard()`, the FFI `discardDraft` and the core
`discard_draft` exist, but no menu or context command calls them.
Closing a compose window keeps its draft, an untouched blank one
included, so Drafts (local) only grows; a failed send leaves clutter
too. spec/05 step 8 defines the semantics (`Conflict` while an attempt
is live, revisions kept).

Fix: Revise spec/08's Drafts (local) section first. Add a Drafts-list
context command (`ch.lkmc.Sweetbriar.cmd.discardDraft`) and a Delete key
path with a confirmation naming the draft, one retained idempotency key
per draft, routing through `ArchiveWriteTasks`, and an error path that
keeps the rows. Decide what an open compose window does when its draft
is discarded elsewhere, and separately whether a never-edited blank new
draft is discarded on close. Test removal, a live attempt's refusal, an
idempotent replay, a read-only archive and a failed reload.

### Find does not work in an HTML message

Missing features — important

Edit → Find → Find… reaches the focused text view, so while the
sanitized HTML web view is first responder, which is how most mail is
read, the command is inert. Plain-text and Reading views already work
through their scroll views' find bars.

Fix: Drive `WKWebView.find(_:configuration:)` from a small find bar or a
reader-level Find handler, with Find Next and Previous.

### No keyboard navigation between messages with the reader focused

Missing features — important

`AppKitPrototypeList` handles arrows, Return and Space while the table
has focus. With focus in the reader, the usual state after opening a
message, there is no Down/Up to the next or previous message, the most
used navigation gesture after clicking.

Fix: Forward unmodified Down/Up from the reader to the list's selection
when the reader doesn't consume them (text selection, scrolling), keep
Space paging, and test focus staying in the reader.

### Give the reader body a consistent share of the window

Visual and layout — important

Above every body the reader stacks a full-width bordered tag field, an
"Add a note" editor and the rendition controls
(`apps/macos/Sweetbriar/Reader/ReaderViewController.swift:128`-`:147`),
about 220 pt before the body; the header also stacks address lines,
account, attachments and status. Seen live on every message. Long
recipient lists already collapse (PR #587); the attachment list,
always-on tags and note remain.

Fix: Show the tag picker as chips with a small add button and the note
as a single line until used, and put many attachments behind an
accessible disclosure. spec/08 requires both controls present, not
large. Test 20 attachments, 12 tags and long addresses at the minimum
pane width: a readable first body screen, a reachable attachment action
and VoiceOver access to everything disclosed.

### Restore the preceding selection when clearing Search

Usability — important

The search field remembers the previous window spec, but reopening it
creates an empty selection, so leaving Search loses the user's place
(`apps/macos/SweetbriarBridge/SearchFieldModel.swift:85`,
`apps/macos/Sweetbriar/MessageListViewController.swift:295`,
[Search contract](spec/08-macos-app.md#search-m16)).

Fix: Capture occurrence ids when Search first replaces the list, restore
the surviving ones once the list is ready, and use a bounded lookup for
a scroll anchor beyond the first page. Test Escape and the clear button,
a selected message removed during Search, sidebar navigation in between,
and focus returning to the list.

### Empty states don't say where the mail is

Usability — important

After an import, the Unified Inbox is empty ("No messages") because
roles aren't read from file names (spec/08 "Sidebar", by decision), and
`SidebarModel.isFreshArchive` is false, so the welcome island (PR #577)
doesn't show either. Seen live: 240 imported messages, an empty Unified
Inbox, and nothing pointing at Local Archive. The reader's "No message
selected", the sidebar's empty states and `AccountsSettingsView`'s "No
accounts available." are bare text, and `MessageListViewController`'s
`statusLabel` mixes loading, errors and emptiness
(`MessageListViewController.swift:565`).

Fix: Make the empty Unified Inbox name the local archive and offer "Show
Local Archive" when one holds mail. Use one shared empty-state view
(tertiary symbol, title, one optional hint) for the list panes, reader,
Drafts and Out Box, keeping "Opening…" and failures separate, and
distinguish an empty mailbox, no selection and a zero-hit search with
incomplete coverage. Test clean roots, an empty mailbox beside a full
one, and an incomplete zero-hit search.

### Native renditions show no link destination on hover

Usability — important

spec/08 "Reader": links show their real destination on hover. WebKit
does this for the HTML view, but `ReadingView` and `PlainTextReaderView`
attach only `.link` attributes and a click handler
(`apps/macos/Sweetbriar/Reader/ReadingRenderer.swift:60`), so the
destination appears only after clicking, though the file's header
comment claims a hover affordance.

Fix: Add a mouse-moved character lookup with `addToolTipRect` (or a
tracking-area label) for link ranges, shared by both native views. Test
plain and Reading views, and keep the click warnings.

---

## Nice-to-have

### A stale key passphrase at launch is settled only by luck, and orphans a session

Bugs — nice-to-have

spec/04 sends keys the stored passphrase no longer unlocks (a password
change elsewhere) to `needs_attention` ("Sign in again"), and the running
worker does so (`crates/sb-engine/src/proton_sync.rs:1273`). At launch,
`restore_session` (`crates/sb-proton/src/keys.rs:622`) first refreshes the
session, which rotates the refresh token, then fails to unlock and
rewrites `KeyUnlock` into `Unavailable`. `crates/sb-engine/src/proton.rs:641`
treats that as `RestoreFailure::Transient` and drops the restored session
with its new token. A fake-server test with keys retired between two
launches showed the outcome is right only by accident: the retry presents
the stale refresh token, Proton refuses it (10013), and that refusal
yields "Sign in again". It costs one retry under a misleading condition
and leaves a refreshed session that is never stored or revoked.

Fix: Keep `KeyUnlock` typed in `restore_session`, settle the restore with
`mark_session_refused` at once and revoke the refreshed session best
effort. Test that only one `/auth/v4/refresh` follows the relaunch
(`FakeProtonServer::requests`).

### A reply's frozen MIME copies the parent's threading headers

Bugs — nice-to-have

RFC 5322 §3.6.4 sets a reply's `In-Reply-To` to the parent's Message-ID
and its `References` to the parent's References plus that id.
`crates/sb-store/src/send.rs:212` (`reply_headers`, used by
`crates/sb-engine/src/send.rs:215`) returns the parent's own `In-Reply-To`
and `References`, so a reply to a thread's first message carries neither
and a reply to a reply points at its grandparent. On the Proton route the
frozen MIME's threading headers are not transmitted (the draft carries
`ParentID`, from which Proton threads, `proton_send.rs:831`), so the
damage today is the stored Out Box copy, its export and any future
non-Proton route. spec/05's "`In-Reply-To` and `References` from the
original" reads as "copy them".

Fix: Derive both headers from the parent's `header_message_id` (with the
summary fallback replies now use), cap References as spec/02 does (last
64 ids), and reword spec/05.

### A PGP/MIME body's entity header can add a second `X-Pm-Internal-Id`

Bugs — nice-to-have

`crates/sb-mime/src/reconstruct.rs:268` (`reconstruct_multipart`) appends
the decrypted entity's header lines unfiltered, while `clean_header`
strips `Content-Type`, `Content-Transfer-Encoding` and `X-Pm-Internal-Id`
from Proton's stored header. A sender-controlled `X-Pm-Internal-Id` in a
PGP/MIME entity therefore precedes the real one `push_message_header`
adds last. Only the Bridge-era grouping policy
(`crates/sb-engine/src/policy/proton_bridge.rs:11`) reads that field, so
the effect is limited to exported or re-imported copies. (An earlier lead
named `sb-proton/src/reconstruct.rs:268`; the code is in `sb-mime`.)

Fix: Filter `x-pm-internal-id` from the entity header as `clean_header`
does, bump `RECONSTRUCTION_VERSION` only if fixture bytes change, and add
a fixture.

### Search parse-span conversion can trap on a mid-scalar offset

Bugs — nice-to-have

`apps/macos/SweetbriarBridge/SearchQuery.swift`'s `utf16Range` indexes
`text.utf8` with `bytes.index(_:offsetBy:)`, which traps when a core span
is not on a UTF-8 scalar boundary. The core promises scalar boundaries
and tests EOF and over-limit spans, so this is hardening, not a known
crash.

Fix: Convert with a nearest-boundary scan or return nil, and add a unit
test with a span inside a multi-byte character.

### Row cells register accessibility observers they never remove

Bugs — nice-to-have

`MessageRowCellView.init` (`apps/macos/Sweetbriar/AppKitPrototypeList.swift`)
observes `NSWorkspace.accessibilityDisplayOptionsDidChangeNotification`
and no `deinit` removes it; cells live as long as the table's reuse pool.
The identity strip had the same pattern; its observers are removed in
PR #640.

Fix: Check with a test that deallocates a window's table while
registered. Modern AppKit zero-weakens selector observers, so if it is
safe, record that here instead of changing code.

### A self-built payload is encoded with `try!`

Bugs — nice-to-have

`apps/macos/SweetbriarBridge/HumanVerification.swift:46` encodes a
dictionary the same file builds, so it cannot fail today, but it would
crash if the payload ever gained a non-JSON value.

Fix: Throw or record an internal error instead.

### A double-click below the drafts opens the selected draft

Bugs — nice-to-have

`DraftsListViewController.openClicked`
(`apps/macos/Sweetbriar/DraftsListViewController.swift:143`) falls back to
`selectedRow` when `clickedRow` is -1.

Fix: Guard the clicked row as `MessageTableView` does.

### The row keeps the account-marker indent when the marker is hidden

Bugs — nice-to-have

`AppKitPrototypeList.swift:776` computes `contentX` from
`showsAccountMarker`, not from the flags `configure` set. Before the
appearance answers, every row indents its text 44 pt too far, then jumps
left. The SwiftUI row starts at `innerGap`. (The marker hiding itself was
fixed in #599.)

Fix: Derive the indent from the actual marker visibility.

### Message windows compute a cascade origin they never apply

Bugs — nice-to-have

`apps/macos/Sweetbriar/MessageWindowController.swift:184` stores
`cascadeTopLeft(from:)` back into `cascade` and sets no frame, so the
comment describes behaviour the code lacks; overlap cascading happens
only through AppKit's implicit nudge.

Fix: Apply the point to the new window's frame, or delete the dead state.

### Account ids are still compared two ways

Bugs — nice-to-have

PR #600 made the sidebar compare account ids byte for byte, as the
account chips do. `AccountLogoImages.image(for:in:)` and
`MessageWindowController.renderTint` still use `==`, which treats
canonically equivalent spellings as equal.

Fix: Use the same byte comparison there.

### A local write-gate refusal is recorded as "may have committed"

Bugs — nice-to-have

`apps/macos/SweetbriarBridge/DraftModel.swift:187` sets `began = true`
before the store call and classifies `CoreFailure.unavailable` as
unresolved, so a refusal before any write replays a stale intent on the
next save.

Fix: Give the local gate a distinct error case that maps to `false`.

### A failed initial draft load has no retry

Bugs — nice-to-have

The compose status advises "Try Save again" while Save is disabled, and
nothing calls `model.load()` again.

Fix: Add a Retry control, and reword the status when the content is nil.

### Sidebar counts turn a corrupt negative count into zero

Bugs — nice-to-have

`crates/sb-store/src/sidebar.rs:209` maps a negative count to 0 rather
than `Corrupt`, hiding schema damage from the UI and diagnostics.

Fix: Return `Corrupt`, as other reads do for impossible values.

### A diagnostics save error remains after a later successful save

Bugs — nice-to-have

`apps/macos/Sweetbriar/DiagnosticsSheet.swift:71` keeps the error text
after a later save succeeds.

Fix: Clear it on success, keep a useful error on failure, and test
failure, retry and cancel.

### Activity calls the local archive "Not synced since launch"

Bugs — nice-to-have

`apps/macos/SweetbriarBridge/ActivityPresentation.swift` describes the
local archive as an account that has not synced, though it never syncs.

Fix: Distinguish the local archive from an account that has not finished
its first sync, and test both.

### Date labels don't update across midnight or a time-zone change

Bugs — nice-to-have

Row dates are formatted when a row is configured, so "14:00" stays a
time after midnight, and a zone change shows stale times, until the
mailbox's generation changes.

Fix: Reconfigure visible rows on `NSCalendarDayChanged` and
`NSSystemTimeZoneDidChange`, and test an injected calendar boundary.

### The search coverage view logs conflicting constraints while hidden

Bugs — nice-to-have

The app-hosted import layout test logged conflicting vertical
constraints in `apps/macos/Sweetbriar/Search/SearchCoverageView.swift`:
its height was zero while its internal stack still required a bottom
inset.

Fix: Reproduce on the main window, make the hidden state compatible with
the stack's constraints, and test hidden and visible coverage.

### Reader tag chips past 240 pt are clipped and unreachable

Bugs — nice-to-have

`apps/macos/Sweetbriar/Reader/ReaderMetadataViews.swift:53` caps the chip
stack with no wrap, scroll or overflow control, so trailing chips cannot
be reached by mouse, keyboard or VoiceOver.

Fix: Wrap them, or add a trailing "+N" chip that lists every tag.

### A send counts as accepted on looser terms than spec/05 allows

General issues — nice-to-have

spec/05 step 5 accepts only "`Code` 1000 with the `Sent` message", and
the sent message's id is the draft id; anything else is
`outcome_unknown`. The shared `classify_reply`
(`crates/sb-proton/src/send_transport.rs:640`) also accepts Code 1001
(Proton's multi-response code), `send_packages` (`:625`) never compares
`Sent.ID` with the draft id, and the worker matches `Ok(_)`
(`crates/sb-engine/src/proton_send.rs:630`). A malformed or batch-shaped
success would mark every recipient `sent`. Proton answers 1000 in
practice: this is a safety-rule gap, not an observed failure.

Fix: In `send_packages`, require Code 1000 and `Sent.ID == draft_id`,
else return `OutcomeUnknown`, leaving the other send-transport calls on
the shared classifier. Add fake-server tests for a 1001 reply and a
mismatched id.

### A 503 on an attachment upload may be replayed

General issues — nice-to-have

The client waits out a 429 or 503 and resends the same request whatever
its method (`crates/sb-proton/src/client.rs:389`), and `upload_attachment`
uses `Replies::Retry` (`crates/sb-proton/src/send_transport.rs:557`). If a
gateway answered 503 after Proton stored the upload, the replay leaves
two attachments on the draft while the worker records one; recorded
uploads are reconciled only when an attempt is retried
(`proton_send.rs:443`). A lead: it rests on 503 semantics the
go-proton-api lane hasn't shown.

Fix: Reproduce on the fake server first (store, then answer 503). If it
reproduces, give the upload `Replies::NoReplay` for 503 so the next turn
reconciles from the draft; a 429 stays replayable.

### Proton JSON replies are buffered with no byte bound

General issues — nice-to-have

`crates/sb-proton/src/client.rs:762` (`read_body`) collects every JSON
reply, and the 429 and 5xx bodies the retry loop reads, whole within
30 s and with no size limit, while downloads are bounded
(`collect_download`). A misbehaving endpoint or test server can make the
client allocate without limit (spec/10's bounded-input rule).

Fix: Read JSON through the frame-by-frame collector with a documented
JSON bound (a few MiB) and a typed overflow error.

### `Retry-After` given as an HTTP date is read as one second

General issues — nice-to-have

`crates/sb-proton/src/client.rs:174` (`clamp_retry_after`) parses only
delta-seconds; an RFC 9110 HTTP-date, or anything unreadable, answers
the 1 s floor, the most aggressive reading of a rate limit, so three
quick retries give up.

Fix: Parse IMF-fixdate relative to now, answer a longer default (60 s)
for an unreadable header, keep the [1 s, 1 h] clamp, and unit-test both
forms.

### Two message-row implementations are kept in step

General issues — nice-to-have

M0.10 chose AppKit, but the shipped list keeps the prototype's name
(`apps/macos/Sweetbriar/AppKitPrototypeList.swift`), and every row change
must be mirrored in `SwiftUIPrototypeList.swift`, which only the Debug
prototype window (`ListPrototypeWindowController.swift:209`) and the
M0.10 benchmark use. The two already drift: the AppKit row lays out
date, account label, paperclip, flag, then sender, while the SwiftUI
row reads sender, account label, flag, paperclip, date, and its date
column is elastic, though the shared header comment says the lists are
identical.

Fix: Owner decision: retire the SwiftUI list with the benchmark
comparison, or keep it but rename the AppKit list (`MessageListTable`)
and move the shared row rules (order, date width, insets) into
`MessageRowMetrics`/`MessageRowContent`.

### Settings snapshots are posted into a discard sink

General issues — nice-to-have

`CoreBridge.settings()` posts every snapshot into the caller-owned
`FrameBatcher` for "`@MainActor` observers", but `AppDelegate` builds it
with `{ _ in }` and nothing consumes it, so a future settings writer can
appear to propagate while nothing hears it.

Fix: Wire the batcher to the appearance and reading settings models, or
remove the dead path and read settings directly, with a test at the
chosen boundary.

### Spec and code disagree in two places

General issues — nice-to-have

`identities(account_id)` (spec/07 "Other queries") is implemented
nowhere; `compose_catalog` serves the app. The selection snapshots of
spec/07 (`open_selection`, `selection_ids`) are not exported, so
`ExportScopeInput::Selection` has no caller.

Fix: Decide for each whether the spec or the code changes.

### Unconfirmed leads from helper reviews

General issues — nice-to-have

Each was reported by a helper and not confirmed by reading every caller;
confirm before fixing.

- `crates/sb-ffi/src/drafts.rs:382`: two equal unpublished attachments in
  one save may spend one reservation twice and fail with `Conflict`.
  Confirm with a draft holding the same file twice.
- `crates/sb-proton/src/client.rs:362`: a human-verification token is
  taken before the request is sent, so a request that never reached
  Proton spends it and the user verifies again.
- `crates/sb-store/src/maintenance.rs:135`: `finish` updates whichever
  run of a job is open; overlapping runs of one job would collide
  (`maintenance_jobs` keeps one row per job).
- `crates/sb-store/src/backups/staging.rs:151`: a data root at a
  filesystem root reaches `expect("a data root has a parent")`;
  `restore_pending::root_name` refuses that case.
- `crates/sb-store/src/backups/stage_quarantine.rs:225`: when the
  quarantine work and its close both fail, the close error hides the
  first.
- `apps/macos/SweetbriarBridge/ListWindowModel.swift`:
  `filingSelection` computes and sorts ranks for a `.window` token that
  needs none.

Fix: Confirm each with a failing test against its callers before
changing code, and move a refuted one to the verified non-bugs below.

### List invalidation may not recover from errors

General issues — nice-to-have

A helper reported that a window subscription failure ends its pull loop,
and that a failed index refresh may consume the invalidation without a
retry (`apps/macos/SweetbriarBridge/ListWindowModel.swift`).

Fix: Establish which failures are reachable while an archive stays open
(restore, a transient store read) and whether they are visible. Add gated
tests, and if recovery is needed use bounded backoff and retire
subscriptions safely rather than spinning on a closed engine.

### Send evidence may outlive its history

General issues — nice-to-have

Review the in-memory evidence map, and the clone the Out Box read uses,
against the retained attempt history (`crates/sb-engine/src/proton_send.rs`,
`crates/sb-engine/src/send.rs`).

Fix: Prune only when a documented retention rule makes entries
unreachable, never evidence spec/07 needs for an accepted or unknown
attempt; test long sessions and the prune boundary.

### Synthetic window cursors may check generation before the cursor

General issues — nice-to-have

Synthetic window filling (`crates/sb-engine/src/windows.rs`) appears to
check the generation before resolving the cursor, unlike the store path.
It serves prototype and benchmark windows.

Fix: Confirm the callers, add malformed and foreign cursor cases with an
old generation, and align the error with the cursor contract without
weakening generation fencing.

### An index-worker turn may read status twice

General issues — nice-to-have

An index-worker turn appears to read status twice and discard the first
value (`crates/sb-engine/src/index.rs:331`).

Fix: Check why both transactions exist and the failure-latch invariant
before removing one; keep the tests for latched I/O failures, retry and
cancellation.

### Generic IMAP fallback behaviour is unqualified

General issues — nice-to-have

The retained generic IMAP path has a whole-mailbox flag sweep that can
exceed its metadata budget (no engine caller today); a refused ID
command is fatal; and a BYE during LOGIN can be reported as a rejected
password ([IMAP](crates/sb-imap/src), [contract](spec/04-sync-imap.md)).

Fix: Reproduce each against a synthetic server and check the contract
first; keep it separate from Proton, which uses its direct API.

### `xcodebuild test` fails on a Mac signed into a development team

General issues — nice-to-have

The AGENTS.md commands work on CI because it passes
`CODE_SIGN_IDENTITY=-`. On a Mac with a development team the project's
per-SDK signing setting wins over that flag (this Mac signs with its
"Apple Development" identity anyway). One pass saw the test action fail
looking for a "Mac Development" certificate; another saw one run fail
codesigning `SweetbriarCoreTests.xctest` ("invalid or unsupported format
for signature" on its `.cstemp`) and pass on the retry.

Fix: Make the test targets sign ad hoc explicitly, or document the
override that wins over the per-SDK setting in the AGENTS.md commands.

### A plain `xcodebuild` needs `rustc` on PATH

General issues — nice-to-have

The "Bundle licence notices" build phase runs `scripts/bundle-notices.sh`,
which calls `rustc --print sysroot`; without the toolchain on PATH the
build fails with `rustc: command not found` (seen in two passes).
`scripts/build.sh` finds the tools first; the AGENTS.md `xcodebuild`
commands do not.

Fix: Have the script locate rustup's toolchain as `build.sh` does, or
document the PATH in AGENTS.md beside the commands.

### Say where the tools live

General issues — nice-to-have

`cargo` need not be on an agent's PATH; the pinned toolchain's `bin`
under rustup's home has it, and `cargo-deny` and `cargo-about` live in
`~/.cargo/bin`.

Fix: One line in AGENTS.md on both.

### `scripts/bundle-notices.sh` names a script that isn't there

General issues — nice-to-have

Line 51 runs `scripts/swiftpm-notices.py`, which does not exist, so the
build would fail the day a remote SwiftPM package appears.

Fix: Commit the recipe or remove the branch.

### `bundle-notices.sh` never runs in CI under bash 3.2

General issues — nice-to-have

It is shellchecked on Linux (PR #591) but never executed in CI.

Fix: Add a `bash -n` under `/bin/bash` 3.2 in the macOS job, as
`build.sh` gets.

### PR and release builds use different Xcodes

General issues — nice-to-have

`release.yml:24` pins `Xcode_26.6.app`, and `macos.yml` sets no
`DEVELOPER_DIR`.

Fix: Pin both or neither, and keep spec/11's claim true.

### A killed test host leaves its private archive behind

General issues — nice-to-have

The host removes its private archive at quit (PR #582), but `xcodebuild`
usually ends it without a quit, so `SweetbriarTests-*` directories
collect in the temporary directory.

Fix: Remove stale ones at the next host launch.

### Some tests are timing- or focus-sensitive

General issues — nice-to-have

`sb-service`'s
`a_breaker_event_is_listed_and_its_resolution_wakes_the_subscription`
failed once in three full local gates on a loaded Mac. In the app-hosted
bundle, `coreTokensContrastOnActualSelectedRows` and
`validatedRecipientEditsPreserveNativeWholeSessionUndoAndRedo` each
failed in one of several runs while another app held the foreground, and
passed in the others.

Fix: Make the waits condition-based and the selection-colour test
independent of the window's key state, or mark the focus-dependent tests
as needing a foreground session.

### CI hygiene leads, not confirmed

General issues — nice-to-have

A helper reported: CI passes no `--locked`, so `Cargo.lock` drift is
invisible; tool binaries are downloaded without checksums; the tag and
version are compared only after the full Rust gate; `check-ffi` prints
success wording when its Swift type-check was skipped; the derived app
icon has no drift check; Dependabot skips `fuzz/` and
`ci/go-proton-api`; spec/11 describes caches CI does not have; the
layering check runs twice per leg.

Fix: Confirm each against the workflows and fix the ones that hold.

### A partly indexed message reads "not yet searchable" and invites a pointless rebuild

Performance — nice-to-have

With the indexer idle and nothing queued, partial and failed documents
still count as "N messages not yet searchable"
(`apps/macos/SweetbriarBridge/SearchCoverageNote.swift:51`), and the
details offer Rebuild Index. Partial documents fail deterministically,
so a rebuild re-extracts the whole archive (hours at spec/06's 500k) and
ends where it started. Seen live: "30 messages not yet searchable" for 30
messages the HTML limit had partly indexed (that limit's fix is open
separately). The wording follows spec/08's own example, so the spec
changes first.

Fix: When the indexer is idle, say what is true ("30 messages partly
searchable", "N couldn't be indexed") and keep "not yet" for pending and
queued work. Explain that a rebuild changes partial results only when
the extractor changed. The bridge tests for this are Linux tests.

### Opening an unfetched Proton message pays background pacing

Performance — nice-to-have

spec/04 says interactive requests (opening a message) go first. The body
queue does put opened messages first
(`crates/sb-store/src/proton/bodies.rs:366`), but the fetch itself is
always `Priority::Background` (`crates/sb-proton/src/mail.rs:656`, `:698`,
reached from `proton_sync.rs:967`): it waits for a 250 ms pacing slot and
a FIFO in-flight permit behind whatever the worker is downloading, which
can be a large attachment up to its download deadline.

Fix: Pass the priority through `acquire_one` so an opened key fetches as
`Interactive`, and measure open-to-body latency during a bootstrap
before and after with the M6.4 log.

### `cid:` resolution is quadratic in a message's resource count

Performance — nice-to-have

`crates/sb-mime/src/rendition.rs:333` resolves each `cid:` reference with
`resources().iter().position(..)`, then checks membership with
`self.used.contains(&i)`, a `Vec` scan: N references cost N × 2N, and the
`Inventory` is rebuilt per render, so the double render (see "Every
message open renders the body twice") pays it twice.

Fix: Build a `HashMap<content_id, usize>` in `Inventory::new` and track
used indices in a `HashSet`.

### A fresh in-memory FTS5 database is opened per search keystroke

Performance — nice-to-have

`crates/sb-store/src/query/text.rs:111` (`TextValidator::open`) creates an
in-memory SQLite connection and two FTS5 tables. `Query::parse_text`
(`query/ast.rs:240`) passes `oracle: None`, so the validator is discarded
after every parse; `Engine::parse_search` (`sb-engine/src/search.rs:218`)
runs on every accepted keystroke. The `oracle` parameter
`syntax::parse` threads through exists for reuse.

Fix: Keep one validator per parse site (thread-local, or held by the
engine) and reset only its content between parses.

### A dropped selection serialises one core round trip per missing id

Performance — nice-to-have

`apps/macos/SweetbriarBridge/ListWindowModel.swift:819`: after each index
fetch `reconcileSelection` issues one sequential `readWindow` per missing
selected id while `holdingReads` blocks page reads, so a large selection
leaving the window (after a filing) stalls new rows behind N requests.

Fix: Run the lookups concurrently or in one batched read, bound them,
and release the read hold earlier.

### A Search change rebuilds the whole list table

Performance — nice-to-have

`apps/macos/Sweetbriar/MessageListViewController.swift:323` tears down and
rebuilds the whole `AppKitPrototypeList` (table, columns, observers,
constraints) on the main actor for every new Search spec, even when the
old and new specs are both Search. (Resending an unchanged query is
fixed separately.)

Fix: Keep one table view and swap its model when both specs are Search,
preserving handle retirement and selection semantics.

### `SearchFieldModel` makes one `formatSearch` round trip per AST node

Performance — nice-to-have

`apps/macos/SweetbriarBridge/SearchFieldModel.swift:247`: after a parse it
formats the whole query and then makes one call per AST node, plus a
`JSONSerialization` encode per node on the main actor, before chips and
canonical text appear.

Fix: Format once and derive the node texts from one result, or batch the
calls into one engine hop.

### Every attachment is transfer-decoded just to learn its length

Performance — nice-to-have

`crates/sb-mime/src/reader.rs:453` decodes every attachment to fill
`AttachmentDescriptor::decoded_length`, including ones never opened;
`reader.rs:497` (`render_input`) decodes every CID part in the related
scope into an owned `Vec`, referenced or not (up to 25 MB each); and
`crates/sb-resources/src/bodies.rs:163` (`publish_attachment`) parses the
message twice.

Fix: Compute lengths lazily or from a streaming decode, decode only
referenced CID parts, and parse once in `publish_attachment`.

### The reading document is rebuilt from scratch on every open

Performance — nice-to-have

`crates/sb-mime/src/document.rs:315` (`mail_document`) runs its own
`render_input → detect → rewrite_images → sanitize_run → tree` pipeline
beside the body rendition's equivalent work. `DOCUMENT_VERSION` is
exported as the intended cache key, but no cache exists.

Fix: Derive the document from the already sanitised body HTML and
memoise it per message, acquisition and `DOCUMENT_VERSION`.

### View Source fetches the reading document it never shows

Performance — nice-to-have

`ReaderModel.load` starts and awaits `readingDocument(messageId:)`
unconditionally, and View Source never uses the document, so it pays a
core round trip and delays showing the raw bytes.

Fix: Skip the document fetch when `isShowingSource` is set, and test a
source toggle on a message with a slow reading document.

### Image bytes are copied twice during a render

Performance — nice-to-have

`crates/sb-mime/src/rendition.rs:362` copies referenced image bytes from
`RenderInput.resources` into `Manifest.resources` with `to_vec`, doubling
peak image memory, and again when the file is written. An HTML-only
message rendered as plain text also copies referenced CID bytes and then
drops them.

Fix: Move resources out of an owned `RenderInput` or share
`Arc<[u8]>`, and skip minting CID bytes for the plain rendition while
keeping CID validation; test that the HTML rendition still publishes the
same resources.

### Search statements are re-prepared and re-compiled on every page

Performance — nice-to-have

`crates/sb-store/src/query/counts.rs:230` (`Compiled::read`) uses
`tx.prepare`, bypassing the statement cache (`store.rs:1568`), for
multi-kilobyte statements; `paging.rs:323` and `lists.rs:563` prepare a
1,000-placeholder IN-list uncached; `counts.rs:228` re-registers both
scalar functions per execution; `counts.rs:268` re-queries
`latest_rebuild`, `search_generation` and `target_version` per count,
page and id read, with `drive::guards` scanning
`d_search_docs_by_version`; and `paging.rs:237` re-runs
`check_bindings`, which `search_snapshot` already ran.

Fix: Use `prepare_cached` for stable shapes, register once per
transaction, and read the constant metadata once into the search memo.

### Coverage scans run two full aggregate passes

Performance — nice-to-have

`crates/sb-store/src/query/counts/coverage.rs:247` runs a
`COUNT(DISTINCT …)` over the queue joined to every scoped row, then a
second full pass with two correlated `NOT EXISTS` per row. It is memoised
per scope and generation, but the first search after any write pays both.

Fix: Fold both into one pass, or keep the counts incrementally.

### Each search page re-parses the canonical query JSON

Performance — nice-to-have

`crates/sb-store/src/query/counts/paging.rs:920` (`Binding::read`)
re-parses `query.canonical_json()`, rebuilds the spec `Value` and does
two `store_meta` lookups per page. (Per-row cursors were cut to the
page's edges in #611.)

Fix: Parse once per binding and keep the parsed spec in the search memo.

### `index(of:)` rebuilds a whole-window dictionary per index fetch

Performance — nice-to-have

`ListWindowModel.index(of:)` lazily builds a dictionary over the entire
id index and `install` clears it, so every index change pays a full build
the next time a selection is restored, and `restoreSelection` calls it
once per selected id.

Fix: Scan `ids` when the selection is small and build the dictionary only
when it is large; test a 500k-row window with a multi-row selection.

### Per-row and per-update work in the message list

Performance — nice-to-have

Still open from the list hot path (spec/08 budgets under 5 ms of main
thread per update):

- `AppKitPrototypeList.swift:359` calls `formatter.present($0)` for every
  visible row on every reload and reuse, with no cache, and `:358` scans
  `appearance?.appearance?.accounts` per row per configure.
- `:705` `configure` always sets `needsLayout = true`.
- `:678` `applyLayerColors()` resolves the appearance, reads two
  `NSWorkspace` flags, creates `CGColor`s and assigns five layer colours
  plus the `BadgeView` properties on every reuse; `BadgeView`'s `title`,
  `font`, `fillColor` and `titleColor` each `didSet { needsDisplay = true }`
  unconditionally, and `:877` `BadgeView.draw` builds an `NSBezierPath`
  and measures its title per dirty rect. `layoutSubviews` calls
  `chip.fittingWidth()`, a CoreText measurement per chip per row.
- `:566` `contentSubviews` allocates a fresh array on every access.
- `:394` `tableViewSelectionDidChange` maps every selected index into a
  `Set<Int64>` per change; Select All over a large window costs O(n) per
  change.
- `ListWindowModel.swift:1176` validates each landed page with
  `map(\.occurrenceId).elementsEqual(…)`, allocating 200 elements.
- `MessageListViewController.swift:472` `observe(_:)` re-registers
  observation and schedules a `Task` on every `lastError`/`searchStatus`
  change, rebuilding the coverage strip during Search scrolling.
- `LatencyRecorder.swift:129` `nextFrame(of:)` creates a
  `DisplayLinkClock` per span end, with a `TaskGroup` and a one-second
  sleep.
- `crates/sb-engine/src/windows.rs:798`/`:808` builds `(0..n)` ids for the
  synthetic source, up to 1,000,000 `i64` (8 MB) per `window_ids`, while
  spec/07 budgets 4 MB for 500k (debug only, but a public API).
- `crates/sb-store/src/query/dates.rs:128` `load_zone` linear-scans
  `db.available()` per date operand; `crates/sb-store/src/store.rs:271`
  `generations_to_verify` loads every due generation id with no `LIMIT`.

Fix: Cache presentations per occurrence and appearance revision, guard
each `didSet` against equal values, cache chip widths, keep
`contentSubviews` stored, compare selections incrementally, and fix the
store items as described. Re-baseline the list benchmark afterwards.

### `search_ids` collects every matching id unbounded

Performance — nice-to-have

`crates/sb-store/src/query/counts/paging.rs:379` collects every matching
occurrence id into a `Vec<i64>` with no bound and, for relevance, orders
the whole relation by the CTE score; a broad query materialises and
sorts hundreds of thousands of ids per call.

Fix: Bound or stream the index (see "Relevance searches score and
materialise every hit").

### `sb_query_address` runs IDNA mapping per candidate row

Performance — nice-to-have

`crates/sb-store/src/query/counts.rs:482` (`address_value`) decodes the
header address JSON and runs IDNA/UTS46 mapping for every candidate row
with a header row. (The `complete_fields` mask parse beside it is fixed
separately.)

Fix: Use precomputed address keys, keeping the callback only for header
rows without them.

### A cold sidebar reads every account serially

Performance — nice-to-have

`SidebarModel.readOnce()` awaits `mailboxes(accountId:)` one account at a
time, so the first sidebar paint pays N round trips in sequence.

Fix: Read them with a task group, preserving account order and the
reload's cancellation and coalescing.

### The sidebar rebuilds on every list generation

Performance — nice-to-have

`MainWindowController.listSaw` sends each list generation to
`SidebarModel.noteGeneration`, and `SidebarViewController.reloadSections`
(`apps/macos/Sweetbriar/SidebarViewController.swift:179`) rebuilds every
row object and calls `reloadData()`: a sync landing fifty changes
reloads it fifty times. (The list's half of this was fixed in #612.)

Fix: Reload the counts in place, or debounce to one reload per burst.

### A hidden Search list keeps its subscription and page reads running

Performance — nice-to-have

`MessageListViewController.enterStandalone()` only hides the view; the
model is neither closed nor paused, so index invalidations during a
rebuild keep re-fetching and re-reading pages for a hidden table.

Fix: Add a `paused` flag checked in `handle`, `scheduleFetch` and `pump`.

### GC's reference check is O(objects × attempts) and uses a substring test

Performance — nice-to-have

`crates/sb-store/src/gc.rs:133`/`:139` runs one `SELECT EXISTS` per object
over `send_attempts` (no index on `mime_sha256`) and `draft_revisions`
(`attachments_json LIKE '%sha%'`), so a pass over N objects and D
attempts is O(N·D), and the LIKE arm is a substring match rather than an
exact reference. Those arms run only when earlier reference checks miss.

Fix: Time a pass with many retained sends and revisions, then build the
referenced-digest sets once per pass, or add an index for sent MIME and
a keyed attachment projection in a migration.

### The composer re-renders everything after each edit

Performance — nice-to-have

`ComposeAttachmentControls.render()` detaches and recreates up to 100
rows and `ComposeIdentityControls.render()` re-adds every identity on
each render; `captureEdit()` ends with `render()` and the observation
schedules another, so a keystroke renders at least twice. Draft capture
also compares full buffers and TextKit styles Markdown on the main actor
(`apps/macos/Sweetbriar/Composer/ComposeWindowController.swift:506`,
`:1422`; `ComposeAttachmentControls.swift:260`).

Fix: Profile short drafts, long quoted replies, many attachments and
marked input first; then diff rows by index, as `renderRecipientFence()`
does for banners, cache the popup's items, and update only surfaces
whose inputs changed. Keep byte-exact capture, autosave, undo and IME
handling.

### Batch writes re-prepare one-row SQL

Performance — nice-to-have

Header sync and message import execute stable one-row SQL in batches of
up to 250 (`crates/sb-store/src/sync/headers.rs`,
`crates/sb-store/src/imports/messages.rs`).

Fix: Profile the transactions and, if it matters, prepare or cache
statements per batch as the list writer does, keeping transaction
boundaries, rollback, ordering and the failure tests.

### Command validation may rescan whole-window selections

Performance — nice-to-have

For a large whole-window selection, `wholeWindowSelection`
(`apps/macos/SweetbriarBridge/ListWindowModel.swift:559`) checks every id
against the selection on each menu and toolbar validation.

Fix: Profile with a large archive first; if material, cache the result
per selection and generation, never substituting a count-only check.

### The latency log and external edits do file work on the main actor

Performance — nice-to-have

`apps/macos/SweetbriarBridge/LatencyLog.swift` and
`apps/macos/SweetbriarBridge/ExternalEdit.swift` do synchronous file work
on the main actor.

Fix: Measure a full log rotation and a large external-edit save; if they
stall, move bounded reads and writes off the main actor, keeping event
order, error reporting, last-save-on-close and archive retirement.

### Inline `data:` images are dropped without a word

Missing features — nice-to-have

`crates/sb-mime/src/rendition.rs:367` classifies a `data:` image source
as `UnsafeUrl` and removes it. It isn't counted as blocked remote
content, so the reader shows the alt text in a box with no explanation
(seen live on an inline chart). Unlike remote content, such an image
leaks nothing.

Fix: Spec first (08 Reader, 10). Either decode `data:image/png`, `jpeg`
and `gif` within the resource bounds and serve them through the
message's `sweetbriar-cid:` lease after the same `raster()` sniffing, or
at least count them and say "1 embedded image not shown".

### A search hit cannot be revealed in its mailbox

Missing features — nice-to-have

Search rows show the account marker but not the mailbox, and there is
no Show in Mailbox command, so finding where a hit lives means leaving
Search and browsing.

Fix: Add Message → Show in Mailbox (and the row context menu) that clears
Search, selects the occurrence's mailbox through the sidebar reveal from
#600 and selects the occurrence; the reader's "Received in" chip could
name the mailbox too.

### Attachments can't be saved, previewed or revealed

Missing features — nice-to-have

Since #580 every attachment has a typed row that opens through the core
lease (`apps/macos/Sweetbriar/Reader/ReaderViewController.swift:638`), but
Space does not open Quick Look, and there is no Save As… or Reveal in
Finder.

Fix: Reuse checked acquisition and copy to a destination the user
chooses; surface unavailable or damaged parts. Test cancellation,
collisions, long Unicode names and navigation during acquisition, and
evaluate Quick Look separately for safety.

### No unread-only filter

Missing features — nice-to-have

There is no "show only unread" toggle or per-mailbox filter chip; a
Proton Unified Inbox with thousands of unread messages has no fast path.
A bulk mark-all-read is separate (see "Mark all as read").

Fix: Spec a list filter over the window spec (unread, flagged,
attachments) with a toolbar control and a keyboard command.

### No conversation view

Missing features — nice-to-have

`WindowSpec` has a `.thread` case and the row presentation knows it
([types](apps/macos/SweetbriarBridge/Types.swift#L392)), but the main
window cannot show a conversation.

Fix: Exploratory: use the thread window and the reader message's thread
id to show a compact read-only trail across Inbox, Sent and archive,
with unread state, account and whether a link is inferred. Start with
duplicate copies, missing parents, unrelated same-subject mail and
multiple accounts. A threaded list is a separate decision.

### Messages can't be dragged out of the app

Missing features — nice-to-have

`MessageListDrag` supports drags within the app (to a mailbox, folder or
Scheduled); dragging to the Finder or another app writes nothing.

Fix: Provide `.eml` file promises for the dragged messages through the
core's export path.

### No export of the current selection

Missing features — nice-to-have

spec/09 covers export, and the app has Import… but no Export… in the
File menu; `ExportScopeInput::Selection` has no caller (see "Spec and
code disagree in two places").

Fix: Add File → Export… for the selection or the mailbox through the
existing export job.

### No one-click "search in this mailbox"

Missing features — nice-to-have

`SearchFieldController` has a scope popup, but no one-click way to
search the mailbox being shown, or the selected message's sender or
account; a new search defaults to All Accounts.

Fix: Offer the shown mailbox as a scope chip, and "from this sender"
from the row and reader.

### No per-account notification muting

Missing features — nice-to-have

`AccountsSettingsView` has one global notification-previews toggle: no
per-account or per-mailbox mute, and no quiet hours.

Fix: Add a per-account mute in Settings → Accounts, read by
`NewMailNotifier`.

### Compose windows don't remember their position

Missing features — nice-to-have

Compose windows are centred and their frames are not autosaved, so a
second compose window opens exactly on top of the first.

Fix: Cascade new compose windows and autosave the last frame.

### No print

Missing features — nice-to-have

There is no File → Print… and no `NSPrintOperation` in the reader.

Fix: Print the shown rendition (the web view's print operation for HTML,
the text views' for native), with a header block of From, To, Date and
Subject.

### Spec-deferred items worth scheduling

Missing features — nice-to-have

Deferred by spec rather than forgotten: remote-content loading in the
reader, IDN and homoglyph warnings on link hover, per-tab window
swatches, Save As… for attachments, and a jump-to-mailbox command
palette.

Fix: Give each a spec line before implementation.

### Notifications have no actions

Missing features — nice-to-have

Since #592 a tap opens the account's Inbox, but there are no Mark Read or
Reply categories, and no muting (see above).

Fix: Add categories only with core commands behind them, keeping the
redaction rules: no content beyond `NewMailNotificationText`.

### No unified total or progress treatment

Missing features — nice-to-have

The Unified section has no header total (the Dock badge shows the Inbox
unread total), and sync and filing surface only through the integrity
banner and toasts.

Fix: A unified sidebar total and a subtle toolbar or sidebar progress
treatment; check secondary-text contrast in Color Wash first.

### Send Later and Snooze

Missing features — nice-to-have

Both fit the durable-intent architecture: a scheduled send is an Out Box
attempt with a `not_before` time, and snooze is a durable flag plus
re-insertion. The Undo Send hold shows the outbox can carry a delay.

Fix: Write the spec first, then offer a date and time beside Undo Send.

### No recent searches

Missing features — nice-to-have

Searches are not remembered.

Fix: Keep recent queries locally, offer them from the search field's
menu with a Clear item, state the retention, and never put query text in
the opt-in latency log.

### Mailboxes don't remember their scroll position and selection

Missing features — nice-to-have

`MessageListViewController.install` recreates the table and model for
each choice
([installation](apps/macos/Sweetbriar/MessageListViewController.swift#L295)).

Fix: Keep the last visible rank or anchor and selected ids per mailbox
and restore them after the first page lands; decide session-only or
persistent, and add a spec sentence. Test a shrunken mailbox, a deleted
message, a restore and sidebar navigation.

### No sort control for mailboxes

Missing features — nice-to-have

Window order is fixed to `sort_date` descending
(`crates/sb-store/src/lists.rs`); only Search offers relevance or date,
and `date_asc` is reserved in spec/07.

Fix: Spec first: extend `WindowSpec` and the list queries with sort keys
and backing indexes, re-derive keyset paging and cursors, then add a
header or menu control; newest and oldest first per mailbox is a good
first step.

### Sidebar destinations don't spring open during a drag

Missing features — nice-to-have

Holding a drag over a collapsed folder doesn't open it, which slows deep
filing.

Fix: Hover timers or disclosure-on-drag in the outline view, keeping the
drop-target rule and its refusal text.

### Mark all as read

Missing features — nice-to-have

`set_flags` caps at 1,000 ids; a mailbox-wide mark-read needs a
dedicated, preconditioned core intent rather than a shipped id list. A
mass Proton mutation is what the breaker guards exist for.

Fix: Spec first, with a confirmation naming the mailbox and count, undo
through the filing undo path, and a read-only refusal.

### No menu-bar extra

Missing features — nice-to-have

People who keep the main window closed have no glanceable per-account
unread counts.

Fix: A small status item listing accounts and their counts, reusing the
sidebar's counts and respecting the notification settings.

### Saved views all look the same

Missing features — nice-to-have

Every saved view is a gear folder in the sidebar.

Fix: Store a symbol or colour with the view's record (spec first),
keeping rename and delete working.

### Nothing teaches the search syntax

Missing features — nice-to-have

The parser supports a query language, but nothing explains it.

Fix: A popover from the search field listing operators with examples;
presentation only.

### No message permalinks

Missing features — nice-to-have

There is no way to copy a link to the shown message, for example into
Notes.

Fix: A `sweetbriar:message/<id>` scheme with a resolver and an explicit
missing-message state; decide whether a link may open another archive.

### No literal plain-text sending option

Missing features — nice-to-have

`apps/macos/SweetbriarBridge/DraftTypes.swift:369` defaults
`plainFlowed: true` and nothing sets it false, though spec/05 asks for a
per-draft literal option, useful for patches and code.

Fix: Add a plainly named per-draft option in plain mode with an
accessible checked state, and test reopening and both MIME encodings.

### Markdown authoring stops at Bold and Italic

Missing features — nice-to-have

`apps/macos/Sweetbriar/Composer/MarkdownFormatting.swift` offers Bold and
Italic only.

Fix: Define link, strikethrough, code, quote and list commands, plus
list continuation, in the composer contract first; each must preserve
unselected text, be one undoable edit, leave marked input alone and keep
TextKit 2 active.

### No preview of the outbound Markdown rendition

Missing features — nice-to-have

The composer styles Markdown live (`MarkdownStyler`) but never shows
what recipients will see.

Fix: A Preview command using the core's outbound renderer with the safe
rendering controls (external resources blocked), returning to the editor
with selection and undo intact; compare against the generated outbound
text and HTML. Consider a side-by-side preview only after that.

### No reply with a selected passage

Missing features — nice-to-have

Reply always quotes the whole rendition.

Fix: Reply with Selection for the native renditions, capturing message
and selection together and quoting only that passage through the
existing reply target and identity checks.

### No jump to a mailbox by typing

Missing features — nice-to-have

There is no keyboard palette for mailboxes and saved views
([filing palette](apps/macos/Sweetbriar/Filing/FilingPalette.swift)).

Fix: A Mailbox menu command and palette over the sidebar entries ranking
exact, prefix, then recent matches, showing account and path for
duplicates; it could later offer every enabled command by its stable
identifier.

### No pinned favourites

Missing features — nice-to-have

Frequently used mailboxes and saved views can't be pinned.

Fix: A short reorderable list of stable sidebar targets with account
cues on duplicates, reused by the jump palette; review the sidebar spec
first.

### No Dock badge preference

Missing features — nice-to-have

The Inbox unread badge (#575) cannot be turned off.

Fix: A setting with a spec line, and a test that clearing it updates a
visible badge.

### Local-archive mail can't be marked read or starred

Missing features — nice-to-have

Both commands are disabled for local-archive rows ("the local archive's
flags are later", spec/07 "Flags"), so imported mail can never be marked
unread.

Fix: A core step: a local flags table behind the same `set_flags` path.

### Imported mailboxes get no role, so the Unified Inbox stays empty

Missing features — nice-to-have

Roles are not read from file names (spec/08 "Sidebar", by decision), so
after an Apple Mail import the Unified Inbox is empty while "Local
Archive > Inbox" holds everything. PR #613 derived the role
automatically and was reverted by #623 for contradicting that decision.

Fix: Offer "Treat as Inbox" (Sent, Drafts, Trash, Archive, Junk) for a
mailbox with that name at import, store the user's choice, and spec it.

### No actions in the reader

Missing features — nice-to-have

Reply, Reply All, Forward, Archive and Trash act only from the toolbar,
menus and context menu.

Fix: A small action row under the header.

### `Info.plist` declares almost nothing

Missing features — nice-to-have

No `CFBundleDocumentTypes` (dropping an `.mbox` or `.eml` on the Dock
icon does nothing), no `CFBundleURLTypes` for `mailto:`, so the app
cannot be the default mail client.

Fix: Declare document types for import and a `mailto:` handler that
opens a compose window, once spec'd.

### No reader text size control

Missing features — nice-to-have

Plain and Reading view have no larger, smaller and reset actions
([plain text](apps/macos/Sweetbriar/Reader/PlainTextReaderView.swift),
[reading renderer](apps/macos/Sweetbriar/Reader/ReadingRenderer.swift)).

Fix: Standard actions over a bounded reader setting, preserving heading
scale and code pitch; specify separately how they apply to sender HTML.

### The coverage summary is cut off in the list pane

Visual and layout — nice-to-have

At the default list width the coverage line reads "30 messages not yet
searchable · 30 messages coul…" with no tooltip, and the details list
the counts but never repeat the sentence (seen live).

Fix: Let the summary wrap to two lines in a narrow pane, or set it as
the tooltip and accessibility value.

### The reader's body has no maximum measure

Visual and layout — nice-to-have

The body stack is pinned to the pane with 12 pt insets and nothing else,
so at a 1,180 pt window the plain-text body ran about 636 pt wide,
roughly 110 characters per line.

Fix: Cap the measure at about 68 characters and centre it, as the
placeholder is.

### The message-row snippet sits flush against the row boundary

Visual and layout — nice-to-have

`AppKitPrototypeList` frames the text zones at `y=7 h=16`, `y=26 h=15` and
`y=41 h=13` in a 54 pt cell, so the snippet ends on the bottom edge with
no inset while the top has 7 pt, and a 12 pt font needs about 14.5 pt of
line height: descenders crowd the next row. The SwiftUI row clips them.

Fix: Rebalance to about `y=5 h=15`, `y=23 h=15`, `y=41 h=14` and move the
zone insets into `MessageRowMetrics` for both lists.

### Settings is one window of five tabs of unequal weight

Visual and layout — nice-to-have

`AppearanceSettingsWindow` builds one `TabView` (Appearance, Accounts,
Reading, Sending, Backups). The Appearance tab carries the whole
per-account colour editor under its own "Accounts" heading, while the
Accounts tab carries rename, pause, disconnect, notification previews
and Diagnostics (seen live).

Fix: Move the per-account appearance into Accounts, or compare
toolbar-style panes and grouped forms, keeping identifiers and flows.

### The main window's minimum size leaves the reader 20 pt

Visual and layout — nice-to-have

`MainWindowController.minimumContentSize` is 800 × 420, with sidebar,
list and reader minimums of 180, 320 and 280: 780, so at the minimum
width the reader gets 20 pt.

Fix: Raise the minimum, or collapse the sidebar first, so the reader
keeps its 280 pt.

### Row heights can't follow larger text

Visual and layout — nice-to-have

Message rows hand-lay out at a fixed 56 pt pitch
(`MessageRowMetrics.pitch`) with fixed fonts, and Drafts and Out Box rows
use 74 pt, so a larger system text size clips or overlaps labels.

Fix: Its own step: measured text extents and a re-baselined list
benchmark, not a tweak to the constants.

### The note placeholder is drawn by hand

Visual and layout — nice-to-have

`NoteTextView.draw` (`apps/macos/Sweetbriar/Reader/ReaderMetadataViews.swift`)
draws "Add a note" at a computed origin, which any text-container change
can misalign.

Fix: Use an overlay field or an attributed placeholder, and pin it with
a large-text test.

### The two rendition controls don't match

Visual and layout — nice-to-have

"View Source" is a bordered push button and "Reading View" a checkbox,
greyed out for mail without a reading document (seen)
([controls](apps/macos/Sweetbriar/Reader/ReaderViewController.swift#L153)).

Fix: Two small toggle buttons of one style, keeping the
`readingViewToggle` identifier that tests use.

### Inline images are listed as attachments

Visual and layout — nice-to-have

An inline image the body already shows is still listed as an attachment
row, named "attachment" when the part has no file name (seen), because
the manifest's attachments include parts with a content id.

Fix: Mark those inline and leave them out, or put them behind a
disclosure.

### The unread dot has no fixed gutter

Visual and layout — nice-to-have

An unread row indents its sender past the dot while subject and snippet
keep the column (sender at x 269, subject at x 257), so the three lines
of every unread row are out of step
([row layout](apps/macos/Sweetbriar/AppKitPrototypeList.swift#L802)).

Fix: Reserve the dot's width for all rows.

### Row markers can vanish on a selected row

Visual and layout — nice-to-have

An accent-coloured unread dot disappeared on an emphasised accent
selection in the synthetic review.

Fix: Selection-aware marker colours with enough contrast, including
inactive and high-contrast windows, keeping unread state available to
VoiceOver.

### One-account archives repeat the account rail on every row

Visual and layout — nice-to-have

In a one-account archive, the unified and search rows still show the
rail and monogram.

Fix: Revise the row contract first; hide them when only one account can
appear, and test adding and removing accounts.

### The search scope popup truncates

Visual and layout — nice-to-have

At the default list width the scope popup reads "All ac…" (seen live).

Fix: Measure the supported widths and choose a readable scope
presentation without hiding sort or search accessibility.

### Search collapses to a button in a narrow toolbar

Visual and layout — nice-to-have

At the default window width the toolbar search field collapsed to a
button in one walkthrough ([toolbar](apps/macos/Sweetbriar/MainToolbar.swift)).

Fix: Measure supported widths and prioritise Search while keeping the
displaced commands reachable.

### View Source and the rule-list fallback show no loading state

Visual and layout — nice-to-have

`ReaderViewController.setSource` hides the HTML pane and awaits the
fetch, so the body is blank during a slow acquisition while the header,
attachments and remote-content line still describe the previous
rendition.

Fix: Show the status line before awaiting.

### The header disappears while the body loads

Visual and layout — nice-to-have

`resetSelection` hides the whole header and shows "Loading message…"
until `model.show` returns, so a body Proton still has to fetch shows
neither subject nor sender, which the row already knows
([reader load](apps/macos/Sweetbriar/Reader/ReaderViewController.swift#L262)).
Rapid selection also flashed the whole pane.

Fix: Show the header at once with a progress indicator; measure a grace
period for the placeholder, and never let old links, actions or CID
requests act on the new message.

### "Show All Recipients" expands an unbounded header

Visual and layout — nice-to-have

The reader header collapses recipients by default, but "Show All
Recipients" expands every To and Cc address into a non-scrolling header,
so a mailing-list message with hundreds of recipients pushes the body out
of the pane.

Fix: Cap the expanded list (for example the first 50 with an "and K
more" line), and test a message with several hundred recipients.

### Density and typography differ across the three panes

Visual and layout — nice-to-have

There is no shared subject and sender hierarchy, alignment, control
sizing or reading measure across the list and reader.

Fix: Prototype one, compare synthetic messages in light and dark at
narrow and wide sizes, and test Increase Contrast, Full Keyboard Access
and long names; measure text extents before changing row height.

### Unstyled HTML mail has no base presentation

Visual and layout — nice-to-have

Sanitized HTML shows with WebKit defaults: small margins and an
oversized blocked-image placeholder
([sanitizer](crates/sb-mime/src/render.rs),
[reader](apps/macos/Sweetbriar/Reader/HTMLReaderView.swift)). The dark
canvas has its own entry below.

Fix: Specify a restrained base font, spacing and overflow behaviour,
keeping sender inline styles and the content-blocking boundary; test no
styling, explicit colours, inline images and wide tables at the minimum
pane width.

### An HTML message is a white rectangle in Dark Mode

Aesthetics and theming — nice-to-have

Neither the sanitizer nor `HTMLReaderView` sets a canvas colour or
`color-scheme`, so an HTML message with no background of its own renders
as a white rectangle across the dark reader. A message that sets a text
colour but no background is the common case.

Fix: Have the sanitizer report whether the message sets a colour or a
background, and inject a small `color-scheme` and canvas style only for
one that sets neither; a spec line in 08 "Reader" covers it. A message
that sets its own colours keeps them.

### Account rail colours collide and monograms can be digits

Visual and layout — nice-to-have

`MessageRowPresentation.swift:195` takes `hash % 6` over a six-slot
palette, so three accounts in a unified list have about a 50 % chance
that two share a rail colour, the only colour cue. `monogram(for:)` takes
the first letter of the id's last `-` component, so `acct-2` renders "2".

Fix: Assign palette slots by account order in the window, and fall back
to the display name's first letter when the id component is not a
letter.

### "Close" on a ready import reads like "Cancel"

Usability — nice-to-have

At "Ready to import" the sheet shows Cancel Import, Close and Import
(`apps/macos/Sweetbriar/ImportSheetController.swift:208`). Close only
detaches the sheet: the job waits for confirmation, and the sheet
returns at the next launch (`ImportCoordinator.reattach`). Seen live.

Fix: Before the import starts, label it "Later" with a short note that
the import stays ready; keep "Close" while running and "Done" when
finished.

### Reply attributions quote the time in UTC

Usability — nice-to-have

"On Tue, 14 Nov 2023 22:13:20 +0000, Sender wrote:" is by spec/05, UTC so
the text never depends on the host zone
(`crates/sb-store/src/drafts.rs:338`), but it reads as machine output and
shifts the day for most users; the original offset is lost because Date
is stored as UTC milliseconds.

Fix: Spec decision: keep the original Date header's own offset
(host-independent, needs the raw field), or render in the user's zone at
draft creation, which is stable once written.

### A fresh local draft shows two unavailable-identity notes

Usability — nice-to-have

A new local draft says "Without a sending identity" in its top strip and
From control, plus "Color Wash appearance is unavailable for this
sending identity" under the editor (seen live)
([composer](apps/macos/Sweetbriar/Composer/ComposeWindowController.swift#L1422)).

Fix: One useful explanation of local saving near From, with blocking and
appearance messages kept for the condition they describe; consider an
optional Cc/Bcc disclosure; revise the composer contract first.

### Composer and Settings chrome could be calmer

Usability — nice-to-have

The composer's commands are one row of equal buttons, and Settings is
the fixed tab window above.

Fix: Prototype a toolbar for Send, Attach and format with a menu for the
rest, lighter field separators, a borderless editor and a compact save
status; keep every command, warning and identifier, and compare small,
dark and VoiceOver behaviour before revising spec/08.

### The Send button has no prominence

Usability — nice-to-have

The composer's action row is six equal bezelled buttons (Plain,
Markdown, Attach…, Save, Send, Close Without Saving…), so Send reads
like the others.

Fix: Make Send the window's default button in the trailing corner, and
separate the secondary actions from the format switch.

### A saved view's scope isn't shown before saving

Usability — nice-to-have

A scoped search saved as a view runs over all accounts.

Fix: Show the resulting scope in the sheet when it differs from the
active search; if persistent scope is wanted, revise the contract and
keep older views' meaning.

### Compatibility isn't explained before account setup

Usability — nice-to-have

Nothing explains the direct Proton workflow, local archive behaviour and
the supported Apple Mail and mbox imports before setup.

Fix: Document them in the README and first-run guidance, and link backup
and import help at the action.

### A snippet can repeat the subject

Usability — nice-to-have

A message whose first body line equals its subject shows it twice (seen
live: "Your receipt from Harbor Coffee Co.").

Fix: In `sb-mime`'s summary, skip that line and take the next, with a
spec line in 07 for the snippet's rule.

### Numeric prose can look like a link's host

Usability — nice-to-have

The link warning's label-host detector can read dotted numeric prose,
such as a version number, as a host and report a misleading mismatch
([host detection](crates/sb-mime/src/render.rs#L601)).

Fix: Reproduce with real labels first; keep detection of IPv4 addresses,
domains and IDNs, and never suppress a genuine spoofing warning.

### Plain-text quote levels rely on coloured italics

Usability — nice-to-have

Plain-text quotes show as coloured italic text with visible `>` markers
(seen live).

Fix: Prototype accessible quote bars and signature de-emphasis, keeping
copy and selection faithful to the source.

### Recipient warnings wait until editing ends

Usability — nice-to-have

Recipient safety-token warnings appear only when field editing ends, a
deliberate choice that protects native typing history
([recipients](apps/macos/Sweetbriar/Composer/RecipientField.swift)).

Fix: Explore earlier feedback only if focus, marked text and undo stay
intact; keep the end-edit test.

### Bold and Italic undo entries have no action name

Usability — nice-to-have

`apps/macos/Sweetbriar/Composer/ComposerTextView.swift:175` never calls
`setActionName`, unlike every other composer command, so Edit shows a
bare "Undo".

Fix: Name them "Bold" and "Italic".

### Publication buttons aren't labelled per attachment

Usability — nice-to-have

`apps/macos/Sweetbriar/Composer/ComposeAttachmentControls.swift:277` sets
only an identifier on Cancel and Dismiss, so with several publications
in flight VoiceOver cannot tell which row a button belongs to.

Fix: Label each with its file name.

### The reader gives no note-saved cue

Usability — nice-to-have

A note is saved on end-editing and the close path commits it, but there
is no visible confirmation; a user who types a note and clicks another
row sees the note appear elsewhere with no feedback that it was written.

Fix: A brief saved cue in the reader status line, and test the
end-editing, navigation and close paths.

### Each sidebar and list row is several VoiceOver stops

Usability — nice-to-have

A sidebar row exposes its label ("Inbox, 1 unread") and then its title,
badge and symbol as children, the symbol described by its default name
("move" for every folder, "Document page" for Drafts), and a message row
likewise exposes its fields and markers after the row label
([sidebar cell](apps/macos/Sweetbriar/SidebarViewController.swift#L789),
[row cell](apps/macos/Sweetbriar/AppKitPrototypeList.swift#L524)). Hiding
the symbol with `setAccessibilityElement(false)` was tried and failed.

Fix: Make each cell one element with no children and a complete label;
check which XCUITests read the badge
(`SidebarAppearanceTests.theUnreadBadgeKeepsItsCountAccessible`) and
verify with a VoiceOver pass.

### Account monograms meet only the marker's 3:1 floor

Aesthetics and theming — nice-to-have

The monogram letter is drawn in the marker colour on the strip fill
(`apps/macos/Sweetbriar/SidebarViewController.swift:699`,
`apps/macos/Sweetbriar/AccountChip.swift:57`). Measured on the default
blue in Dark Mode: `#1A7EBE` on `#04314E`, 3.07:1, while the chip's label
reaches 13.5:1. spec/08 asks 3:1 for the marker, but an 11 pt bold
letter is text, and the sidebar's account header is where the monogram
carries the identity at a glance.

Fix: Design decision for research 15: draw the letter in the marker's
ink (black or white, already in the bundle) on a marker-coloured disc,
or solve the letter for 4.5:1 against the strip.

### The tinted header's secondary text loses its contrast

Aesthetics and theming — nice-to-have

`renderHeader` passes `tint.foreground.withAlphaComponent(0.75)` as the
secondary colour in a tinted message window; the core solves the
foreground for 4.5:1 at full opacity, and blended it no longer meets it
([header tint](apps/macos/Sweetbriar/Reader/ReaderViewController.swift#L525)).

Fix: Pass the solved foreground for both.

### The app icon set is thin at small sizes

Aesthetics and theming — nice-to-have

`AppIcon.appiconset` derives 16 to 1024 px from one 1024 px raster
(`media-sources/icon.png`).

Fix: A dedicated 16/32 px master or a vector master for the small end.

### "What time was it for them?"

Ideas — nice-to-have

Hovering the reader's date shows the sender's local time from the
original Date header's offset ("09:14 in their time zone, 01:14
yours"): purely local, a small delight for international mail.

Fix: Keep the header's offset at extraction and show it in the date's
tooltip.

### Fold long quoted history

Ideas — nice-to-have

In the plain-text and Reading views, a run of more than about 20 quoted
lines collapses to one "▸ 42 quoted lines" disclosure that remembers its
state per message, complementing quote bars.

Fix: Fold at render time and keep copy and selection faithful once
expanded.

### "Since you last looked"

Ideas — nice-to-have

After a long absence, a quiet line at the top of the Unified Inbox ("12
new · 3 filed by you · 1 sent") that disappears on the first scroll,
built from list generations and filing intents, so nothing new is
stored.

Fix: Prototype behind a setting.

### A blooming Dock briar

Ideas — nice-to-have

The Dock tile's rose opens petal by petal as the Inbox approaches zero
unread, from the existing badge count and an `NSDockTile` content view,
honouring Reduce Motion. Playful and optional: an owner design call.

Fix: Prototype with art.

### A Calm Inbox opening view

Ideas — nice-to-have

An opt-in view showing only messages from people, with everything else
behind an "Everything else" row; the engine already classifies automated
senders for the recipient fence.

Fix: One toggle in Settings → Reading.

### An Out Box that reads like a sent-items log

Ideas — nice-to-have

A small timeline of each intent's state, the retry schedule and a
per-row "why it hasn't sent" note, all from the intent lifecycle.

Fix: Presentation only, over the existing data.

### A coverage ring in the sidebar health row

Ideas — nice-to-have

A tiny ring showing the fraction of Proton messages acquired, in the
account's colour, instead of a line of text.

Fix: Owner design decision first.

### A keyboard-first command strip over the list

Ideas — nice-to-have

When the list has focus, a single line showing the shortcuts for the
selection's available commands fades in on the first arrow key of a
session and out after a few seconds.

Fix: Cheap; it teaches the app.

### Per-mailbox accent hues from the account colour

Ideas — nice-to-have

Each mailbox's sidebar tint as a low-saturation hue rotation of its
account colour, adding structure without a new colour system.

Fix: Prototype and check contrast.

### Reading progress and estimated read time

Ideas — nice-to-have

A word count and "3 min read" under the subject, from one pass over the
semantic document the Reading view already renders.

Fix: Show it in the Reading view only.

### An attachment preview strip

Ideas — nice-to-have

A horizontal strip of thumbnail tiles under the subject instead of a
vertical list; images already have bytes in the manifest.

Fix: Prototype beside the reader-share work above.

### A discreet "slow" pill

Ideas — nice-to-have

When a p95 span in the opt-in latency log exceeds its spec/08 budget, a
small pill in the window subtitle lets the owner notice a regression
without opening a report.

Fix: Behind the latency log's setting.

### Sound restraint

Ideas — nice-to-have

The app plays no sounds. A single, quiet, optional send confirmation
would be enough.

Fix: Owner decision; off by default.

### Hover quick actions on message rows

Ideas — nice-to-have

`HoverRowView` (#607) supplies the hook: a trailing Archive, Trash and
Mark Read group fading in with the fill, routed through the
`MessageContextAction` admission the context menu and swipes (#579) use.

Fix: Keep it clear of selection, drag, context-click targeting and the
hand layout, and keep every action reachable from menu, swipe and
keyboard.

### Sender rhythm

Ideas — nice-to-have

The reader header shows when a sender usually writes ("usually
mornings"), derived locally from the archive and never sent or stored
elsewhere.

Fix: Prototype from the list rows' dates.

### A quiet-hours triage view

Ideas — nice-to-have

A menu extra gathering mail that arrived overnight into one temporary
view with Archive, Reply and Keep as three large keys, from the
saved-view and filing machinery.

Fix: An arrangement of existing pieces, not a new model.

### A message postcard in the Reading view

Ideas — nice-to-have

The sender's most recent other message as a small quoted card at the
bottom of the Reading view, reusing `ReadingRenderer`.

Fix: Prototype.

### Typing-first compose

Ideas — nice-to-have

For quick replies, less chrome: subject optional until Send, recipients
as tokens only when needed, body focused first, every field still
reachable and every safety check intact.

Fix: Prototype behind a setting.

### A local focus score

Ideas — nice-to-have

A diagnostic-only measure (response time, thread depth) in Activity,
never sent, to explain why a mailbox feels heavy, labelled as an
estimate.

Fix: Prototype.

### A "where did that go?" filing timeline

Ideas — nice-to-have

A one-key timeline of recent filing actions with jump-back, from the
undo toast and the durable intents, turning the ten-second undo into a
browsable safety net.

Fix: Prototype over the intent records.

### Animated account wash on sidebar selection

Ideas — nice-to-have

Mirror the composer's crossfade when the list changes account, honouring
Reduce Motion.

Fix: Small; connects the colour system across surfaces.

### A quiet account wash behind the Reading view

Ideas — nice-to-have

A message window's header tint is solved for contrast, but the reader
body keeps its own surface. A subtle per-account wash behind the Reading
view (never behind sender HTML, which draws its own colours) could make
the pane feel continuous.

Fix: Prototype an opt-in wash and compare both appearances, Increase
Contrast and Reduce Transparency.

### Copy a passage as a Markdown citation

Ideas — nice-to-have

A reader context action copying the selected passage as a Markdown
block quote with its subject and date, the sender address optional.

Fix: Native reader selection and the standard clipboard; make sure
metadata cannot change the Markdown structure.

### Move all from this sender

Ideas — nice-to-have

A row context command with the filing toast's Undo, over the existing
selection-token path.

Fix: Prototype.

### Sender monograms

Ideas — nice-to-have

Monograms in the reader header and the list coloured by the sender's
domain, never by an account colour, so account colours keep their
meaning.

Fix: Prototype.

### Experiments worth a spike

Ideas — nice-to-have

- A subtle briar-rose empty-inbox illustration, still under Reduce
  Motion, compared with the welcome island.
- An account-coloured compose insertion point, only where its contrast
  holds in both appearances.
- Export a conversation as Markdown with stable attribution, and a
  distraction-reduced composer that keeps every field reachable.
- A collapsible original-message preview while replying, and a
  restrained optional haptic when a drag lands on a valid filing target.
- A tracking-pixel label only with evidence beyond image size or hidden
  styling; keep the factual blocked-content count.
- App Intents for composing, searching and opening a mailbox, a Share
  extension, account Focus filters and opt-in Spotlight indexing of
  headers, after specifying authorisation, retention and privacy.

Fix: Specify privacy and semantics before any of them.

---

## Verified non-bugs (do not re-report)

- The search strip's visibility is checked live and behaves per spec.
- `ListWindowModel` fires `onIndexChanged` twice on open, for the
  provisional prefix and then the exact index; both are needed so the
  list redraws when provisional ids are replaced, so the two reloads on
  open are intended.
- A new-mail subscription doesn't fail on a transient Proton network
  error: `next` ends on engine shutdown or a concurrent wait, and the
  notifier is its sole caller
  ([subscription](crates/sb-engine/src/windows/subscribe.rs#L337)).
- Appearance's account controls are disabled as a group when the archive
  is read-only; the compose-cue controls get the same write state.
- A server's IDLE refusal ends the IMAP watcher and the scheduler falls
  back to polling, without looping
  ([watcher](crates/sb-engine/src/account_sync/idle.rs)).
- Sidebar health rows use static condition titles, not relative times;
  the Activity window's relative times have their own tick.
- The sidebar's SF Symbols are not stretched (the `AXImage` frame, 22x11,
  differs from the drawn glyph, 15x14); the reader pane's background
  matches the list pane's; the selected row's highlight draws normally
  while the window is key.
- With fresh roots and `-ApplePersistenceIgnoreState YES` the main window
  opened at 1,180 × 760, its default content size, on `2ab99fe0`, not at
  its 800 × 420 minimum.
- The reader collapses long To and Cc lists ("and 15 more", Show All
  Recipients) since #587, in the main reader too.
- The human-verification token is per `Client`, and each account's sync
  worker builds its own (`crates/sb-resources/src/proton.rs:444`); it is
  not shared across accounts.
- No settings or identity write can straddle a restore: the restore takes
  the `Engine` by value (`crates/sb-engine/src/engine/restore.rs`) and
  requires `Arc::try_unwrap` on the store handle, refusing while any
  other holder exists.
- The recipient fence covers Bcc: `revision_fence`
  (`crates/sb-engine/src/recipients.rs:182`) chains To, Cc and Bcc with no
  gate on To.
- A 401 on the send POST is not replayed: `interpret`
  (`crates/sb-engine/src/proton_send.rs:864`) maps `PreRequest` and
  `OutcomeUnknown` to `Unknown` once `send_requested` holds.
- Attachment names can't corrupt the multipart upload:
  `multipart_upload` (`crates/sb-proton/src/send_transport.rs:713`) writes
  Filename, MIMEType and ContentID as form-data part bodies, and the worker
  sanitises them first (`display_name()`, `cid()`).
- The HTML reader's isolation holds: a block-everything rule list with a
  `sweetbriar-cid:` exception, JavaScript off, a non-persistent store,
  exact navigation and response policies, refused redirects, and
  `createWebViewWith` returning nil
  (`apps/macos/Sweetbriar/Reader/HTMLReaderView.swift:150`).
- Durable writes use `F_FULLFSYNC` (`crates/sb-platform/src/fs.rs:615`).
- RUSTSEC-2026-0620 (`curve25519-dalek`'s AVX-512 backend) is
  unreachable: the backend compiles only with a nightly rustc on x86_64,
  and Sweetbriar builds on the stable pin for arm64.
- The mark-as-read delay (Settings → Reading) and the composer's spelling
  and grammar controls (Edit → Spelling and Grammar) exist.

## Notes for agents working on this Mac

- `cargo` is not on PATH: use
  `PATH=/Users/lkm/.rustup/toolchains/1.99.0-aarch64-apple-darwin/bin:$PATH`.
- `cargo xtask ffi` fails unless `CARGO_HOME` is the real registry path
  (`/Volumes/lexar-2tb-2026/KioxiaData/Rust/cargo`): `~/.cargo` is a
  symlink, and `askama`'s absolute template includes break through it.
- `check-layers` and the `xtask --test check_layers` tests need the
  nightly toolchain's `bin` first on PATH; with the stable `rustdoc`
  first they fail with "the option `document-hidden-items` is only
  accepted on the nightly compiler". Wipe `target/check-layers` between
  toolchains.
- A plain `xcodebuild` needs `rustc` on PATH (see that entry); with the
  toolchain on PATH, `xcodebuild test -project apps/macos/Sweetbriar.xcodeproj
  -scheme Sweetbriar -destination 'platform=macOS,arch=arm64'
  -only-testing:SweetbriarTests CODE_SIGN_IDENTITY=-` runs the app-hosted
  bundle in about 90 s. Swift Testing names need their parentheses in
  `-only-testing` (`…/theTest()`), and file-scope tests have no suite
  name to filter by.
- `scripts/build.sh --debug` stages `dist/Sweetbriar.app` and opens
  `dist/` in the Finder; the XcodeGen step can rewrite
  `apps/macos/Sweetbriar/Info.plist`, so restore it if it is dirty.
- Paseo worktrees are not always exclusive: check `git reflog` and
  `git status`, and use a private worktree for multi-branch work.
- Other agents' apps share the screen. App-hosted tests that need the
  foreground fail spuriously while another app holds it, and
  `desktop` clicks into an occluded window need `--foreground` or a
  window-relative position; never click into another agent's window.
- SwiftUI builds no accessibility children for a hosting view without an
  assistive client, so app-hosted tests can't find SwiftUI controls by
  identifier; measure layout with `sizeThatFits` instead.
