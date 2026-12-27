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
review of `2ab99fe0` (2026-12-01), the Longcat1 pass of the same
commit, the Longcat2 pass of the same commit, and the Longcat3 pass of
the same commit. The Opus review read the code and drove a Debug build
over a 240-message synthetic import in Dark Mode; the Longcat1 pass
built the app and ran the app-hosted suites, and its findings are open as
PRs #632, #633, #636, #637, #640, #642, #646, #648 and #651; the
Longcat2 pass's four open pull requests (#631, #645, #649 and #650)
carry its fixes; the Longcat3 pass's open pull requests (#630, #638,
#643, #647, #652, #653, #654, #655 and #656) carry its fixes.

The second pass over `fa4f3698` (2026-12-27) covered reading, search,
command and filing palettes, Activity, signatures, imports, backups and
Proton queue selection. PRs #848, #849, #850, #851, #852, #853, #854
and #855 carry the eight independent changes. The combined build
passed all 619 bridge tests and 769 app-hosted tests. The Proton
queue measurements below isolate SQL and still need worker tests.

The independent friendly-wasp pass of `fdcbd569` (2026-12-27) reviewed
the native shell, bridge models, provider paths and Rust hot paths. Its
attachment click, compose cascade, tinted-header contrast and HTML Find
IME fixes are open as PRs #822, #823, #821 and #820, so those entries
have left this file. The pass added the restore-admission, pane-focus,
account-chip, prepared-body and rule-list retry findings below, plus
five measurement-led performance leads. It built a Debug app and ran
focused native tests; a shared-host full gate hit SQLite lock failures
and a long crash-cut stall, so hosted CI remains the authority for
those pull requests.

The DeepSeek V4.1 Flash pass of `7d381104` (2026-12-08) added the
reader note-guard and attachment mouse-down findings and three ideas;
its fixes are open as PRs #694 (undo names), #695 (publication
labels), #696 (import Later), #697 (date refresh) and #698 (attachment
size formatter), so the four entries those cover have left this file.

The independent friendly-wasp pass of `7d381104` (2026-12-08) reviewed
the native shell, bridge models and Rust hot paths, and rendered a
private Debug build over a two-message synthetic import in Dark Mode.
Its draft-load retry, row-observer lifecycle, Local Archive empty state
and collapsed Search coverage fixes are open as PRs #702, #700, #699 and
#710. The Local Archive portion of the empty-state entry below is
therefore removed; the remaining bare reader, Drafts and Out Box states
stay in the backlog.

The Mistral Vibe pass of `7d381104` (2026-12-08) reviewed the AppKit
shell, the Swift bridge and the Rust hot paths against spec/08 and the
core specs. Its quirks-mode reader finding and its un-removed clip-view
observer finding are open as PRs #701 and #703, so those entries have
left this file; the pane-focus, account-label, unread-badge and idea
entries below are its remaining findings.

A second friendly-wasp pass of `7d381104` (2026-12-08) read the
native shell, the bridge models and the Rust hot paths, and drove a
Debug build over a 240-message synthetic import. Its reader text size,
its reader measure, its "Mark All as Read" and its re-armed pending
mark are open as PRs #707, #715, #713 and #714, so those entries have
left this file. It also
checked the observers the row cells and the list register and found
them harmless on current macOS (see the verified non-bugs below), and
left the reader's measure, the reader's header and the rows' hierarchy
below as its remaining findings.

The MiniMax-M4 pass of `7d381104` (2026-12-08) read the AppKit shell,
the Swift bridge models, the reader, the composer, search and the Rust
rendition and list paths, and drove a Debug build over a 150-message
synthetic import in Dark Mode. Its fixes are open as PRs #708 (sender
HTML readable in Dark Mode, with a base font), #716 (a reader note
saved when its window closes), #717 (the Undo Send hold's deadline),
#718 (wrapping status lines), #719 (the tag field's Add button), #720
("Yesterday" and weekday row dates) and #721 (notification
authorization before its reads), so those entries have left this file
or never entered it. Its remaining findings are the sanitizer's lost
body styles, the search rows that never show why a message matched, six
Proton and IMAP robustness entries, and the leads below.

The Opus 5.5 pass of `7d381104` (2026-12-08) drove a Debug build over a
synthetic 320-message `.mbox` import (plain text, HTML newsletters,
receipts, Gmail-style bare HTML, attachments, long threads, Japanese,
Arabic and emoji) in Dark Mode at 1300 × 820 pt and at the first-run
size, read the reader, list, composer, search, settings, IMAP worker and
snippet paths, and checked helper reviews of every subsystem against the
code. Its fixes are open as PRs #704 (row snippets past the first line
break), #705 (a note being edited when its window closes), #706 (HTML
mail readable on a dark canvas, with a base font), #709 (Try Again after
a failed list open), #723 (a resting IMAP worker woken by local changes,
and interrupted IMAP intents recovered and reconciled before a retry),
#725 (Mailbox → Get New Mail), #722 (Add IMAP Account in the welcome and
Settings), #726 (Activity cancelling IMAP filing intents) and #724 (a
restore marking open send recipients unknown). #723 also fixes "An
interrupted IMAP intent stays in flight for good", which has left this
file, and a generic move or copy that the server answered without
`COPYUID` being sent again. #706 was chosen over #708 for unstyled HTML
in Dark Mode. #705 and #716 are alternative fixes for a note typed into a
closing window, and #720 covers the row dates this pass also noticed.
Its remaining findings are below; entries only helper reviews vouch for
say so. It ran no VoiceOver, Light Mode, real-account or Release-timing
checks.

A comparison with another open-source mail client (2026-12-26), by its
behaviour only, led to faster and steadier IMAP and Proton sync, a local
event log, a sender warning, Send Later with reply reminders, signatures,
a command palette, `mailto:` links, whole forwards, provider hints during
setup and a password change for IMAP accounts. PRs #749 to #754 and the
`stack-20261226` ones carry them, so the entries they settle have left
this file. Its remaining finding is the macOS 27 UI tests below.

The Mistral Vibe pass of `fdcbd569` (2026-12-27) read the AppKit shell,
the Swift bridge models and the Rust hot paths. Its notification-sound
and filing-toast accessibility fixes are open as PRs #789 and #790, so
those entries have left this file. Its remaining findings are the
NetworkRoute gateway comparison, the HangWatch `print` diagnostics, the
IntegrityBanner re-measure, the monogram empty-id fallback, the Out Box
and Drafts row heights, and the ideas below.

The Claude Opus 5.6 pass of `fdcbd569` (2026-12-27) read the shell, the
bridge and the sync workers, and drove a Debug build over a 260-message
synthetic import in Dark Mode. Its fixes are open as PRs #793 (one
unusable Microsoft 365 item), #798 (read and star for IMAP), #799
(quitting right after Send), #800 (a body whose web process ended), #801
(links in plain text), #802 (the list's rows), #803 (IMAP health in the
sidebar), #804 (deleting drafts), #805 (saving attachments), #806
(shortcuts in help tags), #807 (forgotten attachments) and #808 (late
new-mail banners). The entries they settle have left this file.

The DeepSeek V4 review pass of `c4719c3b` (2026-12-27) read the recent
Microsoft Graph, IMAP, import, compose, reader, list and diagnostic
changes against spec/04, 05, 06, 08 and 10, and built the Debug macOS
app with independent Rust and DerivedData directories. Its focused
Swift tests passed; a full workspace Rust test run hit shared-machine
timing timeouts while several agents built concurrently. Rendered
visual checks were blocked because another agent held the desktop
lease, so its visual entries are source/layout findings. The UI-smell
scan's two hints were false positives in context (the command palette's
symbol-key map and required sign-in disclosure); MiniMax helper reviews
hit the shared plan's token limit. Its fixes are open as PRs #795
(Microsoft 365 sidebar reauthorization), #797 (provider-aware IMAP
password change), #813 (legacy automatic-reply headers), #816 (stale
IMAP server fields) and #818 (Import Accounts row clipping). Its
remaining findings are below.

The deepseek-3 pass of `dee13ea3` (2026-12-27) read the Microsoft 365
sync and send paths, compose send state, the AppKit list/sidebar/search
shell, account sheets, notifications, settings, and the HTML and IMAP
edge paths, and rendered a private Debug build over `fixtures/fidelity`
in Dark Mode. Its fixes are open as PRs #794 (Microsoft 365 `@removed`),
#796 (committed compose sends), #809 (selected-row text), #810 (nested
folder paths), #812 (IMAP Activity labels), #814 (gone chosen folders),
#815 (answered-send time) and #819 (sheet admission), so those entries
have left this file. The GLM 5.3 review workflow failed at startup for
these PRs, so no automated review findings were posted. Its remaining
fresh findings are the Microsoft 365 folder-delta, send-queue and
legacy-sender entries, the HTML fallback, immediate AUTHENTICATE
classification, the Settings minimum, and three ideas below.

The deepseek-1 pass of `fdcbd569` (2026-12-27) read the recent Microsoft
365, generic IMAP, import, reply, signature, command-palette,
nested-folder and hidden-HTML work, built a private Debug app and drove
it over a fresh archive and a synthetic import in Dark Mode at
1333 × 420 pt. It rendered the welcome, import, import-finished, message
list, reader, Settings Appearance/Accounts and both Microsoft 365 setup
forms. Its fixes are open in PRs #817 (Graph role copies), #825 (removed
Graph folders), #827 (IMAP NOTIFY `STATUS`), #830 (organization
registration guidance), #832 (nested Search scope labels), #834
(signature Cancel), #835 (Keyboard Shortcuts catalog), #837 (palette
Escape), #838 (Accounts folder retry) and #841 (Graph admission sign-in
errors), so those entries have left this file. The rendered pass found
clear hierarchy and contrast on the welcome screen, where every action
and link fit at minimum height with no decorative noise; readable
import-summary text with blue default Import/Done buttons; clean list
rows with tail-truncated snippets and no account rail on the one-account
Local Archive list; compact, unclipped reader controls; native-looking
Settings chrome with no clipping; and both Microsoft 365 setup forms
fitting and wrapping in Dark Mode. The UI-smell scan reported no common
tells. It confirmed the import actions' left alignment, the finished
import sheet's missing mailbox exit, the reader's roughly 80 pt body at
minimum height, the account colour editor remaining under Appearance, a
sparse Accounts tab at 780 pt width, and the organization-registration
form's redirect and permission gap (addressed by #830). Composer,
Search, nested-folder menus, Command Palette, Light Mode, Increase
Contrast, Reduce Motion, VoiceOver and compact-width layout were not
rendered, so notes about them remain code-only.

The independent step-5-2 pass of `fdcbd569` (2026-12-27) read the native
shell, bridge models and Rust send/search/reader paths, and drove a
private Debug build over a 12-message synthetic mailbox in Dark Mode.
The window rendered at 841 × 420 pt because local instances share the
`MainWindow` autosave frame; this exercised the compact layout rather
than a true default-size window. It confirmed the unread gutter,
Search action truncation, reader-metadata crowding, bare empty states,
compose-window overlap and repeated identity copy recorded below. Its
fixes are merged in PR #845 (Graph ready-send backlog) and open in PR
#857 (reader note save across synchronous close). Helper reviews failed
at provider balance/rate limits and contributed no findings. Light Mode,
VoiceOver, Increase Contrast, Reduce Motion, a true 1100 × 700 window,
real-provider qualification and owner-data timings were not checked.

The GLM 5.4 pass of `fdcbd569` (2026-12-27) read the Microsoft Graph
transport and worker, the list, reader, composer and menu code, and
drove a Debug build over 20 synthetic messages in Dark Mode at 1180 ×
760 pt and at the minimum size, from the background: no click reached a
sheet, so its visual findings come from window captures and posted key
events. Its fixes are open as PRs #863 (a slow Microsoft 365 download
no longer stalls an account), #867 (an answer that is no message is
recorded), #870 (the HTML body starts at the header's edge) and #875
(Message → Next Message and Previous Message, the other key the reader
focus entry asked for, so that entry has left this file). DeepSeek V4
Pro reviewed #863, #867 and #875 read-only; its findings are answered
in each PR's second commit. #870 had no helper review. Its remaining
findings are the compose-window close lead, the Out Box notifier's
polling, the silent rename, the Microsoft 365 sheet's size and the
Graph page-with-both-links lead below. MiniMax M4's route answered
"Token Plan usage limit reached" that day.

The DeepSeek V4.1 Flash pass (`deepseek-2`) of `fdcbd569` (2026-12-27)
reviewed the IMAP, Proton, Graph, send, reconstruction, notification,
settings and composer paths, built the Debug arm64 app, and drove it in
Dark Mode at 1316 × 700 pt and at the 800 × 420 minimum. The welcome,
import, list, reader, Settings, composer and Activity surfaces rendered
without new clipping; the pass recorded the tall Appearance colour
column and Activity's stale `0 of 0` coverage, and left Light Mode,
VoiceOver and real-provider qualification for later work. Its fixes are
open as PRs #811 (Proton retry halt), #824 (IMAP COPYUID), #826
(`mailto:` identity), #828 (committed reader metadata), #829 (IMAP
health wording), #831 (IMAP sidebar health), #833 (IMAP manual flags),
#836 (scheduled-send key), #839 (Drafts selection), #842 (Graph read
retry), #843 (Search selection), #844 (startup pane choice), #846
(OAuth scope), #847 (scheduled reminder freeze), #856 (external-editor
settle), #858 (IME autosave), #859 (Graph send boundaries), #860
(Graph removals), #861 (redacted sign-in URL), #862 (send queue time),
#864 (Graph connect replay), #865 (new-mail race), #866 (Reduce Motion
hover), #868 (Activity refresh), #869 (read-only Diagnostics), #871
(Out Box VoiceOver time), #872 (palette overflow), #874 (fence plate),
#876 (reconstruction preflight), #877 (Out Box notification
withdrawal), #878 (saved-view save race) and #879 (account settings
stale reads), so those entries have left this file. Its remaining
findings are below, including detailed IMAP/Proton robustness work,
Graph/IMAP notifications, settings refresh failures and composer
polish.

The independent SWE-1 pass of `fdcbd569` (2026-12-27) read the macOS
shell, Swift bridge, Rust lease/search/sync paths and current backlog. It
did not use real account data or visually inspect a rendered window. Its
attachment lease filename fix is open as PR #880, the missing-placeholder
copy as #881, settings Return as #882, search coverage wrapping as #883
and import-sheet actions as #884, so those entries have left this file.
The Rust gate passed for #880 and the unchanged UI workspace; a composite
macOS test build compiled the Sweetbriar, SweetbriarSmoke and
SweetbriarBackups schemes and passed all 766 app-hosted tests. Its
remaining fresh findings are the Microsoft 365 sheet completion surface,
collapsed-sidebar growth and blank-draft close decision below; the rest
duplicated entries already here or work already open. A duplicate
attachment mouse-up branch was not opened because #805 already carries
that behavior.

The independent step-5-3 pass of `c4719c3b` (2026-12-27) reviewed the
native shell, reader, composer, search, account, notification, backup and
import surfaces, the Swift bridge models, and the Rust list, search, MIME,
Proton and Microsoft Graph paths. Helper reviews were attempted through
the approved MiniMax, Devin and Step routes but produced no findings
because of provider limits or non-interactive permission refusals. The
desktop lease was held by another agent, so no screenshot or rendered
visual claim is made; the UX source scan found only two false positives.
Its fixes are open as PRs #840 (the answered scheduled-send notification
title), #873 (a horizontal scroller for every reader tag) and #885
(typing-driven HTML Find debouncing with immediate keyboard navigation).
The tag-picker and Find entries have therefore left this file; the Find
entry's separate eager-web-view performance item remains below. The
pass's other observations duplicated existing backlog entries, including
Proton write-budget and restore races, hostile-CSS limits, search and
list scalability, reader layout, attachment handling and missing mail
features, so no duplicate entries were added. Local verification included
a Debug macOS build, focused and full SavedViewUITests and HTML Find
suites from an internal-disk test copy, and the Rust gate. One parallel
FFI test hit a shared-host SQLite lock and passed when rerun serially;
hosted CI remains the authority for the three open pull requests.

No blocking finding is open. The earlier cargo-deny failure on
RUSTSEC-2026-0620 is no longer failing current CI.

---

## December 8 review

The review at `7d381104` traced the macOS list, search, reader, composer,
settings, notifications and import paths alongside the Rust and Swift
bridge code. In a Dark Mode walkthrough with a two-message synthetic
import, the app opened both the import sheet and a message body. The
819 × 470 pt window retained a reader about 318 pt wide. The toolbar
collapsed Search to an icon and the title cut off the mailbox count.
The compose window focused To, with the repeated identity messages
described below. The walkthrough used the current Swift build with a
December 6 Rust library. The focused reader tests and a second Dark
Mode walkthrough of an HTML-only message used a rebuilt core.
Light Mode, VoiceOver, real providers and latency budgets still need
qualification.

Pull requests #711, #712 carry the findings addressed in code.

## Important

### Compose restoration can give up before archive health is ready

Bugs — important

`ComposeRestorer` waits only for `ComposeWindows` to attach during
launch. `ComposeWindows.openStored` then calls `backups.beginCompose()`
and returns nil when the first health read has not completed
(`apps/macos/Sweetbriar/Composer/ComposeWindows.swift:159`). A saved
compose window is silently not restored, contrary to spec/08's promise
that restoration waits for the archive to open.

Fix: Queue restoration until compose admission is available, as
`MailtoOpener` does for email links. Refuse only on permanent admission
failure, quit or restore. Test restoration before health, after sound
health, and under read-only or closed health.

### Pane switches can leave keyboard focus in a hidden view

Bugs — important

`ListPaneController.show` only toggles child visibility
(`apps/macos/Sweetbriar/DraftsListViewController.swift:305`). Switching
from Messages to Drafts or Out Box while the table or search editor has
focus hides the first responder without moving focus. Arrow keys and
typing can then target hidden UI; switching back has the same problem.

Fix: After the visibility change, move focus to the incoming pane when
the outgoing first responder is inside the hidden child. Test the
messages table, search editor and both return paths.

### A listed page or event chunk over the write budget stalls Proton sync for good

Bugs — important

`crates/sb-engine/src/proton_sync.rs:57` fetches listing pages of
`PAGE_SIZE` (150) messages and `:74` splits event changes into writes of
the same count, while the store charges each message
`raw_metadata.len() + 1024` against `MAX_HEADER_BATCH_BYTES` (2 MiB) and
rejects the whole transaction when the page or chunk goes over
(`crates/sb-store/src/proton/listing.rs:244`,
`crates/sb-store/src/proton/events.rs:102`,
`crates/sb-store/src/sync/headers.rs:21`). Any `StoreError` becomes
`Halt::Retry` (`proton_sync.rs:126`-`:130`), so the listing checkpoint or
the event cursor never advances and the same page is fetched again for
good.

Scenario: 150 listed messages with 16 KiB of metadata each (long
`References` chains and labels) are about 2.4 MiB. The bootstrap never
passes that page and the event stream never moves. A single message
whose metadata alone exceeds 2 MiB stalls the same way.

Fix: split pages and event changes by the store's charged byte budget,
advancing the checkpoint or cursor only after the final sub-batch, and
give a single over-budget message a typed permanent failure instead of
an endless retry. Test with a fake server that returns one page over
budget.

### Skipping 500 mismatched Proton bodies can stall the queue

Bugs (Proton sync) · important

In `crates/sb-engine/src/proton_sync.rs`, `drain_bodies` fetches at most
500 rows before removing this run's skipped provider keys. If a body
response names a different message and the follow-up metadata lookup
returns nothing, `reread_metadata` leaves the original eligible. Once
the first 500 are all skipped, an empty filtered page sets `exhausted`.
Each poll starts at that same page. In a reduced SQLite fixture with
501 rows I used the store's query and simulated the worker's filter.
Successive reads yielded 120, 120, 120, 120, 20, 0 and 0 new keys.
The point query still found the oldest. This isolates the queue
logic. The full worker still needs a scripted provider test.

Extend `crates/sb-service/src/accounts/proton_tests/bodies.rs`. Seed
501 pending messages in newest-first order. Have the first 500 return
mismatched bodies and empty metadata. Prove that message 501 is
acquired without restarting and that the refused bodies are never
retried during that run. Move exclusion into bounded queue selection
or page past skipped rows. Preserve opened-message priority, current
key-generation filtering and the existing per-read limit.

### A stale Proton restore can pause an account a newer sign-in just opened

Bugs — important

`restore_proton_account` (`crates/sb-engine/src/proton.rs:583`) refreshes
the session over the network before it takes the sessions lock. Its
success path allows for a sign-in that ran meanwhile, but the settled
failure paths (`:607`, `:619`, `:636`) call `mark_session_refused`
unconditionally, and `pause_for_reason` updates an `active` account
(`crates/sb-store/src/proton.rs:434`-`:436`).

Scenario: launch starts restoring an old refresh token; the user signs in
again before Proton refuses the old one (10013). The new session becomes
active, then the stale restore pauses the account as "Sign in again".

Fix: before settling a restore failure, recheck under the sessions lock
that no newer session was installed, or serialize restores per account.
Prove it with a gated fake-server test that lets a sign-in land between
the refresh and its refusal.

### A settled Proton restore whose pause write fails leaves an active account with no worker

Bugs — important

`mark_session_refused` and `pause_for_secret_error`
(`crates/sb-engine/src/proton.rs:691`-`:710`) discard the result of the
pause write with `let _ =` and return. The caller then reports
`RestoreFailure::Settled`, which ends the worker
(`crates/sb-engine/src/proton_sync.rs:1436`). The ordinary Proton refusal
path retries when its pause write fails (`proton_sync.rs:1393`).

Scenario: Proton refuses the refresh token while SQLite is busy. The
pause write fails, the worker ends, and the sidebar shows an active
account that nothing syncs until the next launch.

Fix: return the write's result from both helpers and treat a failed
settled-state write as a transient restore failure that keeps the worker
retrying.

### Startup recovery for submitting Proton sends is best effort and never retried

Bugs — important

`recover_proton_submitting_at_startup`
(`crates/sb-engine/src/proton_sync.rs:318`-`:327`) wraps its write in
`let _ =` and start-up continues. `claim_send_attempt` takes only
`queued` attempts (`crates/sb-store/src/send.rs:676`), and no running
worker repeats the recovery.

Scenario: the process dies after claiming an attempt but before sending
it; on the next launch the one recovery write fails transiently. The
attempt stays `submitting` for good, and the live-attempt guard keeps
its revision from being sent again.

Fix: make the recovery a counted start-up step that must succeed before
workers claim sends, and retry it when it fails.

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

Notes from a later pass (2026-12-07): a relevance page already
streams in rank order when its tree has one score leaf (one positive
FTS leaf), reached from the root through AND only, and no other
driving leaf (spec/06; `rank_stream` in `counts.rs:336`,
`Reader::Rank` at `paging.rs:469`). A relevance page with no score
leaf orders by `occurrence_id` under the date page's walk-or-sort
rules. Every other relevance page scores and
sorts, a single score leaf beside another driving leaf included. With
several score leaves, the order is the sum of every matching leaf's
score, so the first page needs every hit's sum and "score only what
the page fetches" can't hold. What can
shrink is the set scored: the hits (the leaves' intersection, for
AND) rather than each leaf's whole match set. `search_ids` must still
list every hit for the window's exact index. Measure with
`search_timings` on a common-term pair before and after.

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

Waits on spec/07: "Lease tokens are ... never reused in a core's life;
each open returns a new lease", so handing back a live lease needs that
rule revised first. Within the rule, the rendered files can't simply
be copied into a fresh lease: the HTML rendition carries its lease's
token in every `sweetbriar-cid://<lease token>/<resource id>` URL
(spec/10; `publish_body` renders with `files.token()`), so a copy
would point at the old lease. A reuse has to cache what comes before
the token (the parsed render input, rendered again per lease) or
re-mint the token's URLs when it publishes, keyed by every rendering
input (acquisition, kind, the remote-content decision, the rule list)
and inside the live-lease quotas. The second render within one open
was fixed separately (#688).

### Reader latency waits on optional work; measure by rendition

Performance — important

The reader model awaits semantic extraction before showing the body
(`apps/macos/SweetbriarBridge/ReaderModel.swift:257` starts and awaits
`readingDocument(messageId:)`; View Source no longer does), and native
styling runs on the main actor.

Fix: Profile short plain, long quoted, large HTML and semantic messages
with the M6.4 log, recording first body, document-ready and
arrow-navigation p95 separately. If optional parsing dominates, show
Sender Layout first when the sender has no Reading-view preference, with
the toggle loading until ready. Keep remembered-sender behaviour and
verify lease retirement on navigation.

Measure acquisition and lease publication separately from semantic
extraction. Compare cached text, cached HTML, large quoted mail and a
gated fake acquisition. Record first-body p95 and skipped frames
during an arrow-key burst. Keep message data and filesystem paths out
of traces.

Plain-text quote styling copies the whole body three times on the main
actor (`apps/macos/Sweetbriar/Reader/QuoteDepth.swift:14-16`, called from
`PlainTextReaderView.swift:118-127` in text mode only); make it one pass
if the long-quoted profile shows it.

### Proton body acquisition holds every attachment's plaintext before the size limit

Performance — important

`Attempt::acquire_one` (`crates/sb-engine/src/proton_sync.rs:1000`-`:1035`)
downloads and decrypts every attachment a message lists and keeps each
one in memory. Each packet is capped at 30 MiB
(`crates/sb-proton/src/mail.rs:38`); the 100 MB whole-message limit is
applied later, by `reconstruct` (`crates/sb-mime/src/reconstruct.rs:89`).

Scenario: a message with forty 30 MB attachments puts 1.2 GB of
plaintext in memory before reconstruction rejects it.

Fix: enforce a cumulative decrypted-byte and attachment-count budget
before each download and decryption, failing as `TooLarge` as soon as
the reconstruction budget would be exceeded.

### Search rows never show why a message matched

Missing features — important

Seen live: a search for `summary` over 150 messages listed
`(no subject) / Hi,` as the top hit with nothing on the row to say
where the term is. Rows carry the stored snippet
(`d_list_rows.snippet`, the first body text), query terms are not
highlighted in the sender, subject or snippet, and a body match deeper
than the snippet is invisible. "A search hit cannot be revealed in its
mailbox" below is the other half of the problem.

Fix, in two steps:

1. Swift only: pass the query's positive terms from `SearchFieldModel`
   into `MessageRowFormatter` and draw the sender, subject and snippet
   with matched ranges emphasised; cache the attributed strings per row.
2. Core: for search pages, replace the snippet with a passage around the
   match. `crates/sb-store/src/query/counts/paging.rs:684` selects from
   `d_list_rows r` joined to the hit relation; a correlated
   `snippet(d_search_fts, …)` for the page's rows (200 at most) gives
   the text. Add the field to spec/07's row record first.

A hit in an attachment's name looks just as random: a search for
"lease" over a 320-message import listed 13 rows, some matching only
"Lease agreement.pdf". The passage can say so ("In attachment: Lease
agreement.pdf"). Measure the per-hit passage against spec/08's search
budget before shipping it.

### No keyboard way to move focus between the three panes

Missing features — important

The View menu carries ⌥⌘F (Search Mail, `MainMenu.swift`) and the
Mailbox menu ⌘1–⌘4, but no command moves keyboard focus sidebar → list →
reader; the only keyboard way back from a text field to the list is
Escape in the search field (`MessageListViewController.searchCancelled`,
`apps/macos/Sweetbriar/MessageListViewController.swift:369`). Full
Keyboard Access reaches the panes with Tab, but a dedicated cycle is the
idiomatic shortcut (Xcode's ⌘[ / ⌘], Safari's ⌃Tab).

Fix: View → "Move Focus to Next Pane" (⌃Tab) and "…Previous Pane"
(⇧⌃Tab), cycling the sidebar outline → list table → reader, handled in
`MainWindowController` through the responder chain and disabled in
message windows (one pane). List both in `ShortcutCatalog`
(`apps/macos/Sweetbriar/KeyboardShortcutHelp.swift`) and cover with
`MainWindowChromeTests`.

### The sanitizer drops the sender's body styles, so HTML mail loses its font and colour

Visual and layout — important

The sanitizer's tag allowlist has no `html`, `head` or `body`
(`crates/sb-mime/src/render.rs:22`-`:72`), `<style>` is dropped with its
content (`:73`-`:104`), and `bgcolor` is not an allowed attribute
(`:106`-`:130`). A message that sets its font, size, colour and
background on `<body style=…>` or in a `<head><style>` block arrives as
a bare fragment: WebKit's default serif, size and black text. Seen live
on a synthetic message with `font-family:-apple-system,…;color:#222` on
`body`: the rendition file held only `<p>Hello,</p>…` with no `style`
anywhere.

PR #706 makes the result readable (a base font, and a canvas chosen
from what the surviving markup paints), but the sender's own
typography is still lost.

Fix: let the sanitizer emit `body` with its filtered `style`, and
`bgcolor` and `text` as CSS, or hoist them onto a wrapper through the
same CSS sanitizer as other `style` attributes, so the message's own
font and colours survive. This is security-surface work: run it through
the hostile corpus and keep the CSS property allowlist.

### Give the reader body a consistent share of the window

Visual and layout — important

Above every body the reader stacks a full-width bordered tag field, an
"Add a note" editor and the rendition controls
(`apps/macos/Sweetbriar/Reader/ReaderViewController.swift:128`-`:147`),
about 220 pt before the body; the header also stacks address lines,
account, attachments and status. Seen live on every message; in the
private `fdcbd569` walkthrough at 1333 × 420 pt, the body received only
about 80 pt of visible height. The step-5-2 walkthrough at 841 × 420 pt
measured about 131 pt for a plain body and 96 pt for an HTML body below
the header, account chip, tag field, note editor and rendition controls.
Long recipient lists already collapse (PR #587); the attachment list,
always-on tags and note remain.

Fix: Show the tag picker as chips with a small add button and the note
as a single line until used, and put many attachments behind an
accessible disclosure. spec/08 requires both controls present, not
large. Test 20 attachments, 12 tags and long addresses at the minimum
pane width: a readable first body screen, a reachable attachment action
and VoiceOver access to everything disclosed. In a 280–350 pt reader,
align secondary metadata on shared insets and compare native
rendition controls under inactive-window, keyboard-focus, Dark Mode
and Increase Contrast states.

### Reader, Drafts and Out Box empty states are still bare

Usability — important

The reader's "No message selected", the sidebar's empty states and
`AccountsSettingsView`'s "No accounts available." are bare text. The
Local Archive guidance after an import is handled by PR #699; these
other states still lack a shared, actionable presentation.

Fix: Use one shared empty-state view (tertiary symbol, title, one
optional hint) for the reader, Drafts and Out Box, keeping "Opening…"
and failures separate. Distinguish an empty mailbox, no selection and
a zero-hit search with incomplete coverage. Test clean roots, an empty
mailbox beside a full one, and an incomplete zero-hit search.

### Explain how to recover a missing reader body

Usability — important

The reader has an error area and a body availability state, and the
sidebar already knows when an account is paused or needs sign-in.
Use those signals to explain whether mail is cached, pending download,
or currently unavailable. Offer the concrete next action, such as Resume
Sync or Retry Download, where the account can perform it. Preserve the
existing body-acquisition rules. Test a cached message and a header-only
message side by side in a fake paused or offline account, plus retry
after recovery.

### Failed identity-mismatch fencing can let IMAP intents mutate a reused UID

Bugs (important)

On a body/provider-id mismatch, `acquire_one` discards the write that
quarantines the occurrence's intents (`account_sync/bodies.rs:224-239`).
The periodic identity check also discards the `apply_identity_check`
write result before marking the check complete
(`account_sync/pass.rs:441-452,580-598`). The queue drains intents
before bodies. A transient writer failure can therefore leave the old
occurrence `present` and let a later flag or move act on the server
UID's replacement message.

Fix: Propagate both write failures. Mark the identity check complete
only after `apply_identity_check` commits, leave it due and block header
checkpoint progress otherwise, and do not drain that occurrence's
intents until mismatch quarantine is durable.

Tests: Seed a pending generic-IMAP intent, return a mismatched body and
provider id, inject a `Busy` failure into the first quarantine or
identity write, and assert no remote mutation is sent, the check is
retried, and the intent is durably quarantined before work resumes.

### A crash or failed write can lose the multi-mailbox epoch-change breaker

Bugs (important)

`resolve_epoch_change` commits each mailbox's new epoch before
`open_epoch_change_event` runs for the whole account
(`account_sync/pass.rs:240-280`). The event write is discarded with
`let _ =`, and the changed-mailbox list is only in memory
(`sync/epoch.rs:56-129,200-236`). A crash or store failure between
epoch resolution and the event insert leaves epochs advanced with no
breaker event, so the user never sees the whole-account rebuild
explanation.

Fix: Persist pending epoch changes durably and create the breaker event
atomically with, or through a recoverable state machine from, epoch
resolution. Propagate event-write failure so the pass stays retryable.

Tests: Change UIDVALIDITY on two mailboxes, crash or inject a failure
after both resolutions before event insertion, reopen, and assert
exactly one open `epoch_change` event exists. Inject `Busy` on the event
write and assert retry.

### Proton queueing can adopt a newer identity generation than preflight

Bugs (important)

`queue_draft` validates the identity, composes and publishes MIME, then
queues (`send.rs:243-259,300-342`). `hold_draft` reads the account's
current `config_generation` and stamps it on the new attempt
(`sb-store/src/send.rs:460-505,793-849`). If an identity refresh during
publication makes the selected identity unavailable or changes its
route, the attempt can adopt the newer generation and bypass the
required confirmation step.

Fix: Capture the selected identity's generation during preflight and
pass it into the queue transaction. Keep that generation when the
account changed so the attempt waits for confirmation, or refuse
queueing; ensure confirmation rechecks the frozen `envelope_from`.

Tests: Gate `compose_and_publish`, refresh Proton identities so the
chosen identity becomes unavailable and bumps the generation, release,
and assert the attempt is not claimable, `waits_for_confirmation` is
true, and no send request is sent.

### IMAP inventory, epoch resolution and breaker Accept are unbounded writer transactions

Performance (important)

Inventory materialises every server UID and stored occurrence and
updates all missing occurrences in one writer transaction
(`account_sync/pass.rs:423-432`,
`sb-store/src/sync/inventory.rs:74-153,197-210`). Epoch resolution
rewrites every old-epoch occurrence, and breaker Accept applies every
held occurrence atomically (`sync/epoch.rs:83-128`). This violates the
250-occurrence / 2 MiB sync transaction bound and can stall or
permanently retry a large mailbox.

Fix: Make inventory, epoch resolution and breaker Accept resumable,
keyset-phased operations that commit at most 250 rows / 2 MiB per turn,
advance list generations per committed chunk, and preserve current
second-inventory and breaker semantics across chunks.

Tests: Seed at least 5,000 occurrences and run an empty inventory, a
UIDVALIDITY change and breaker Accept. Assert every transaction stays
inside the row and byte budgets, cancellation between chunks preserves
progress, and the final state matches the atomic result.

### The IMAP IDLE watcher resets reconnect backoff after every bare login

Bugs (important)

`Reconnector::retry` resets `next_delay` whenever `connect()` returns a
connection (`sb-imap/src/reconnect.rs:110-135`). `watch_inbox` then
performs `EXAMINE`, `NOTIFY` and `IDLE` (`account_sync/idle.rs:153-241`).
If one of those fails repeatedly, every successful login resets the
backoff to one second, producing a fast login/reconnect loop that never
reaches five minutes.

Fix: Reset backoff only after the IDLE session reaches a stable usable
state, or expose a `Reconnector::proven()` hook called once the watcher
is running. Keep network nudges resetting the delay.

Tests: Make the connector authenticate but always fail
`EXAMINE`/`NOTIFY`/`IDLE`; assert delays grow 1, 2, 4, ... seconds and a
network nudge resets them.

### Transient IMAP store reads permanently quarantine valid intents

Bugs (important)

`run_one` maps any failure of the generation/target read, or a `None`
target, to quarantine `ambiguous_match`; `file` does the same for any
destination-read failure
(`account_sync/intents.rs:75-87,213-223`). A transient `Busy` or I/O
failure is therefore treated as definitive evidence about the target.

Fix: Distinguish `StoreError::NotFound` and proven precondition
mismatches from transient store errors. Propagate transient failures,
leave the intent pending, and quarantine only definitive evidence.

Tests: Inject `Busy` into the target and destination reads; assert no
quarantine and no remote command, then let the next pass succeed and
complete the intent.

### IMAP filing phase-evidence writes are best effort

Bugs (important)

`record` silently discards both evidence-read and evidence-write
failures (`account_sync/intents.rs:355-383,239-260,282-289`). The
pre-command `Sent` marker and post-command `Copied`, `Flagged` and
`Expunged` phases are not guaranteed durable before the next remote
mutation. A failure can allow a COPY/MOVE without proof or lose the
receipt needed to resume safely.

Fix: Make `record` return `Result<(), StoreError>`. Stop before the
remote command when `Phase::Sent` cannot commit. If a post-command
evidence write fails, fail closed and retain the intent for
reconciliation instead of continuing.

Tests: Fail `Phase::Sent` and assert no COPY/MOVE. Fail `Phase::Copied`
after a fake `COPYUID`, recover, and assert no second COPY or source
deletion; reconcile from the destination.

### Every IMAP header batch rescans the account's lifetime filing intents

Performance (important)

`commit_header_batch` calls `filed_messages` for every 250-header batch
(`sb-store/src/sync/headers.rs:160`,
`sync/intents.rs:615-644`, `schema/v1.sql:257`). That query scans all
intents for the account and applies JSON extraction to destination
mailbox, UIDVALIDITY and UID; completed intents are retained. Cost grows
with lifetime filing history times batch count.

Fix: Normalize filing receipts into a table keyed by
`(account_id, destination_mailbox_id, uid_validity, destination_uid)`
or add a matching expression index and query only the current batch's
UIDs.

Tests: Seed 10,000 historical intents and 100 header batches; inspect
`EXPLAIN QUERY PLAN` or row work and require indexed lookup without an
account-wide scan while preserving COPYUID-to-message mapping.

### New-mail notifications are never emitted for Graph or generic IMAP

Missing features (important)

Only the Proton event loop calls `new_mail_arrived`
(`proton_sync.rs:1468-1471`). Graph sync
(`graph.rs:522-528`) and generic IMAP sync (`account_sync.rs:830-865`)
never feed `subscribe_new_mail`, so new mail in those Inboxes never
posts a notification even when the app is inactive and that Inbox is
not shown.

Fix: Feed the stream from both sync workers using Proton's arrival
rules: only a newly created logical message that lands in the Inbox
during a live sync, never a bootstrap, full resync or account resume.
Graph should return newly inserted logical message ids from the Inbox
pass only when that folder had a prior cursor or synced state and call
`new_mail_arrived` after the page commits. IMAP should return new ids
from `commit_header_batch` only for Inbox occurrences whose cursor was
already `synced`; first passes after launch or resume stay silent.

Tests: For both providers, a bootstrap creates messages without
emitting; a later live Inbox delta emits one id and count; moves into
Inbox, moves out and deletes emit none; a restored or resumed first
pass emits none. Verify the notifier still produces one notification
per account and respects previews and withdrawal.

### Query-only writes leave Search, threads and seen-address work stale

Bugs (important)

Tags, notes and `carry` change query sources without advancing
`search_generation` (`sb-store/src/tags.rs:16-125`). Body and header
commits advance Search, thread and seen-address inputs only when a list
row changed (`proton/bodies.rs:155-168`, `sync/bodies.rs:288-299`,
`proton/listing.rs:267-278,640-661`,
`imports/messages.rs:527-541`). An open Search window can keep cached
counts and results and never reset its cursor after a tag/note edit or a
query-only header/body change.

Fix: Advance a shared query-domain generation for actual tag, note and
carry changes, and independently advance thread and received-address
inputs when headers or body references change even if `d_list_rows`
did not. Reuse the pattern in `sb-store/src/activation.rs:804-819`.

Tests: Add/remove a tag and set/remove a note; assert one Search
generation advance and stale cursors. Commit a body whose list
projection is unchanged and assert coverage advances. Update an existing
Proton message's To/Cc/References without changing its list row and
assert Search, thread and seen inputs advance once.

### Selection commands resolve stale windows before replaying a receipt

Bugs (important)

`set_flags`, filing, tag and note commands resolve
`MessageSelection::Window` before entering `run_once`
(`flags.rs:198-218`, `filing.rs:121-144`,
`tags.rs:42-52,127-175`). If the window closed or its generation moved,
a repeated idempotency key returns `NotFound` or `ResetRequired` instead
of the stored receipt, violating the replay contract.

Fix: Preflight the stored receipt for the key inside the counted command
before resolving any selection, returning the stored result when the
command and key match; keep the in-transaction `run_once` recheck. A
key reused for another command still conflicts.

Tests: Commit flag, move, trash, label and tag commands with a window
selection; advance its generation or close it; replay each same key and
assert the original receipt or token returns with no new writes or
intents.

### Proton JSON requests get two separate 30-second deadlines

Performance (important)

`send_classified` applies `REQUEST_TIMEOUT` only while waiting for
response headers (`sb-proton/src/client.rs:453,670-672,758-769,789-796`).
`collect_json` and error-body collection start a fresh 30-second
deadline. A peer can hold headers for 29 seconds and body for another
30 while retaining the in-flight permit, exceeding the request's stated
30-second contract.

Fix: Carry one absolute request deadline from `send_classified` into JSON
and error-body collection. Keep the separate scaled download deadline
only for successful message and attachment downloads.

Tests: A fake server delays headers 29 seconds and body 2 seconds; the
JSON request must time out near 30 seconds total. A successful message
download still gets its scaled deadline.

---

## Nice-to-have

### Persistent health resets can resubscribe in a tight loop

Bugs — nice-to-have

`BackupsModel.followHealth()` catches `CoreFailure.resetRequired` and
immediately `continue`s
(`apps/macos/SweetbriarBridge/BackupsModel.swift:376`). If reopening the
core keeps returning reset-required, the model can issue back-to-back
subscriptions and health reads without yielding or backing off.

Scenario: a restore or core reset that cannot settle yet. Settings can
spin on core reads and delay cancellation or quit.

Fix: Add cancellable bounded backoff after reset-required, preserving
the requirement to subscribe before reading the new store. Test repeated
resets and assert minimum spacing.

### Imported account completion is keyed only by email address

Bugs — nice-to-have; needs a product decision before changing

`AccountImportPreview` records existing and completed accounts in
`Set<String>` keyed by lowercased email
(`apps/macos/SweetbriarBridge/AccountImport.swift`). Two IMAP servers or
two Microsoft tenants can legitimately use the same address. The
preview then says "Already in Sweetbriar" and refuses the second setup.

Fix: Decide whether identity is provider plus normalized address plus
server/tenant, and use that key for existing and completed rows.
Preserve deduplication for the same mailbox. Test two providers with
the same address, case variants and a Microsoft sign-in that returns a
different address.

### A prepared reader can keep superseded content for five minutes

Bugs — nice-to-have; behavior is deliberate, impact needs measurement

`ReaderPreparation.lifetime` is 300 seconds. Its freshness check uses
only elapsed time, and `ReaderModel.load` accepts the prepared body
when the message id and headers still match. If a body, attachment or
semantic document is replaced while those stay stable, selecting the
row within that window can show older content. Drafts edited in
another window are the realistic case to test.

Fix: Establish whether a body acquisition revision or generation can
join the prepared-body key. If not, shorten the lifetime or invalidate
on relevant archive generations. Do not weaken the ordinary lease
contract. Test a body replaced between prefetch and selection.

### A transient HTML rule-list failure disables HTML for the session

Bugs — nice-to-have

`ReaderContentRules.compiled()` caches its failed `Task` process-wide
(`apps/macos/Sweetbriar/Reader/HTMLReaderView.swift:13`), and the current
`ReaderModel` permanently sets `htmlAvailable = false`. One transient
WebKit compilation failure makes later messages use plain text until a
new reader model or app launch.

Fix: Clear a failed cached compilation when it still matches, and
re-arm HTML on a later selection or explicit retry. Keep the message
fail-closed and do not retry in a tight loop. Test a compiler that
fails once and then succeeds on the same model.

### Long account and folder labels cannot shrink in narrow panes

Visual and layout — nice-to-have

`AccountChip` ends with `.fixedSize()`
(`apps/macos/Sweetbriar/AccountChip.swift:144`), forcing its full
intrinsic width, and the folder-role pickers in Settings do the same
(`AccountsSettingsView.swift:190-215`). Account display names can be
128 UTF-8 bytes and IMAP folder names can be much longer. In the compact
reader, Drafts and Out Box rows and fixed-width Settings content, the
chip or picker can extend beyond its parent instead of truncating. The
full value must remain available to VoiceOver.

Fix: Allow horizontal compression for both the chip and folder pickers,
truncate the visible title at the tail, and retain the full value in a
tooltip and the existing accessibility label. Test a long account name
and a long nested folder name in both appearances and at the smallest
supported reader width, and inspect every rendered container that hosts
the chip.

### Two filing commands can overlap

Bugs — nice-to-have

Move to… reads the selection's tokens before its palette opens. Archive
pressed in that moment files the same messages, and the palette then
acts on a selection that has left the list.

Fix: Let `MainWindowController` admit one filing command at a time, from
the first token read until the palette or the write has ended. Test with
a source that holds the token read while a second command arrives.

### Signing in to Microsoft 365 again can connect another mailbox

Bugs — nice-to-have

`GraphAccountSheet.swift:365` passes the account's address as
`login_hint`, which the browser may ignore. Choosing another mailbox
there adds or renews that one, and the account that asked still asks,
with nothing said. Importing accounts has the same gap when its catalog
read fails.

Fix: Compare the mailbox that answered with the account that asked. If
they differ, change nothing and name both in the sheet, with "Try Again".

### A Microsoft 365 connection can finish after its sheet disappears

Bugs — nice-to-have; needs a product decision

Once the browser reply reaches `GraphAccountSheet`, Cancel is disabled
while `connect` runs (`apps/macos/Sweetbriar/GraphAccountSheet.swift:322-329`).
Closing the sheet still runs `onDisappear`, but that cancels only the
browser session; the already-started connection can finish and add the
account, or fail, with no visible completion surface (`:339-344`,
`:381-390`).

Fix: Decide first whether closing means detach or cancel. Either keep
the sheet up until the connection settles, or route the settled result
to Settings or Activity with a clear success/failure note. Do not
silently add an account.

### Imported Graph sign-in's Cancel label changes meaning after connecting

Usability — nice-to-have

In `AccountImportView`, `GraphAccountSheet`'s `Cancel` action is wired to
a dismiss closure that returns to the remaining accounts once a
connection has succeeded
(`apps/macos/Sweetbriar/AccountImportView.swift:58-66`). The control
still reads “Cancel” before and after the connection, so after sign-in
it appears to cancel the import while actually navigating back to the
accounts still to add.

Fix: Give the dismiss action a label that follows its state (“Back to
Accounts” after connecting) and keep a true Cancel action for abandoning
the import. Cover the multi-account path and the final-account path.

### A mailto draft is discarded when only the save's answer was lost

Bugs — nice-to-have

`ComposeWindows.create` (`Composer/ComposeWindows.swift:98`-`:113`) saves
a link's fields and discards the new draft on any error, also when the
save had committed and only its answer failed.

Fix: Keep the save's idempotency key, replay it once, and discard only
if the replay fails too. Test with a source that commits and then throws.

### Snippets stored before block-aware HTML text still join blocks

Bugs — nice-to-have

List snippets are computed at import and stored. HTML-only messages
imported before the block-aware extractor keep "This weekCovers …"
until they are imported again; new imports and every plain rendition
are fixed. The summary path also still previews the first body part
as is, quoted replies and signatures included.

Fix: Decide whether a migration re-derives stored snippets (it needs
each message's object and a resumable pass, like the search rebuild),
or whether the old snippets stay. Separately, consider preferring
authored text over quoted replies and signatures, with a fallback.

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

### Give failed reminder delivery another chance

Bugs (27 December 2026, source review at c4719c3b)

OutBoxNotifier.check records an identifier before posting. The system
poster in NewMailNotifier catches add errors and returns normally, so
a transient failure silences that reminder for the session. Return an
explicit submission result. Reserve the ID during the await and release
it on failure. Retry only while the condition still holds, with bounded
backoff and no repeated permission prompts. Start with two retries on
the next two minute polls, then suppress the ID for the session.
Use a fake poster that fails once, then succeeds, and test withdrawal
between polls, cancellation and concurrent checks. Never retry a send.

### A delayed notification tap can override a later mailbox choice

Bugs — nice-to-have

`MainWindowController.revealPendingAccountInbox` suspends for a sidebar
reload when the tapped account has no known destination. The task can
then clear a newer pending reveal or select its old mailbox after the
user navigates. The content serial only detects a rebuilt archive view.
`SidebarModel.reload` also returns immediately when it coalesces behind
another reload, so the caller can inspect stale sections.

Give each navigation request a lifetime that ends on a newer tap or an
explicit mailbox choice. Resolve an unknown destination after the
relevant sidebar read completes. With a gated sidebar source, cover two
taps, a tap followed by a sidebar click, and a tap during cold launch.
A missing account should leave the user's current choice in place.

### A compose window did not close on ⌘W from a background app

Bugs — nice-to-have, unconfirmed lead

Seen once on `fdcbd569`. A Debug build launched with private roots
while another app held the foreground: ⌘N opened a blank "New
Message" over a local-only archive ("Without a sending identity"); ⌘W
then turned "Not saved" into "Saved", took the key state from the
window and left it open, and three more ⌘W did nothing. The main
thread was idle, so a close task was waiting, not spinning.
`windowShouldClose` (`ComposeWindowController.swift:982`) starts
`beginClose`, whose task awaits `loadTask`, `publications.settle`,
`autosave.flush` and four `stopAndWait`s before `window.close()`
(`:932`-`:970`). The app-hosted tests close a window without a
sending account, so either an inactive app takes another path, or the
first ⌘W is spent making the window key and something after it never
finishes.

Fix: reproduce with the app in front and with it behind another app;
sample the awaiting task. A `performClose` on an inactive window must
either finish or say why in the status line.

### A Graph page with both links ends a sync

Bugs — nice-to-have, unconfirmed

`Page::checkpoint` (`crates/sb-graph/src/lib.rs:100`) takes exactly one
of `@odata.nextLink` and `@odata.deltaLink` and answers
`Error::Invalid` otherwise; `folder` (`crates/sb-engine/src/graph.rs`)
fails the sync on it, so a folder whose page carried both would be
fetched again every five minutes for good. Whether Graph's message
delta ever sends both was not checked.

Fix: read the delta-query documentation for messages; if a page can
carry both, take the delta link when the page is the last and the next
link otherwise, with a scripted test.

### Reopening a ready import loses its chosen mbox variants

Bugs — nice-to-have

A second helper confirmed: reopening the sheet of a ready import
discards the mbox variants chosen for it (`ImportSession.attach`,
`apps/macos/SweetbriarBridge/ImportSession.swift:100`), and Import can
be confirmed twice while its `await` runs, which raises a spurious
conflict alert (`ImportSession.swift:129`).

Fix: Keep the chosen variants across `attach`, and ignore further
confirmations from the first one until it resolves; test both in the
import session tests.

### Placeholder rows can keep the previous row's account rail and monogram

Bugs — nice-to-have

A second helper confirmed: with no appearance model installed, the
placeholder path hides the content subviews and then shows `rail` and
`monogram` again (`apps/macos/Sweetbriar/AppKitPrototypeList.swift:814`),
so a reused cell keeps the last account's colour on a placeholder row.

Fix: Hide the rail and monogram for placeholder content whatever the
appearance model; test a reused cell configured with a message and then
a placeholder.

### Cancelling an IMAP flag intent reverts every occurrence

Bugs — nice-to-have

IMAP flag intents are per occurrence, but cancelling one reverts the
flag on every current occurrence of the message (`cancel_intents`,
`crates/sb-store/src/intents/lifecycle.rs`). The next flag sweep
repairs the others, so the visible effect is a briefly wrong flag.

Fix: Revert only the occurrence the intent names; test a message present
in two IMAP mailboxes.

### A note save that fails as its reader closes is lost without a word

Bugs — nice-to-have

Closing a message window, or the main window's reader on a quit, can
close its model before an edited-note save task starts. PR #857 fixes
that ordering and makes close idempotent. When the write then fails
(writes refused, a backup or restore under way, an I/O error), the
`catch` in
`ReaderViewController.commitNoteDraft`
(`apps/macos/Sweetbriar/Reader/ReaderViewController.swift`) only puts
the confirmed note back on a controller that is going away. Nothing
tells the user, and the typed note is gone. spec/08 says a failed write
shows its error and keeps the previous note; the composer instead keeps
its window open until its save lands. A restore drops a note still being
edited, and a message window closed while a restore runs saves none,
since spec/08 allows nothing to be saved back into a replaced store;
neither says so.

Fix: Keep a message window open until its note save lands and show a
failure there, as the composer does; report a save that fails during
the main window's retirement on the main window, and name the notes a
restore will drop in its confirmation. Test with a source whose
`setNote` throws.

### The reader's note and tag saves ignore restore admission

Bugs — nice-to-have

Restore admission fences the main window's writers
(`MainWindowController.retireWritersForRestore`: list writes, imports,
sign-in, IMAP setup), but the reader's own metadata writes,
`ReaderViewController.saveNote` and the tag picker's `setTag`, run in
its `reads` collection, which only the retirement after the swap
retires, and they don't check write admission. A command's token
counts only until it takes the core's read lock (`Core::command`,
`crates/sb-ffi/src/api.rs`), so a note or tag edit finished between
the end of the restore's preparation and that retirement waits out the
swap and lands in the restored archive, against spec/08's admission
rule. Review of #705 found it; #705 fences its close-time note save
this way (none starts while `SharedBackups.isRestoring`, and admission
cancels closed windows' saves). Checked by reading the code.

Fix: Have the reader refuse note and tag edits while a restore runs
(`isRestoring`, which #705 passes in; not `canWrite`, which a quit
clears before its retirement saves notes), showing the refusal and
keeping the previous note and tags, and run those writes in a
collection that `retireWritersForRestore` cancels. Test with a restore
held before its native call, as
`aMessageWindowClosedWhileARestoreRunsSavesNoNote` does.

### An interrupted Bridge move or copy is quarantined, not searched for

Bugs — nice-to-have

spec/04 step 4 reconciles an interrupted `proton_bridge` move or copy
by fetching `X-PM-INTERNAL-ID` in the destination for UIDs at or above
the `uidnext` recorded in `evidence_json` before the action, looking
for the provider key. Nothing records that `uidnext`, so since #723
a Bridge filing command that was sent without a `COPYUID` receipt takes
the generic rule in `run_one`
(`crates/sb-engine/src/account_sync/intents.rs`): a move whose source
UID is gone is `done`, and anything else is quarantined
`ambiguous_match`, never sent again. Bridge sends `COPYUID`, so only a
connection dropped between a command and its answer gets here.

Fix: Record the destination's `uidnext` with the sent phase, and before
the generic rule search the destination for the provider key above it:
found is `done`, absent re-sends. Test against the fake server with a
connection dropped after `UID COPY`, the search answering with and
without the message.

### Reauthorizing an organization-registered Microsoft 365 account forgets its registration

Bugs — nice-to-have

`GraphAccountSheet.swift:278` defaults `registration` to Sweetbriar's
shared app, and `MainWindowController.swift:363` passes only the
account address into reauthorization. The stored `tenant` and `client`
in `graph_accounts` are not exposed to the sheet. An account connected
with an organization's own Entra registration must re-enable the toggle
and re-enter both IDs after its grant expires; signing in with the
shared default can fail or misdescribe which app the administrator
approved.

Fix: Add a read-only `GraphAccountRegistration` query for an existing
account and prefill the toggle, tenant ID and client ID when
reauthorizing. Never expose the refresh token; these IDs are public
metadata. Test that an organization registration round-trips into the
sheet and a shared registration stays the default.

### Failed Archive or Move to Trash still records the visible latency span

Bugs — nice-to-have

`FilingController.swift:74` optimistically hides rows and immediately
registers the visible span through
`MessageListViewController.endWhenGone` (`MessageListViewController.swift:527`).
If the durable command is refused or fails, `end` restores the rows,
but the span already handed to the latency recorder is recorded as a
success. spec/08 "Latency log" counts Archive and Move to Trash only
when every targeted row was filed.

Fix: Observe the first frame after the optimistic hide, but commit the
visible span only if the durable command succeeds, for example with a
cancellable task that captures the first-frame instant and a
`LatencyRecorder` helper that records at that instant. Keep the
existing after-command path for actions that do not hide rows. Test
that a failing source records no `archive_visible` or `delete_visible`
entry and a successful one measures at the hide frame, not at the
durable receipt.

### The reader's note save repeats a navigation guard

General issues — nice-to-have

`apps/macos/Sweetbriar/Reader/ReaderViewController.swift` (`saveNote`)
checks `ticket == self.model.navigationTicket` twice in one `catch`,
the second indented inside the first block and unreachable. Harmless
today, but a duplicated state check is easy to let drift.

Fix: Drop the redundant guard when the file is next touched.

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

### Collapsed sidebar state grows without bound

General issues — nice-to-have

`recordDisclosure` inserts every collapsed section or mailbox id into
the persistent `SidebarCollapsedSections` array
(`apps/macos/Sweetbriar/SidebarViewController.swift:438-458`), but ids
for removed accounts and deleted mailboxes are never pruned. Years of
account churn make the preference and every reload's set grow with dead
entries.

Fix: After a successful model reload, prune ids absent from the current
outline, while preserving user-collapsed rows that temporarily disappear
during a failed reload. Alternatively store the state per account and
cap it. Test removal and a failed reload.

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
- `crates/sb-engine/src/threads.rs:198`/`:386`: the thread rebuild
  gathers every source and then clones its strings into a second vector;
  confirm the peak memory at 500k messages before changing it.
- `crates/sb-engine/src/import.rs:592`: `start_export` resolves the scope
  and validates the request before looking up the receipt, so a replayed
  key may answer `NotFound` instead of the original receipt; confirm
  with a closed selection handle.
- `apps/macos/Sweetbriar/OutBoxViewController.swift:215`-`:237`:
  `render` captures the selected id before `reloadData`; confirm whether
  a synchronous deselection notification can clear it.
- `apps/macos/Sweetbriar/Composer/RecipientField.swift:96`-`:133`:
  `prepare()` marks input clean and then tokenizes with `insertNewline`;
  confirm the resulting `changed()` does not mark the preparation stale.

- `crates/sb-proton/src/client.rs:445-476`: `Replies::NoReplay` still
  waits out a 503 and resends, contradicting its contract; flag
  mutations use it.
- A secret-store failure during sign-in pauses the account, but the
  in-memory session still starts sync
  (`crates/sb-resources/src/proton.rs:236`,
  `crates/sb-engine/src/proton.rs:792-829`,
  `crates/sb-engine/src/proton_sync.rs:1427`).
- `crates/sb-engine/src/proton_sync.rs:616-672`: every poll reads the
  metadata of every unresolved unknown send, serially and unbounded.
- `crates/sb-engine/src/proton_sync.rs:1356-1381`: a 401 can run the
  session restore twice in one call.
- `crates/sb-engine/src/proton_send.rs:413`: a store error after
  `claim_send_attempt` leaves the attempt `submitting` until restart.
- `crates/sb-engine/src/proton_send.rs:201`: `SendBackoff` keeps
  cancelled attempts and their wakeups.
- `crates/sb-store/src/intents/lifecycle/filing.rs:279`: cancelling an
  earlier Proton move while a later one on the same message is live
  leaves the later one to quarantine as "Moved elsewhere since".
- `crates/sb-engine/src/filing.rs:340`: Proton undo of a cancelled
  intent whose message has gone answers `InvalidInput` instead of
  skipping it.
- `crates/sb-store/src/backups.rs:751-790`: the snapshot copy retries
  `Busy` and `Locked` forever with no cancel check, so shutdown can't
  stop it; failed generations leak `backup_ownership` rows
  (`backups.rs:558`, `backups/retention.rs:38-160`).
- `crates/sb-store/src/sync/epoch.rs:102`: an epoch change can leave an
  emptied breaker event `open`, pausing the account until it is
  resolved.
- `crates/sb-store/src/sync/intents.rs:639`: every IMAP claim scans the
  whole pending queue, O(N²) to drain N intents.
- `crates/sb-store/src/accounts.rs:477`: `listed_uids` survives cursor
  resets, so a reset empty mailbox reads as complete.
- `crates/sb-store/src/schema.rs:636`: pre-migration snapshot retention
  sorts names lexically and can delete the snapshot it just made after
  the clock steps back.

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
exceed its metadata budget (no engine caller today)
([IMAP](crates/sb-imap/src), [contract](spec/04-sync-imap.md)). M2.18
fixed the other two leads: `ID` is sent only when advertised and a
refusal keeps the session, and only a tagged `NO` to `LOGIN` is a
rejected password.

Fix: Reproduce the sweep against a synthetic server and check the
contract first; keep it separate from Proton, which uses its direct API.

### IMAP filing accepts Sent and Drafts as destinations

General issues — nice-to-have

`Engine::move_messages` documents "never Sent or Drafts", but the IMAP
planner checks only the mailbox kind
(`crates/sb-store/src/sync/intents.rs:218`), so a generic IMAP move into
Sent or Drafts is accepted. Servers allow it, so this is a spec question
rather than a plain bug. Checked by reading the planner.

Fix: Decide in spec/04 whether generic IMAP may file into Sent and
Drafts, then make the planner and the doc comment agree, with a test.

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
passed in the others. On 2026-12-08, untouched `9423cdde` also failed
`loadingANewDraftPreservesExplicitBodyFocus`,
`recipientTokenizationDoesNotDestroyNativeTypingUndo` and
`validatedRecipientEditsPreserveNativeWholeSessionUndoAndRedo` with the
same four assertions in focused runs. On `29d88113`,
`recipientTokenizationDoesNotDestroyNativeTypingUndo`,
`validatedRecipientEditsPreserveNativeWholeSessionUndoAndRedo` and the
`MainMenuTests` shortcut tests failed on a clean checkout with other
apps in front (`NSApplication.shared.isActive` false).

On 2026-12-08 `MainMenuTests` ("editing keyboard shortcuts": ⌘B, ⌘Z and
⇧⌘Z, the text-expander paste and ⌘⌫) failed on
`NSApplication.shared.isActive` on a feature branch and on untouched
main alike while another agent's Sweetbriar was frontmost. So did
`ComposeWindowTests/validatedRecipientEditsPreserveNativeWholeSessionUndoAndRedo()`
(its draft's `to` not empty after undo), alone and in the full bundle,
on two unrelated branches; `main`'s macOS CI passes it.

Fix: Make the waits condition-based and the selection-colour test
independent of the window's key state, or mark the focus-dependent tests
as needing a foreground session.

- `proton_sync::intents::tests::a_refresh_makes_intents_wait_and_they_run_after_the_listing`
  timed out waiting for resync at `crates/sb-engine/src/proton_sync/intents/tests.rs:159`
  under a concurrent full run on December 8. It passed in the first
  full test run and in isolation. Reproduce under contention and
  identify the missing readiness signal before changing the timeout.

### Five UI tests can't scroll on the newest macOS 27 image

General issues — nice-to-have

Since the runner image macos27 20261216.0451.1, the advisory `xcode-27`
job fails five `SweetbriarUITests` with "Unable to find hit point for
ScrollView". The same tests pass on macOS 26 and in the required job.

Fix: Find out whether the scroll views' accessibility frame or the test's
gesture changed, and press the rows instead of the scroll view.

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

### A transient IMAP session failure disables NOTIFY for the whole run (needs spec first)

General issues — nice-to-have

`crates/sb-engine/src/account_sync/idle.rs:214` sets
`asks_about_others = false` on any error from `notify_others()`,
including a network I/O error, a closed connection or a timeout. NOTIFY
then stays disabled for the watcher's lifetime and other-folder hints
fall back to the three-minute look interval. spec/04 step 8 currently
says a session that fails with NOTIFY is not asked for again while
Sweetbriar runs, so this is a spec change rather than an unambiguous
code bug.

Fix: Change spec/04 to keep NOTIFY enabled across transient `Io`,
`Closed` and `TimedOut` session failures and retry it on the next
connection, disabling it only when the server answers in a way the
client cannot use (such as `Malformed`). Test a fake server that drops
the NOTIFY command once and accepts it on the next session, plus one
that gives an unusable response.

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

### The CSS inventory has no nesting or size budget

Performance — nice-to-have

`inventory` (`crates/sb-mime/src/render_css.rs:62`-`:119`) pushes a
stack entry for every function and bracket block with no depth, token or
byte limit. It runs over each `style` attribute and over a `<style>`
element's whole text (`crates/sb-mime/src/rendition.rs:497`-`:512`),
whose size is bounded only by the rendition limit.

Scenario: a message whose `<style>` holds millions of `(` characters
grows the stack several times the input's size before any limit is
checked, in a parser that handles hostile input.

Fix: add CSS byte, token and nesting budgets to the inventory and drop
an over-budget style with a render warning.

### The reading document is rebuilt from scratch on every open

Performance — nice-to-have

`crates/sb-mime/src/document.rs:315` (`mail_document`) runs its own
`render_input → detect → rewrite_images → sanitize_run → tree` pipeline
beside the body rendition's equivalent work. `DOCUMENT_VERSION` is
exported as the intended cache key, but no cache exists.

Fix: Derive the document from the already sanitised body HTML and
memoise it per message, acquisition and `DOCUMENT_VERSION`.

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
multi-kilobyte statements. PR #655 moved that read to `prepare_cached`;
still open: `paging.rs:323` and `lists.rs:563` prepare a
1,000-placeholder IN-list uncached; `counts.rs:228` re-registers both
scalar functions per execution; `counts.rs:268` re-queries
`latest_rebuild`, `search_generation` and `target_version` per count,
page and id read, with `drive::guards` scanning
`d_search_docs_by_version`; and `paging.rs:237` re-runs
`check_bindings`, which `search_snapshot` already ran.

Fix: Register once per transaction, read the constant metadata once into
the search memo, and cache the IN-list shapes.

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

### Per-row and per-update work in the message list

Performance — nice-to-have

Still open from the list hot path (spec/08 budgets under 5 ms of main
thread per update). PR #656 guarded the badge `didSet`s and the
duplicate bounds layout; the rest is still open:

- `AppKitPrototypeList.swift:359` calls `formatter.present($0)` for every
  visible row on every reload and reuse, with no cache, and `:358` scans
  `appearance?.appearance?.accounts` per row per configure.
- `:705` `configure` always sets `needsLayout = true`.
- `:678` `applyLayerColors()` resolves the appearance, reads two
  `NSWorkspace` flags, creates `CGColor`s and assigns five layer colours
  plus the `BadgeView` properties on every reuse, and `:877`
  `BadgeView.draw` builds an `NSBezierPath` and measures its title per
  dirty rect. `layoutSubviews` calls `chip.fittingWidth()`, a CoreText
  measurement per chip per row.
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

Fix: Cache presentations per occurrence and appearance revision, cache
chip widths, keep `contentSubviews` stored, compare selections
incrementally, and fix the store items as described. Re-baseline the
list benchmark afterwards.

### The list's page map never shrinks

Performance — nice-to-have

`ListWindowModel.page(containing:)` inserts a `Page` for every rank a
row view asks about and nothing removes entries, so `pages` grows to one
object per page of the window, about 2,500 for a 500k-row mailbox. The
loaded-page counter added in #651/#652 stops
`evictOverflow`'s scan, but the map itself still grows for the life of
the list.

Fix: Drop a page entry when its rows are evicted and it is not wanted,
or bound the map with the same LRU order.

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

### An import syncs the disk for every message

Performance — nice-to-have

A sample taken during an import shows the writer in `F_FULLFSYNC` below
`commit_reservation` (`crates/sb-store/src/objects.rs:346`), once per
stored object. On a busy external disk 260 small messages took more than
five minutes.

Fix: Measure on an idle internal disk first. If the sync dominates there
too, find out whether one reservation can cover a batch of objects
without weakening spec/03's crash rules, and prove it with the
fault-injection suites.

### Hiding filed rows walks the whole index on the main actor

Performance — nice-to-have

`ListWindowModel.applyHidden` (`ListWindowModel.swift:601`) rebuilds every
row id for each Archive or Move, although the ranks of the filed rows are
known.

Fix: Measure one Archive over 500,000 rows. If it costs a frame, remove
the known ranks in place.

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

Once an append has failed, the latency log re-reads its whole file for
every entry (`LatencyLog.swift:153`); keep the last count instead.

### Selection ranks are recomputed on every index install

Performance — nice-to-have

A second helper confirmed: `install` drops the reverse index on every
generation (`apps/macos/SweetbriarBridge/ListWindowModel.swift:471-476`),
so `ranks(of:)` (`:553`) scans the id index or rebuilds the whole
reverse dictionary after each install, which every sync invalidation
triggers while a selection is held. The serial core round trip per
missing id is the separate entry "A dropped selection serialises one
core round trip per missing id".

Fix: Measure with a 100k mailbox and Select All during a sync first; if
it shows, keep the reverse index across generations and patch it from
the invalidation's changed ids.

### Every reader builds a web view before any HTML is shown

Performance — nice-to-have

Every reader, message windows included, creates its `WKWebView` before
any HTML is shown
(`apps/macos/Sweetbriar/Reader/ReaderViewController.swift:94`). Plain-text
messages and closed message windows pay web-process setup they never use.

Fix: Create the web view on the first HTML render. Measure a message
window's open time before and after. Typing-driven HTML Find debouncing is
carried by PR #885 and is no longer part of this entry.

### One-row filing makes several whole-index passes on the main actor

Performance — nice-to-have

Hiding a filed row filters all `coreIDs`, settling scans the index,
installation compares complete arrays, and `RowEdits` scans the changed
prefix/suffix (`apps/macos/SweetbriarBridge/ListWindowModel.swift`,
`apps/macos/Sweetbriar/AppKitPrototypeList.swift`,
`apps/macos/SweetbriarBridge/RowEdits.swift`). One Archive or Trash in a
500k-row mailbox can therefore do several O(N) passes and allocations
before the write completes.

Fix: Measure at 500k rows, then represent hidden ranks without
rebuilding `ids` and pass a known change span to the table. Add a test
asserting one-row filing performs no full-index enumeration and emits
one row removal.

### Turkish matching expands one FTS leaf into up to 16 phrases

Performance — nice-to-have

`spellings` (`crates/sb-store/src/query/counts.rs:215`) generates every
`i`/`ı` combination for up to four letters, and `fts` (`:696`) ORs the
results into one MATCH expression. A common term with four such letters
performs up to 16 phrase lookups with larger SQL and bind data.

Fix: Consider canonicalizing both letters in the index tokenizer, which
needs an index-version migration. If expansion remains, add a four-`i`
common-term case to `search_timings` and assert the generated MATCH
shape before changing it.

### Cancelled reader prefetch leaves Rust render work running

Performance — nice-to-have

`ReaderPreparation.drop()` cancels the Swift task but does not await it
(`apps/macos/SweetbriarBridge/ReaderPreparation.swift:77`). Cancellation
is checked only after `openBody` or `readingDocument`; the FFI drops
its future, but a started `spawn_blocking` render continues
(`crates/sb-engine/src/engine.rs:1041`). Rapid non-neighbour navigation
can queue parse, sanitize, render and document jobs.

Fix: Define a cancellation contract and propagate cancellation between
render stages. Add a gated test asserting at most one `publish_body`
remains active after 20 rapid jumps. Do not make navigation wait for
abandoned work just to drain it.

### Markdown unwrap is quadratic in selected characters and style spans

Performance — nice-to-have

`Reader.pieces` creates one entry per selected text character, and
`Plan.unwrapParagraph` scans every same-style span for every piece
(`apps/macos/Sweetbriar/Composer/MarkdownFormatting.swift:646`,
`:721`). A large selection with many spans can freeze Bold or Italic on
the main actor.

Fix: Sweep sorted spans and selected content once, or derive intersecting
span ids from the existing per-position masks. Add an operation-count
test for 10k characters and 5k spans requiring O(characters + spans).

### Attachment metadata refreshes rebuild every attachment row

Performance — nice-to-have

Saving a note or tag calls `rebuildAttachments`, which removes every
arranged subview and creates a new `AttachmentRowView` plus constraint
for every attachment even though the manifest did not change
(`apps/macos/Sweetbriar/Reader/ReaderViewController.swift:740`,
`:960`). Messages with many parts pay recurring view churn.

Fix: Reuse rows keyed by part id, rebuild only when the manifest changes,
and cap or disclose very large attachment lists. Assert that a note or
tag refresh creates zero attachment rows.

### Opening a message during Proton listing can sort the whole backlog

Performance · nice-to-have

Between pages, `proton_sync.rs` calls `fetch_opened` for messages the
user has asked to read. If a requested key no longer qualifies,
`pending_proton_bodies` in `crates/sb-store/src/proton/bodies.rs` fills the
vacancy with `newest_pending`. This groups and sorts pending mail.
The caller drops every result outside the requested keys.

In an in-memory SQLite 3.55 fixture with 100,000 pending messages
and the relevant indexes, the store's SQL took a median of 43 ms
for the one-row fallback versus 0.001 ms for a missing key lookup
over nine runs. The query plan used a temporary B-tree to order the
fallback. These numbers isolate SQL cost on this Mac.

Trace a real partial listing with an opened key that has since been
acquired or withdrawn. If the fallback repeats between pages, share
the indexed opened-key lookup and skip the aggregate for this path.
Check that ordinary queue reads still fill the batch and that listing
opens only eligible, explicitly requested mail.

### The Backups tab polls three core reads every second

Performance — nice-to-have

A second helper confirmed: while Settings → Backups is shown it polls
three core reads every second
(`apps/macos/Sweetbriar/BackupsSettingsView.swift:36`).

Fix: Poll every second only while a backup or restore runs and slowly
otherwise, or observe the backup state instead of polling.

### The Out Box notifier reads the whole Out Box every minute

Performance — nice-to-have

`OutBoxNotifier.start` (`apps/macos/Sweetbriar/OutBoxNotifier.swift:35`)
polls `outBox()` each minute for the life of the session, history
included, whether or not any row can produce news.

Fix: poll while a row is scheduled, unanswered or waiting; otherwise
every five minutes.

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

### Page through actions and Recovery beyond the first 500 rows

Missing features · nice-to-have

`ActivityModel` reads up to 500 parked or quarantined actions and
500 Recovery rows. `ActivityWindow` tells the user when more exist,
but the model drops both pages' `after` cursors.

Specify separate paging for the two sections. Keep the current page
visible on error, preserve focus by row ID, and reset cursor history
when the archive changes. Exercise 501 items in each section, a failure
on the second page, a retry or cancellation that removes the last item,
and a health refresh overtaking a page change.

### A search hit cannot be revealed in its mailbox

Missing features — nice-to-have

Search rows show the account marker but not the mailbox, and there is
no Show in Mailbox command, so finding where a hit lives means leaving
Search and browsing.

Fix: Add Message → Show in Mailbox (and the row context menu) that clears
Search, selects the occurrence's mailbox through the sidebar reveal from
#600 and selects the occurrence; the reader's "Received in" chip could
name the mailbox too.

### Attachments can't be previewed or revealed

Missing features — nice-to-have

PR #805 adds Save As… and opening on mouse-up. Space still doesn't open
Quick Look on an attachment row, and a saved copy can't be revealed in
Finder.

Fix: Evaluate Quick Look separately for safety (it renders hostile files
in the app's process or an extension), then preview the leased file and
release the lease when the panel closes. Offer Reveal in Finder after a
save only.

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

### Manage remembered senders in Reading settings

Missing features · nice-to-have

At the 1,000-sender limit the reader explains why it cannot remember
another. Removing a sender requires finding a message from them that
supports Reading view. Add a searchable list with Remove in Settings →
Reading and link to it from the full-list notice. Use the same
`SharedReadingViewMemory` and archive write admission as the rest of
Settings. Avoid showing zero while a read is pending or has failed.

Test a full list, mixed-case addresses, refusal during a restore, a
failed removal and a switch to a different archive. Removing an address
should change future opens without moving the current reader.

### No per-account notification muting

Missing features — nice-to-have

`AccountsSettingsView` has one global notification-previews toggle: no
per-account or per-mailbox mute, and no quiet hours.

Fix: Add a per-account mute in Settings → Accounts, read by
`NewMailNotifier`.

### Closing an untouched blank compose window still leaves its durable draft

Missing features — nice-to-have; needs a product decision

A new compose window creates its draft before the window installs
(`apps/macos/Sweetbriar/Composer/ComposeWindows.swift:94-117`). The
normal close path then settles and saves it even when no recipient,
subject, body or attachment was ever entered
(`ComposeWindowController.swift:898-929`). Manual draft deletion is a
separate interaction; this entry is only the product decision about
automatic blank-draft retention.

Fix: Specify the behavior first. Either discard a still-empty untouched
draft on close, after the final save settlement, or explicitly keep it
and surface it as intentionally saved in Drafts. Cover close failure,
read-only admission, an in-flight autosave or send, and a crashed close.

### Compose windows don't remember their position

Missing features — nice-to-have

Compose windows do not remember their frames. PR #823 cascades new
windows so they do not start on top of each other, but an existing
window still loses its position when it closes.

Fix: Autosave the last frame. PR #823 adds cascading for new windows,
but an existing window still does not remember its position.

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

### Take an Out Box notification straight to the relevant attempt

Usability (27 December 2026, source review at c4719c3b)

OutBoxNotifier embeds attemptId but AppDelegate checks only for presence
and MainWindowController.showOutBox opens the list. Someone responding
to a missed send can easily inspect the wrong attempt. Pass the ID to
OutBoxViewController and resolve it after a successful load, using the
existing model-to-table mapping for section headers. Scroll and focus
once, without performing an action. Cancel pending navigation on a newer
tap or manual selection. For an expired target, leave the list visible
and explain that the attempt is no longer in the Out Box. Test cold launch, history, reordered rows and a removed
attempt. Keep subjects and recipients out of the payload.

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

### Snooze

Missing features — nice-to-have

Send Later exists (05 step 2, schema 44). Snooze would be a durable flag
plus re-insertion of the row at its time, which fits the same worker
wakeups.

Fix: Write the spec first: what a snoozed message is on the server, on a
second device and in Search.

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

### Start a scoped sender search from the reader

Missing features — nice-to-have

Add “Find Mail from This Sender” to the reader's From address menu.
Use the existing structured address formatter and the selected header
address. Default to the receiving account's scope so work and personal
mail stay distinct. Cover multiple From addresses, international
addresses, starting from a saved view, and Escape restoring the
original selection. Put Copy Address in the same menu; today the address
has to be selected by hand.

### Nothing teaches the search syntax

Missing features — nice-to-have

The parser supports a query language, but nothing explains it.

Fix: A popover from the search field listing operators with examples;
presentation only.

### No message permalinks

Missing features — nice-to-have

Add “Copy Message Reference” for use in notes and other apps. Resolve a
local link by archive and message identity across filing and safe
restore. Show a missing-message state after deletion and a clear
explanation for another archive. Decide whether to open a different
archive before registering a URL handler. Keep URLs free of headers
and credentials. Test duplicate Message-IDs, filing, deletion and
restore at the resolver boundary before adding the menu command.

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

### Mail files can't be dropped on the Dock icon

Missing features — nice-to-have

`Info.plist` has no `CFBundleDocumentTypes`, so dropping an `.mbox` or
`.eml` on the Dock icon does nothing.

Fix: Declare the document types and hand them to the import, once
spec'd.

### No unsubscribe for mailing lists

Missing features — nice-to-have

Messages with `List-Unsubscribe` (RFC 2369) and
`List-Unsubscribe-Post: List-Unsubscribe=One-Click` (RFC 8058) get no
affordance; Mail shows an Unsubscribe banner. Unsubscribing reaches the
outside world, so it needs a spec first.

Fix: Specify it: ask first, name the list and the method (a one-click
HTTPS POST, or a `mailto:` sent through the Out Box), never follow a
plain GET link automatically, and record the request.

### No Junk command

Missing features — nice-to-have

There is no Mark as Junk or Not Junk command or toolbar item; moving
mail to Spam goes through Move to… only. Proton has a Spam folder and
IMAP servers have a Junk role.

Fix: Specify Junk as a filing destination with its own key (⇧⌘J, free
today) and the move's undo; Not Junk moves the message back to the
Inbox.

### Microsoft 365 folders are flattened, so nested Exchange folders are ambiguous

Missing features — nice-to-have

`crates/sb-graph/src/lib.rs:46` discards `parentFolderId`, and
`crates/sb-engine/src/graph.rs:604` stores only each folder's leaf
`displayName`; `graph_mailbox` (`graph.rs:278`) has no hierarchy. Two
Exchange folders named "2026" under different parents become "2026"
and "2026 (2)" at the top level, so the sidebar and Move to… palette
cannot explain which is which.

Fix: Add a nullable parent/provider folder key in a schema migration,
populate it from `parentFolderId`, and make `MailboxTree` use it for
Graph accounts while keeping IMAP's delimiter algorithm. Until then,
include the parent name in duplicate display labels. Test two
same-named folders under different parents across the sidebar, filing
palette and labels. A way without a migration: read `parentFolderId`
in the folder delta and store each mailbox's path in `remote_name`
(`parent\name`, Graph's own separator), so `MailboxTree` nests Graph
names as it nests IMAP names; the inventory runs on every sync, so a
child listed before its parent is repaired on the next one. The
`graph_mailbox` suffix (" (2)") then applies to a whole path.

### Remove an account while keeping its local mail (needs spec first)

Missing features — nice-to-have

Settings supports pause and Proton disconnect, but IMAP and Microsoft
365 accounts cannot be removed, only paused indefinitely. There is no
"Remove Account…" that can delete the provider credential and choose
what happens to the archived copy.

Fix: Add "Remove Account…" with a clear choice between keeping the
archived mail as a local mailbox and deleting the archive copy, plus
deletion of the provider credential. Specify the resulting mailbox,
search, undo and backup behavior first. Test both choices and a failed
credential deletion.

### The reader's body has no maximum measure

Visual and layout — nice-to-have

The body stack is pinned to the pane with 12 pt insets and nothing else,
so at a 1,180 pt window the plain-text body ran about 636 pt wide,
roughly 110 characters per line.

PR #715 gives the plain-text and the Reading view a measure of about 75
characters, centred, and the measure follows the reader's text size
(PR #707). The HTML rendition keeps its own layout: a message with a
fixed-width table would overflow a capped body rather than reflow, so
that case needs a decision before it is capped.

At 1,400 pt the centred plain-text column starts about 160 pt right of the
subject above it, so the eye jumps between header and body, while HTML
mail starts at the header's edge.

Fix: Give the plain-text column the header's leading edge, or centre the
header with it; the centred measure was a choice, so ask the owner first.
Decide the HTML case — cap the canvas and accept the overflow, or
leave sender HTML alone and say so in the spec.

### The reader's header is a wall of labels

Visual and layout — nice-to-have

`ReaderViewController` stacks the subject, the recipients button, the
account chip, the tag picker, the note editor, the two rendition
buttons, the remote-content notice, the attachments and the reading
note in one vertical stack with 6 pt of spacing
([details](apps/macos/Sweetbriar/Reader/ReaderViewController.swift)).
Every one of them is a full-width row in the header area, so a message
with attachments and a note reads as a form rather than a letter.

Fix: Move the two rendition buttons and the remote-content notice into
one trailing row — they are commands and a notice, not metadata — and
let the attachment list collapse to a single "2 attachments"
disclosure, so the subject and the sender carry the header.

### Settings is one window of five tabs of unequal weight

Visual and layout — nice-to-have

`AppearanceSettingsWindow` builds one `TabView` (Appearance, Accounts,
Reading, Sending, Backups). The Appearance tab carries the whole
per-account colour editor under its own "Accounts" heading, while the
Accounts tab carries rename, pause, disconnect, notification previews
and Diagnostics (seen live). In the `fdcbd569` walkthrough at
1333 × 420 pt, the toolbar-style tab bar and grouped Appearance previews
read as a native settings window, while the Accounts tab remained sparse
at 780 pt width and the account colour editor was still below
Appearance's preview controls.

Fix: Move the per-account appearance into Accounts, or compare
toolbar-style panes and grouped forms, keeping identifiers and flows.

### Row heights can't follow larger text

Visual and layout — nice-to-have

Message rows hand-lay out at a fixed 56 pt pitch
(`MessageRowMetrics.pitch`) with fixed fonts, and Drafts and Out Box rows
use 74 pt, so a larger system text size clips or overlaps labels.

Fix: Its own step: measured text extents and a re-baselined list
benchmark, not a tweak to the constants.

### The sidebar's unread badge ignores the text size

Visual and layout — nice-to-have

`SidebarEntryCellView` pins the unread badge to a 16 pt height and 8 pt
radius and sets the count in `smallSystemFontSize`
(`apps/macos/Sweetbriar/SidebarViewController.swift:823-824`, `:839`,
`:853`), so at larger Dynamic Type sizes the count can clip; the
`.quaternaryLabelColor` fill is also low contrast on the source-list
background.

Fix: Size the badge to `max(16, scaled text height + 6)` off the text
size category, and step the fill up (`.tertiaryLabelColor`) or use
`.labelColor` text under Increase Contrast — the sidebar already observes
`accessibilityDisplayOptionsDidChangeNotification`.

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

At the compact list width the scope popup reads "All ac…" and the
Save as View action truncates (seen live).

Fix: Measure the supported widths and choose a readable scope
presentation without hiding sort or search accessibility.

Two folders called Receipts under different projects also have
identical menu titles. `MessageListViewController` builds scope choices
with `entry.title` and `section.title`. Use the complete `entry.path` in
the menu and coordinate duplicate account names with the sidebar's
account label fix below. Preserve the distinguishing part in the
compact control and give VoiceOver the full path. Test two accounts
named Work, two Receipts subfolders, a rename and a removed selection.
Preserve the underlying scope IDs.

### Give HTML Find enough room in a compact reader

Visual and layout — nice-to-have

`ReaderFindBar` requires at least 160 pt for its field before it lays
out two step buttons, an inline result and Done. The reader can shrink
to 280 pt. Capture a compact HTML message with Find open and a failed
query. Let the field shrink first and give the result a second line if
necessary. Verify longer localized text and Full Keyboard Access.
Keep Next, Previous and Done visible and reachable.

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

Sanitized HTML shows with WebKit defaults: the sender's own spacing
and an oversized blocked-image placeholder
([sanitizer](crates/sb-mime/src/render.rs),
[reader](apps/macos/Sweetbriar/Reader/HTMLReaderView.swift)). The Dark
Mode contrast defect and the base font are PR #706, the body's own
8 px margin, which put every line 8 pt right of the header, is PR #870;
the sender's lost body styles are tracked under Important. The
plain-text and Reading views still start 5 pt right of the header
(TextKit's line padding), which the centered measure mostly hides.

Fix: Specify restrained margins, spacing and overflow behaviour,
keeping sender inline styles and the content-blocking boundary; test no
styling, explicit colours, inline images and wide tables at the minimum
pane width.

### The Microsoft 365 sheet only grows

Visual and layout — nice-to-have, likely

`showGraphAccountSheet` (`MainWindowController.swift:395`) sizes the
sheet once from the hosting controller's `fittingSize`. The
registration fields, the error line and "Continue in your browser"
appear later; a hosting controller enforces its content's minimum
size, so the sheet grows for them and keeps the height when they go.
Its error is plain red text with no icon (`GraphAccountSheet.swift`),
where the reader's sender warning leads with one.

Fix: track the content's size (`NSHostingController.sizingOptions`) or
resize on each state change; use the sender warning's icon and label
colour for the error. Capture the sheet before and after the toggle.

### Account rail colours collide and monograms can be digits

Visual and layout — nice-to-have

`MessageRowPresentation.swift:195` takes `hash % 6` over a six-slot
palette, so three accounts in a unified list have about a 50 % chance
that two share a rail colour, the only colour cue. `monogram(for:)` takes
the first letter of the id's last `-` component, so `acct-2` renders "2".

Fix: Assign palette slots by account order in the window, and fall back
to the display name's first letter when the id component is not a
letter.

### Account disambiguation labels leak raw account ids

Visual and layout — nice-to-have

When two accounts share a display title,
`SidebarViewController.accountLabel`
(`apps/macos/Sweetbriar/SidebarViewController.swift:598`) disambiguates
as `"<title> · <account id>"`, and the same raw id becomes the account
label on rows in mixed lists
(`MessageListViewController.accountLabel`,
`apps/macos/Sweetbriar/MessageListViewController.swift:556`). The
sidebar then shows an internal storage id, e.g. "Proton · synthetic-b".

Fix: Use a short stable suffix (the id's first 6 characters, or the
account's domain when present) in both places, and update
`duplicateNamesHaveStableDistinctLabels` and friends.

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

### A fresh local draft repeats one unavailable-identity explanation

Usability — nice-to-have

A new local draft says "Without a sending identity" in its top strip,
From control and Color Wash status under the editor (seen live)
([composer](apps/macos/Sweetbriar/Composer/ComposeWindowController.swift#L1422)).

Fix: One useful explanation of local saving near From, with blocking and
appearance messages kept for the condition they describe; consider an
optional Cc/Bcc disclosure; revise the composer contract first.

### Composer and Settings chrome could be calmer

Usability — nice-to-have

The composer's commands are one row of equal buttons, and Settings is
the fixed tab window above.

Fix: Rename "Refresh Identities", a developer's word, to what it does
for the user, and move "Close Without Saving…" away from Send (both in
`Composer/ComposeIdentityControls.swift:12` and
`ComposeWindowController.swift:65`). Prototype a toolbar for Send, Attach
and format with a menu for the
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

Also check which query is being saved. `SearchFieldController` enables
Save as View while an earlier accepted query exists, even as a later
edit parses. Decide whether to wait for a valid edit or offer to save
the last accepted query explicitly. Present the query, sort and scope
in the sheet and bind confirmation to those same values. Exercise
a slow parse, an invalid edit, navigation while naming and a failed
write followed by Retry.

### The import's finished sheet offers no way to the imported mail

Usability — nice-to-have

Seen live: after "Import finished — 150 imported", the sheet offers
Show Report and Done. Done leaves the Unified Inbox, which is empty
after any import because imported mailboxes get no role, with the new
mailbox unselected under Local Archive. The empty-state entry above
covers the Inbox's side; this is the import's own exit.

Fix: a third button, "Show Mailbox", that selects the first mailbox the
job imported (the import result knows its sources) and is the default.
Test a one-mailbox import, a multi-source import and a finished job
reattached after a relaunch.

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

### A useless plain part becomes the preview

Usability — nice-to-have

Newsletters often carry a text part that only says "See HTML" or "View
this email in your browser", and the list shows that sentence as the
message's preview.

Fix: In `sb-mime`'s summary, take the snippet from the HTML part when the
text part is under about 80 characters and the HTML part has at least
five times as much text. Specify the rule in 07 beside the snippet's, and
test it with a newsletter, a real short note and an HTML part that holds
only a tracking image.

### Small visual slips

Visual and layout — nice-to-have

Seen side by side in the running app:

- The list says 09:44 and the reader 9:44 for the same message. Use one
  time style for both.
- "Show All Recipients" starts 2 pt right of the lines above it, and the
  tag field and the note 5 pt right. Give all of them the subject's edge.
- The welcome text ends with "so." alone on its last line. Shorten the
  sentence.
- The unread marker above the sender shifts only the sender line, so
  unread rows' subject and snippet sit off the sender's text edge. Give
  all three lines one text edge beside the marker's gutter.

Fix: One pull request for all four.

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

### The welcome's actions ignore write admission

Usability — nice-to-have

The first-run welcome's Add Proton Account…, Import Mail… and Add IMAP
Account… stay enabled while the archive can't be written (read-only
integrity, or the moment before the first health read), and a click
then does nothing: each command returns early on `backups.canWrite`
(`apps/macos/Sweetbriar/MainWindowController.swift`). The File menu
greys the same commands out through `isWriteEnabled()`, and Settings
disables its Accounts tab.

Fix: Give `WelcomeEmptyState` an observable write admission and disable
its actions by the File menu's rule; test the disabled state.

### A running import can't be seen once its sheet is closed

Usability — nice-to-have

Close keeps the import going, but the window then shows the welcome and
"0 messages" until the first batch commits, which takes minutes on a slow
disk. The user can't tell a running import from a failed one.

Fix: While an import job runs, show "Importing 0 of 260…" where the list
is empty, with a button that opens the sheet again.

### Import progress sits at "0 of N" until the first batch commits

Usability — nice-to-have

Seen live: "0 of 320 messages" for about 20 s in a Debug build, then
done. Progress counts committed 250-message batches (`MAX_IMPORT_BATCH`,
`crates/sb-store/src/imports/messages.rs:62`), which is by design for
durable checkpoints.

Fix: Report reading progress separately ("Reading 120 of 320…") so the
sheet moves before the first commit, and keep the committed count as
the durable figure.

### Activity rows lack context, and "Sign in again" ignores write state

Usability — nice-to-have

A second helper confirmed: Activity rows carry no account, target or
date, and their buttons no context for VoiceOver
(`apps/macos/Sweetbriar/ActivityWindow.swift:282-311`). "Sign in again"
stays enabled when the archive can't be written, and then does nothing
(`apps/macos/Sweetbriar/MainWindowController.swift:330`).

Fix: Show the account, the target and the date on each row and in its
buttons' accessibility labels, and disable "Sign in again" with the
reason while the archive is read-only.

### A failed rename of a saved view says nothing

Usability — nice-to-have

`renameSavedView` (`SidebarViewController.swift:283`) drops an empty
name without a word: Rename closes the sheet and nothing happens.

Fix: keep the sheet and say "A view needs a name", as a draft's empty
subject is refused.

### Microsoft 365 accounts are not identifiable by address in Settings

Usability — nice-to-have

`AccountsSettingsView.swift:100` shows the display name and kind, while
`Account` (`Types.swift:290`) carries a username but no primary address
for Graph accounts. Two Microsoft 365 accounts with the same display
name are indistinguishable.

Fix: Expose the primary sending address for Graph and IMAP accounts in
the account query and show it below the name in Settings. Test two
same-named accounts resolving to distinct addresses.

### Make scheduled times easy to scan across Out Box rows

Visual and layout (27 December 2026, source review at c4719c3b)

The four-line Out Box cell stacks subject, sender, recipients and a
tail-truncated detail label. Prototype a trailing time column for scheduled
rows, aligned on the subject baseline with monospaced digits. Keep the
date and full status accessible. At narrow widths fall back to the current
stack before subject or sender becomes unreadable. Compare finding the
next scheduled item among ten synthetic sends at 320 and 600 pt, in both
appearances, with 24-hour and 12-hour times and enlarged type. Retain
only if scanning improves without increasing row height.

### The Out Box detail pane loses focus on every poll

Usability — nice-to-have

A second helper confirmed: the Out Box rebuilds its detail pane on every
2 s poll (`apps/macos/Sweetbriar/OutBoxViewController.swift:205-289`),
dropping keyboard and VoiceOver focus.

Fix: Update the detail views in place when the selected attempt's data
changes, and leave them alone otherwise.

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

### The app icon set is thin at small sizes

Aesthetics and theming — nice-to-have

`AppIcon.appiconset` derives 16 to 1024 px from one 1024 px raster
(`media-sources/icon.png`).

Fix: A dedicated 16/32 px master or a vector master for the small end.

### The app has no appearance or accent control of its own

Aesthetics and theming — nice-to-have

Appearance follows the system and the per-account colour wash, but there
is no light/dark override and no accent choice for the app itself
(`AppearanceSettingsModel`).

Fix: Add an appearance override and a small accent palette, persisted in
settings, with a spec line first.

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

### Preview an email link before changing the default mail app

Ideas (27 December 2026, source review at c4719c3b)

Sending settings can change the default handler. Give hesitant users a
way to try the composer first. Preview a bundled example using an invalid
domain and the real MailtoLink parser in a read-only sheet. Show how a
plus address, Bcc and multiline body appear. Decide whether this merits
space in Settings after testing with first-time users. Verify Escape
restores focus, no default handler changes, no draft is saved, and no
address lookup, network request or send occurs.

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

### Jump to a heading in a long newsletter

Ideas · nice-to-have

Try a “Jump to Heading” menu in Reading view when a document contains
several headings. `ReadingRenderer` already knows the exact text range
of each heading as it appends the semantic blocks. Indent titles by
level and use parent headings to distinguish repeated names. A choice
scrolls to and announces that section. Escape returns to the body.

Test repeated headings, quotes, text resizing and navigating to the
next message while the menu is open. Recompute ranges with the text,
leave short mail alone and keep sender scripts disabled.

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

### Try the app with a temporary sample mailbox

Ideas — nice-to-have

Offer “Try Sample Mail” from the welcome view. Use a separate temporary
archive or demo window with synthetic examples of plain replies, a
newsletter, an attachment and quoted history. “Close Sample Mail”
returns to the original archive. Start with an ephemeral sample and
prove that its messages stay out of the owner's search, export, backup,
notifications and sync state.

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

### An "On this day" line from your own archive

Ideas — nice-to-have

On the anniversary of a milestone in the archive's own history (the
first import, the account added), a single quiet line above an empty
Unified Inbox points at one message from that day. Purely local,
opt-in, gone on the first scroll.

Fix: Prototype from the store's import records and list generations;
spec the retention and the opt-in.

### Draft age fades a row

Ideas — nice-to-have

Drafts and Out Box rows take a subtle warm-to-cool tint by age, so a
stale draft reads as stale without a badge or a new column.

Fix: Prototype from the row's `updated` date; compare both appearances
and Increase Contrast.

### A shortcut cheat sheet that learns

Ideas — nice-to-have

After the same command is chosen from the menu a few times, its
shortcut pulses briefly in the menu item — a local, opt-out nudge that
teaches the shortcut where the command already is, not an overlay
tutorial.

Fix: Count menu uses locally, pulse off under Reduce Motion, and keep
the "Keyboard Shortcuts…" reference as the source of truth.

### "N new above" pill in the list

Ideas — nice-to-have

When new mail lands in the shown mailbox while the list is scrolled
down, a slim pill pinned to the list's top edge ("3 new — jump to top")
scrolls to rank 0 on click; iOS Mail has the equivalent. The pieces
exist (`subscribeNewMail` → `NewMailNotifier`, the list's
`scrollToRank`).

### Sender photos from Contacts in the monogram

Ideas — nice-to-have

Rows draw a letter monogram; when macOS Contacts (with the user's
permission) has a photo for the sender, draw it in the monogram disc
instead, falling back to the letter.

### A dark-backgrounds setting for sender HTML

Ideas — nice-to-have

PR #706 shows a message that sets no colour on the window's surface and
one that sets any on white. Make the trade-off the user's
with Settings → Reading → "Use dark backgrounds for messages", off by
default as Mail's iOS setting: off keeps sender HTML on white in both
appearances, which is what mail is authored for; on uses the window
surface for messages that set no background.

Fix: a reader setting over the canvas rule in #706, with the remote
content and appearance settings as the pattern.

### A reader distraction-free toggle

Ideas — nice-to-have

Double-clicking the reader's header (or a toggle) collapses the header
and attachments into a slim bar so the body takes the pane; a lighter
companion to "Give the reader body a consistent share of the window".

### Compose window tinted by its From identity

Ideas — nice-to-have

Reuse the compose-cue tint as a 2 pt window edge keyed off the draft's
From identity (`AccountAppearance` tokens), so a glance at the window
says which account the draft sends from.

### ⌥Space marks read and advances in the list

Ideas — nice-to-have

With one row selected, Space pages the reader; ⌥Space would mark the
row read and select the next — the classic triage gesture, through the
existing `MessageTableView` command plumbing
(`apps/macos/Sweetbriar/MessageTableView.swift:42`).

### "Waiting for a reply"

Ideas — nice-to-have

A sent message can ask for a reminder when nobody has answered (05
"Answers"). What is still missing is a view: messages you sent with a
question that got no reply in N days without having asked for a
reminder, and messages to you that ask something you haven't answered.
Nothing leaves the Mac.

### Weekday check

Ideas — nice-to-have

"See you on Tuesday, 14 January", and the 14th is a Wednesday. Everyone
has sent this, and hardly any mail client notices. Underline it in the
composer and offer both corrections: the right weekday, or the nearest
date that is a Tuesday.

Fix: A pure `SweetbriarBridge` function that finds a weekday next to a
date and compares them, for English, German and French to begin with. It
stays silent when the year is unclear and skips quoted text, as
`AttachmentMention` (PR #807) does. Mark it as the spelling checker marks
a word, never with a dialog.

### First letter

Ideas — nice-to-have

A quiet line in the reader, "First message from this address", when the
archive holds no earlier mail from it. It greets a new acquaintance, and
it warns when a familiar name suddenly writes from an unknown address.

Fix: Add an indexed lookup of the oldest message by normalised sender
address to the reader's record (07). Say nothing while the archive is
still syncing, when "first" would be a guess. Say it more plainly when
the display name matches another known address.

### Compare two backups before choosing a restore point

Ideas · nice-to-have

For two backups made on the same day, let someone compare dates,
locations, verification times and verdicts, object counts and total
bytes side by side. `BackupGeneration` in `BackupListing.swift` already
exposes these. Object counts include more than mail. Label the unit
accurately and distinguish unavailable values from zero.

Prototype a read-only comparison beside the existing generation list.
Keep Restore separate with one explicitly chosen generation. Exercise
an incomplete backup, an offline destination and a stale verification.
Do not open messages or infer which mail changed from a byte delta.

### Earlier versions of an attachment

Ideas — nice-to-have

When `Offer v3.pdf` arrives, its row could say "2 earlier versions" and
list files with a similar name from the same people, newest first.

Fix: Attachment names are in the search index. Strip version marks
(`v3`, `final`, `(2)`, dates), look up the stem among the
correspondents' mail, and open the message a version came with. Look it
up when the row is asked, not on every open.

### Pressed flowers

Ideas — nice-to-have

An empty Inbox shows a small line drawing of a sweetbriar, in the stage
the plant has at that time of year: bare thorns, leaves, bud, bloom, hip.
No counter, no streak and no animation. It joins the empty-inbox
illustration of the spike list below and the blooming Dock briar above;
draw the stages once for both.

Fix: Four to six vector drawings in the label colours, behind the text of
the empty state, chosen by month, with the hemisphere from the region.

### Read a message aloud

Ideas — nice-to-have

Edit → Speech works on selected plain text only. The Reading view's text
already leaves out navigation and hidden text, so it is what one wants to
hear while cooking.

Fix: View → Start Speaking reads the Reading view's text with
`AVSpeechSynthesizer`, in the voice of the text's language, without
quotes and signature, and stops when another message is opened. Add it to
`ShortcutCatalog` only if it gets keys.

### Remember recent commands and places in the command palette

Ideas — nice-to-have

`⌘K` currently opens a static alphabetical list. Remember the last
three places and commands and show them before the full list while the
field is empty, so the palette behaves like a Mac command surface.

Fix: Store only entry ids and command ids locally, with no message
content. Show a "Recent" section when the query is empty and seed
selection from it. Keep ranking stable when a recent disappears. Test
cold launch, a removed saved view or mailbox, and duplicate labels.

### Per-message reader scroll memory

Ideas — nice-to-have

The app remembers per-sender Reading View preference and list
selection, but switching between two long messages resets the reader's
scroll position. Keep the last scroll offset per occurrence for the
current session and restore it when the same message opens again in
the main reader or a message window.

Fix: Clear the offset when the message closes, on restore, and when the
rendition changes (HTML, plain text, source or text size). Keep it
session-only unless the spec asks to persist it. Test two long
messages, a text-size change, and reopening after a restore.

### Show what changed in the last Microsoft 365 folder sync

Ideas — nice-to-have

Graph sync checks every folder every five minutes, but Activity does
not show the last folder scan's shape or result. A slow or
rate-limited Microsoft 365 sync is therefore visible only in logs.

Fix: Expose the last folder scan time, the number of folders read and
any partial-result count, with no message content, and show them in an
expandable Activity detail. Test a normal pass, a rate-limited pass and
an account with no folders.

### Reuse the last organization registration when adding Microsoft 365 accounts

Ideas — nice-to-have

After one organization's Microsoft 365 account is connected, Import
Accounts and Add Microsoft 365 Account make the user re-enter or toggle
the tenant and client IDs for every mailbox. Offer the last successful
organization registration as a named choice while keeping the shared
default.

Fix: Remember only the tenant ID and client ID, never a token or
address, and name the choice from the tenant display name or domain.
This pairs with the reauthorization prefill for existing accounts.
Test multiple organizations and a changed tenant.

### A Today view grouped by sender and next action

Ideas — nice-to-have

A deliberately calm Today view groups today's mail by sender or thread
and shows only the next action, unread count and reply state. This is
not a saved query or conversation view; it is an editorial opening
surface for the first five minutes of the day. It complements the Calm
Inbox filter above.

Fix: Prototype behind a setting with no new storage beyond existing
rows, and define what "today" means across time zones and accounts.

### Explain when filing leaves a message in the current filter

Ideas — nice-to-have

When a message matches a saved search or filter and a mailbox move does
not remove it from that view, the optimistic-hide code already knows
whether the action takes rows out. Show "This view will still list it"
in the filing toast and undo copy so the user does not think the move
failed.

Fix: Reuse `FilingAction.takesRows(outOf:mailbox:)` to add one
explanatory line when the current window is a search or saved filter
and the action does not remove the row. Test Move to… and Archive in a
filtered view.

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

### `NetworkRoute` equality compares gateway `debugDescription`

Bugs — nice-to-have

`apps/macos/Sweetbriar/NetworkWatch.swift`: `NetworkRoute.init(_:
NWPath)` builds `way` from `path.gateways.map(\.debugDescription)`.
`debugDescription` is a debugging string, not a stable identifier; its
format can change between macOS releases or include ephemeral details,
causing `reconnects(after:)` to report a route change (and trigger
`retry_connections`) when nothing actually changed, or miss a real
change.

Fix: compare gateways by a stable property (interface name plus
`path.status`, or a hash of the gateway addresses), and add a test
that two `NWPath`s describing the same route compare equal.

### `MessageRowFormatter.monogram` returns "?" for an empty account id

Bugs — nice-to-have

`apps/macos/Sweetbriar/MessageRowPresentation.swift`:
`monogram(for:)` splits the account id on "-" and takes the first
character of the last component. An empty string yields "?". Account
ids come from the core and should never be empty, but a defensive
fallback would cover this too.

Fix: extend the existing monogram fix ("Account rail colours collide
and monograms can be digits" above) to also handle the empty id case,
falling back to "?" only when there is genuinely no letter anywhere.

### `HangWatch` reports through `print` on failure, which itself can hang

Performance — nice-to-have

`apps/macos/Sweetbriar/AppDelegate.swift` `observeHangs()`: the
`HangWatch` callback does `print("report_hang: ...")` on error. `print`
to stderr is a synchronous write that can block; on a hung main thread
this adds a second stall. The same pattern exists in `observeNetwork()`
(`retry_connections`) and `reportAppActive()` (`set_app_active`).

Fix: route these diagnostics through the core's own event log (the
`report_hang` FFI call already logs) or a non-blocking logger, rather
than `print` on the main actor. `NewMailNotifier` has two more that
matter more: a dead subscription, which leaves notifications off for
the session, and a refused notification (`NewMailNotifier.swift:243`,
`:168`).

### `IntegrityBannerAccessory.measure()` calls `sizeThatFits` on every observation change

Performance — nice-to-have

`apps/macos/Sweetbriar/IntegrityBanner.swift`:
`IntegrityBannerAccessory.observe()` re-runs `measure()` on every
change to `model.isClosed`, `model.health` or `model.healthError`.
`measure()` calls `banner.sizeThatFits(in:)` with a height of 10,000,
which lays out the entire SwiftUI banner. During a backup or restore
the health model can change frequently, each change triggering a full
layout pass on the main actor.

Fix: debounce the re-measure (coalesce onto the next run-loop tick),
or only re-measure when the banner's visible content actually changes.

### The shortcut reference's test walks only keyed items

General issues — nice-to-have

`ShortcutHelpTests.theCatalogAndTheMenuBarGiveTheSameKeys` compares the
catalog with the menu bar for items that have a key only, so a command
without one can leave the catalog unnoticed. On `fdcbd569` six had:
Add Microsoft 365 Account…, Import Accounts…, Customize Toolbar…,
Zoom, Bring All to Front and Keyboard Shortcuts…; PR #835 adds the
first two.

Fix: walk every leaf item of Sweetbriar's own menus, keyed or not, and
require each in the catalog. A Sweetbriar command carries an
identifier in `ch.lkmc.Sweetbriar.cmd.`; AppKit gives its own items
identifiers too, so `identifier != nil` is no test, and the Debug menu
stays out. A test that did this on `fdcbd569` (written, not opened;
the four AppKit rows join the two #835 adds):

```swift
func walk(_ menu: NSMenu, debug: Bool = false) {
    for item in menu.items {
        if let submenu = item.submenu {
            walk(submenu, debug: debug || submenu.title == "Debug")
            continue
        }
        let own = item.identifier?.rawValue.hasPrefix("ch.lkmc.Sweetbriar.cmd.") == true
        guard !debug, own else { continue }
        let title = aliases[item.title] ?? item.title
        #expect(actions.contains(title), "the catalog lacks \(title)")
    }
}
```

### No keyboard shortcut for "Mark All as Read" (needs spec first)

Missing features — nice-to-have

`MarkAllRead.swift` defines which account the command acts on, and
`MainMenu.swift` has the `markAllRead` command id, but the menu item
has no key equivalent. spec/08 does not name the command, so the spec
changes first. A natural shortcut extends "Mark as Read" (⇧⌘U) with
Option: ⌥⇧⌘U.

Fix: add a spec line, then assign the shortcut in `MainMenu.swift`,
add it to `ShortcutCatalog`, and cover it in `MainMenuTests`.

### No selection summary for accessibility

Missing features — nice-to-have

The list's VoiceOver label covers one row at a time. With a multi-row
selection there is no way to hear a summary ("9,990 messages, 3
unread"). `ContextClickTarget.targetSummary(count:)` already formats
the count for the context-menu header.

Fix: add an accessibility announcement (or a status-line update) when
the selection changes to more than one row, using the existing
`targetSummary` formatter. Test with VoiceOver.

### Welcome screen buttons lack a default-button treatment

Visual and layout — nice-to-have

`apps/macos/Sweetbriar/WelcomeEmptyState.swift`: the two prominent
buttons ("Add Proton Account…", "Import Mail…") and the two link-style
buttons below them have no explicit default-button treatment. On first
launch, pressing Return does nothing obvious.

Fix: make "Add Proton Account…" the default button (responds to
Return) when the welcome is showing. Test keyboard-only navigation.

Seen at 1180 × 760 in Dark Mode: the three account actions are split
by "Import Mail…", and the two newest ("Add Microsoft 365 Account…",
"Add IMAP Account…") are blue text links under two bordered buttons,
as spec/08 asks for the IMAP one. One "Add Account…" button with the
Settings menu's items (Proton, Microsoft 365, IMAP, Import Accounts…)
and "Import Mail…" as the second action would group them; that is a
spec change ("IMAP account setup"). The reassurance's "Nothing is
sent or mailed until you say so" says "sent" twice.

Check the first-run composition at 1180 × 760 in Dark Mode. With a
320 pt list the reassurance ends with “so.” alone on a line, and
“No messages” and “No message selected” sit beside one another.
Try one welcome heading and a shorter reassurance that keeps the
promise about sending and moving mail. Keep the four setup routes
and the ordinary empty mailbox and reader states after setup.
Check increased text size, keyboard focus and the restore write gate.

### `HangWatch` threshold is a hardcoded 1 second with no way to tune it

Usability — nice-to-have

`apps/macos/Sweetbriar/HangWatch.swift`: `init(threshold: Duration =
.seconds(1))`. On a slow machine or under heavy load a 1-second
threshold may produce noisy logs. There is no user default or debug
setting to adjust it.

Fix: read the threshold from a user default (e.g.
`hangReportThresholdMs`) defaulting to 1000, so the owner can tune it
without a code change. Keep the default unchanged.

### Out Box and Drafts rows use a fixed 74 pt height that clips larger text

Usability — nice-to-have

`apps/macos/Sweetbriar/OutBoxViewController.swift` sets
`tableView.rowHeight = 74`; `DraftsListViewController` does the same.
The main list's fixed 56 pt pitch is tracked above ("Row heights can't
follow larger text"); the same issue exists independently in these two
panes and is not called out there.

Fix: include the Out Box and Drafts row heights in the same
measured-text-extents work, or at minimum add a note to that entry so
the fix covers all three lists.

### Skip the new-mail banner while Sweetbriar is in front

Ideas — nice-to-have; needs a product decision

Mail for the Inbox on screen posts nothing. Mail for any other Inbox
still shows a banner over the app the user is working in; PR #789 only
silences its sound. Leaving just the Notification Center entry would be
calmer, but a banner is also the quickest way to that Inbox, which is
why `userNotificationCenter(_:willPresent:)`
(`apps/macos/Sweetbriar/AppDelegate.swift:738`) shows it today.

Fix: Decide that first. Then answer with `.list` alone for a new-mail
notification while the app is active, keep the banner for the Out Box
and reminders, and say so in spec/10 "Notifications". Builds on #789.

### A "quiet hours" schedule for notifications

Ideas — nice-to-have

`NewMailNotifier` has per-account unseen counts and a global previews
setting. A simple quiet-hours window (e.g. 22:00–07:00 local) during
which notifications are held and delivered as a single summary at the
end would be a small, self-contained addition. Spec first (spec/10).

### Microsoft 365 folder deltas are re-listed from scratch on every sync

Performance — nice-to-have

`crates/sb-engine/src/graph.rs:445-475` starts `api.folders` with
`cursor = None` on every sync and walks the whole folder inventory,
while only per-mailbox message cursors are persisted
(`crates/sb-store/src/graph.rs:300-355`). Every five-minute pass
therefore re-fetches the folder delta and can page through it again,
adding avoidable latency and Microsoft Graph throttling exposure even
when neither folders nor messages changed.

Fix: Persist the account's last folder delta link beside
`graph_accounts`, with schema, restore, reauthorization and expired-link
reset semantics. Follow next links to the final delta link, and keep the
folder cursor and mailbox cursor advances in separate transactions so
one failure does not lose the other. Continue handling `@removed`
folders, hidden folders and search-folder conversion. Test an unchanged
sync making no folder-listing request, a rename, an added or removed
folder, an expired cursor, and restore/reauthorization.

### Microsoft 365 sync repeats four well-known-folder reads every pass

Performance — lead

`filing::roles` queries Archive, Deleted Items, Sent Items and Drafts
sequentially on every worker pass
(`crates/sb-engine/src/graph.rs:435-438`,
`crates/sb-engine/src/graph/filing.rs`). The IDs and roles change
rarely, so each Graph account adds four round trips to every five-minute
sync and serializes them with message-body work.

Fix: Cache the resolved role IDs in `graph_accounts`/`mailboxes`,
refresh when a folder listing says one is missing or reconfigured, and
invalidate on reauthorization. Measure request count and pass latency
with a fake Graph server before changing the worker cadence.

### Older read-only Microsoft 365 accounts look healthy despite no sender

Usability — nice-to-have

`restore` checks stored filing and sending grants
(`crates/sb-engine/src/graph.rs:364-386`), but the Mac account DTO
carries only `graphCanFile`
(`apps/macos/SweetbriarBridge/Types.swift:290-324`) and
`AccountsSettingsView.swift:111-120` shows “Microsoft 365 · Login
keychain” when the account has no validated default sending identity.
An account connected before Mail.Send was required otherwise appears
fully connected until Send is unavailable.

Fix: Expose whether a Graph account has a validated default sender (or
whether its current grant includes Mail.Send), then show a specific
“Sign in again to enable sending” state in Settings and Activity with a
direct reauthorization action. Keep an account intentionally configured
read-only distinguishable from one with no verified From identity. Test
legacy read-only and current sendable accounts in the bridge and
Settings presentation.

### Read-only Microsoft 365 accounts do not discover role folders

General issues / missing behavior — nice-to-have

`filing::roles` only runs inside `if api.can_file()`
(`crates/sb-engine/src/graph.rs:435-438`). It performs only
`GET /me/mailFolders/{wellKnownName}` reads, yet read-only accounts never
learn that their Sent, Drafts, Archive and Trash folders have roles.
Before the user signs in again to enable writes, those folders cannot
appear in the unified views or sort as leading folders.

Fix: Confirm with Microsoft's least-privilege permissions that these
reads work for a `Mail.Read`-only token, then discover roles
independently of the write grant (or derive `wellKnownName` from the
folder delta). Test a read-only client with scripted well-known
responses and a 403 fallback.

### Over-complex HTML can leak hidden text in the plain rendition

Correctness / security — nice-to-have

`crates/sb-mime/src/search_document.rs:16-19` falls back to
`mail_parser::decoders::html::html_to_text` when the bounded HTML5
walker exceeds `MAX_NODES`/`MAX_WORK`
(`crates/sb-mime/src/search_document/html.rs`). That upstream reducer
ignores `hidden`, `display:none` and `visibility:hidden`, so a large
newsletter's hidden preheader can reappear in the reader's plain
rendition although the normal HTML and plain paths omit it.

Fix: Make the fallback preserve hidden-element semantics, or use an
explicit visible-body-only or content-unavailable fallback for
`HiddenText::LeftOut` instead of raw upstream text. Add a boundary test
just over the 10,000-node/tree-work limit with a hidden preheader and a
visible body.

### Immediate AUTHENTICATE PLAIN refusal is reported as unusable IMAP

Usability — nice-to-have

`crates/sb-imap/src/exchange.rs:240-249` turns a tagged NO before the
server's AUTHENTICATE continuation into a generic `Command` error, and
`classify_imap_probe` (`crates/sb-resources/src/accounts.rs:225-258`)
maps that to `ServerProtocol`, telling the user the server's replies
were not usable IMAP. This is a valid pre-credential refusal, not a
protocol fault; `spec/04-sync-imap.md` also says a refusal before the
credential response is not about the credentials, so mapping it to
`LoginRefused` would wrongly ask for another password.

Fix: Introduce a typed pre-credential authentication refusal and map it
to a specific “server did not accept password sign-in” message that asks
the user to check the server or ask its provider; keep tagged NO after
credentials as a password refusal and BAD as a protocol fault. Cover
both immediate-NO and continuation-then-NO sequences.

### Resizable Settings has no minimum content size

Visual and layout — nice-to-have; needs rendered confirmation

`AppearanceSettingsWindow.init`
(`apps/macos/Sweetbriar/AppearanceSettingsWindow.swift:25-39`) creates
a resizable 780 × 680 window without setting `contentMinSize`, and the
hosted tabs set only maximum sizes. The Appearance preview, Accounts
folder picker and Sending signature editor include fixed-width controls,
so the window can be shrunk below a usable layout.
`ShortcutHelpWindowController` already gives its SwiftUI content a
minimum size.

Fix: Measure every tab, including long localized labels and the Accounts
list, then set the smallest usable `contentMinSize`. Cover it with an
offscreen `NSHostingView` sizing test and verify the compact layout
before choosing the exact bound.

### Drag a message onto a compose window

Ideas — nice-to-have

The list already exposes drag promises, and the composer accepts file
attachments, but dropping a message on an open compose window does
nothing. Let the drop preview offer the original `.eml` attachment or a
quoted excerpt, reusing the attachment safety checks and recipient
validation.

Fix: Add the message pasteboard type and a visible composer drop target,
previewing the two actions and refusing the same unsafe attachment paths
as Attach Files. Test accepted and cancelled drops and the blocked-path
case.

### A “Later” shelf for scheduled sends

Ideas — nice-to-have

Send Later currently lives behind status words in the Out Box. A compact
upcoming-send strip above the list, or a quiet sidebar count for the
next scheduled message, would make the queue visible and complement the
existing reminder notifications.

Fix: Prototype one placement at 320 and 600 pt in both appearances, with
the next scheduled time, sender and direct scroll/select/cancel for the
exact attempt. Keep it absent when the queue is empty and respect
previews.

### Render calendar invitations as native event cards

Ideas — nice-to-have

Messages carrying `text/calendar` are flattened into prose. Once the
core exposes a safe, explicit calendar-action contract, summary, when,
where and organizer can appear as a compact reader card with Accept,
Maybe and Decline.

Fix: Specify consent, attendee identity and durable action semantics
before implementing. Route choices through the existing send flow,
never invoke Calendar access without user consent, preserve the
original body, and do not claim an action landed until the core
confirms it. A lightweight agenda strip of upcoming invites is a separate
optional prototype once that contract exists.

### Post-commit worker wakes sit outside the counted command boundary

Bugs (nice-to-have)

`command` counts only its supplied work body, but post-commit
`account_jobs().wake()` calls, and some direct send writes, run outside
it (`engine.rs:993-1027`, `flags.rs:161-163,283-285`,
`filing.rs:219-220`, `send.rs:162-171,332-350`). If a caller drops its
future after the write commits but before the outer wake, the durable
command succeeds without nudging the worker.

Fix: Move post-commit wakes and `rows_changed` inside the counted
command worker after a committed non-replayed effect. Route direct send
queue writes through that boundary or an eager detached task. Do not
wake on replay.

Tests: Hold the writer, poll an accepted send or intent command once,
drop its future, release, and assert the worker poll or fake-server
request still runs. A same-key replay must not wake again.

### Async lifecycle FFI calls bypass the mandatory cancellation boundary

Bugs (nice-to-have)

`retry_connections`, `report_hang` and `set_app_active` are async FFI
exports with no `CancelToken` (`sb-ffi/src/accounts.rs:701-731`). They
wait directly on `service.read()`, although spec/07 requires every async
FFI call except `shutdown` and `close_window` to stop at the next await
when cancelled.

Fix: Add `Arc<CancelToken>` to all three, acquire the lifecycle read
lock through the existing `until_cancelled` helper, regenerate Swift
bindings, and update `CoreBridge` call sites.

Tests: Hold the core write lock, start each signal with a fresh token,
cancel it and require `Cancelled`; a pre-cancelled call must deliver no
signal.

### Shell menu commands remain enabled when they can only beep or no-op

Usability (nice-to-have)

Search Mail, Show Sidebar, Command Palette and Window -> Activity have
no readiness predicates in menu validation, or enable solely on window
visibility (`MainWindowController.swift:884-901,1396-1435`,
`AppDelegate.swift:261,294-300`, `MainMenu.swift:949-976`). On Drafts,
Out Box, before sidebar installation, and after archive close they look
enabled but beep or do nothing. Toolbar variants already check some of
these conditions.

Fix: Validate each menu item with the same predicate as its action or
toolbar item: search enabled, split exists, sidebar and model ready,
Activity model and bridge current. Inject Activity availability into
`MainWindowBuilder`.

Tests: Assert these items are disabled on Drafts and Out Box, before
sidebar installation and after archive closure, and enabled in a ready
message window.

### Appearance settings keeps a stale account list after adds and renames

Bugs (nice-to-have)

`AccountAppearanceSettings` loads `bridge.accounts()` once in `.task`
(`AppearanceSettingsWindow.swift:223-235,332-343`). The shared
`AccountsRefresh` only drives the Accounts tab. After a rename or add,
the Appearance picker and page preview keep old names or omit the new
account until Settings is reopened.

Fix: Observe the account-list revision from Accounts or a shared model,
reload while preserving the selected account id, and fall back when
that account vanished.

Tests: Keep the Appearance view alive, add and rename an account, and
assert the picker and cue preview update without reopening Settings.

### Account read failures have no visible retry path

Usability (nice-to-have)

Sidebar keeps `lastError` but never surfaces it
(`SidebarViewController.swift:191-204`). Accounts shows `loadError`
without Retry and later success does not clear it
(`AccountsSettingsView.swift:36-39`). Activity shows an account-read
error with no Retry and can still render "No accounts"; a failed name
read also removes the Sign in Again action
(`ActivityWindow.swift:143-177,193-233`).

Fix: Add inline error rows with Retry, preserve the last good data,
clear stale errors after successful reads, and distinguish Activity's
loading, failed and empty states. Keep Sign in Again available from an
account id or retry before hiding it.

Tests: Fail a reload after success and assert stale rows plus visible
Retry; succeed and assert cleared error. For Activity, fail `accounts()`
while health has a `signInAgain` row, assert Retry is offered, and
assert no "No accounts" message appears alongside an error.

### History reminder status in Out Box never updates while only History is shown

Bugs (nice-to-have)

Out Box polling runs only while `hasLiveRows`
(`OutBoxViewController.swift:203-211`,
`OutBoxModel.swift:69-72,295-300`). An accepted history row with a
future reminder shows "Sent, reminder <time> if nobody replies"; when
that time passes, core `unanswered` flips but no reload occurs because
only history rows remain.

Fix: Add a `needsPolling` or pending-reminder predicate for history
rows with `remindAtMs != nil`, `answeredAtMs == nil` and
`unanswered == false`, and poll while either live rows or pending
history reminders exist. Stop once the reminder resolves.

Tests: Fake Out Box with only an accepted history row and a future
reminder; assert polling and reload occur, status becomes "Sent, no
reply yet", and polling stops after resolution.

### Graph accounts have no Sign In Again in the sidebar context menu

Usability (nice-to-have)

`protonAccount(forRow:)` returns only `.proton`
(`SidebarModel.swift:126-133`), and `MainWindowController` wires the
context-menu callback directly to `beginProtonSignIn`
(`MainWindowController.swift:463`, `AppDelegate.swift:415-425`). Graph
accounts support Sign In Again in Activity and Settings, but the
sidebar context menu hides it.

Fix: Generalize the lookup to accounts that require sign-in, including
Proton and Graph; IMAP uses Change Password. Dispatch in
`MainWindowController` by account kind and reuse
`beginGraphAccountSetup(signingInAgain:)`.

Tests: A Graph account's heading or mailbox row shows enabled Sign In
Again and invokes the Graph setup closure. Local and IMAP rows stay
hidden, and a read-only archive disables it.

### Appearance settings stacks account colors in a tall single column

Visual and layout (nice-to-have)

The Account color picker uses `.pickerStyle(.radioGroup)` for every
palette preset (`AppearanceSettingsWindow.swift:270-297`), rendering one
tall column of circles and names in the left third of the 780 x 764
Settings pane. Most of the pane is empty and the custom color, letter,
logo and theme previews are pushed below the fold.

Fix: Present presets as a compact three or four column swatch grid, or
a popup with colored circles and names, keeping each color's
accessibility label and visible selection state. Keep previews and Logo
controls within the first viewport where width allows.

Tests: Render at 780 x 764 and narrower widths: all presets are
reachable, selected state is visible without relying on color alone,
and light/dark previews remain reachable without excessive scrolling.

### Undo Send countdown starts late and restarts after a failed cancellation

Bugs (nice-to-have)

`beginHold` starts a local integer countdown only after awaiting
reminder and settings work (`ComposeSendModel.swift:151-154,205-234`),
although the core hold began at queue time. On a failed cancel,
`hold(attemptId, for: remaining)` restores the old integer
(`:238-263`), restarting the displayed countdown even though the core
deadline advanced.

Fix: Track an absolute hold deadline, preferring `hold_until` from the
queued attempt or a monotonic capture before post-queue awaits.
Recompute remaining time after every await and after cancel failure, and
never increase it.

Tests: Advance a manual clock during reminder/settings work and a
failed cancel; assert displayed remaining time decreases and expires on
the core deadline.

### Recipient-fence banners retain stale appearance and dark-mode colors

Bugs (nice-to-have)

Banner content equality excludes appearance, and banners are rebuilt
only when content changes (`RecipientFenceBanners.swift:53-70`,
`ComposeWindowController.swift:1125-1155`). Account chips hold the
appearance snapshot captured at construction (`AccountChip.swift:90-104`).
If appearance arrives after a fence banner or the user changes account
colors or Dark Mode, the strip updates but banner chips stay neutral or
stale.

Fix: Update chip appearance when appearance changes, or include an
appearance revision in the rebuild key while preserving keyboard focus.

Tests: Show a fence banner without appearance, install appearance,
change account color and toggle Dark Mode; assert chips update in place.

### Compose-cue previews clip long or large identity labels

Visual and layout (nice-to-have)

The preview fixes its height at 68 pt and pins the real strip to 32 pt
(`ComposeCuePreview.swift:9-12,44-66`,
`IdentityStripView.swift:214-231`). Long account or address labels and
larger Dynamic Type wrap in the real strip but clip in Settings
previews, misrepresenting the chosen appearance.

Fix: Derive preview height from the strip's intrinsic content height
plus titlebar and editor insets; invalidate layout on content, font or
width changes.

Tests: Render each mode with a long address and 26 pt font; assert strip
height equals intrinsic height and all lines remain visible at narrow
and wide Settings widths.

### Recipient-fence and cross-account "Use" can route to an unsendable IMAP identity

Bugs (nice-to-have)

`isSelectable` includes IMAP identities
(`ComposeIdentityModel.swift:319-321`), so recipient-fence and
cross-account "Use" suggestions offer an IMAP account. The composer's
Send admission requires Proton or Graph because generic IMAP has no
SMTP worker yet (`CrossAccountBannerModel.swift:98-106`,
`RecipientFenceBanners.swift:35-38`,
`ComposeWindowController.swift:1422-1423`), so the suggested recovery
action leads to a route where Send stays disabled.

Fix: Separate "can be stored on a draft" from "can send now"; filter Use
suggestions to identities whose account kind can send now, or mark them
unavailable with an explanation. Keep intentional local draft routing.

Tests: A catalog with IMAP and Proton identities offers only Proton for
a blocked fence; selecting an existing IMAP route still displays it but
does not claim Send works, and Send admission is unchanged.

### Pasting a TIFF image decodes and re-encodes synchronously on the main actor

Performance (nice-to-have)

`pastedImage(from:)` calls `NSBitmapImageRep(data:)` and PNG
representation inline during paste (`ComposeAttachmentControls.swift:143-168`,
`ComposerTextView.swift:290-308`). A large TIFF screenshot or scan blocks
the main actor, freezing typing and spiking memory.

Fix: Move TIFF decoding and PNG encoding off the main actor, bound pixel
and byte counts before conversion, and report oversized or undecodable
images in the attachment row.

Tests: Paste a large synthetic TIFF while sampling a main-actor
heartbeat; assert responsiveness, bounded memory and an actionable error
for oversized input.

### Add Next and Previous Unread navigation commands

Ideas (nice-to-have)

The message list has no standard Next/Previous Unread or Flagged command.
Users with a long Unified Inbox must scan or search manually, and there
is no "next unread in this mailbox" or "next unread across accounts"
affordance (`MainMenu.swift`, `MainWindowController.swift`,
`AppKitPrototypeList.swift`).

Fix: Add Message -> Next Unread and Previous Unread, optionally Next
Flagged, with equivalents such as Option-Command-Down/Up. Jump selection
to the nearest matching row, wrap once with a status announcement, and
enable only when a message list with a searchable index is shown. Keep
reader text navigation untouched.

Tests: Search a synthetic index for matching rows, assert selection
moves and scrolls to the row, announcements name the destination, wrap
and no-match states are explicit, and Drafts and Out Box disable the
commands.

### Date-group separators in long message lists (experimental)

Ideas (nice-to-have)

Rows show individual dates but no persistent grouping, so a long mailbox
has no visual rhythm or quick "where am I" landmark
(`AppKitPrototypeList.swift`, `ListWindowModel.swift`).

Fix: Prototype a dense, optional date separator row (Today, Yesterday,
Earlier this week, Older) driven by row sort dates in the view layer, not
the core index. Keep row pitch and selection mapping exact, hide
separators in relevance/search mode unless requested, and measure scroll
performance on the 500k benchmark before shipping.

Tests: Synthetic rows around day and week boundaries produce stable
separators under scroll, selection and new-mail invalidation; benchmark
stays within budget; a preference disables them.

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
- The licence bundling build phase puts rustup's bin directory on
  PATH. Running `scripts/bundle-notices.sh` with only `/usr/bin:/bin`
  in the inherited PATH copied the pinned Rust toolchain's notices.
- The 800 pt main window minimum leaves about 20 pt of slack before
  dividers after the 180, 320 and 280 pt pane minima. The 20 pt was
  previously described as the entire reader width. The compact
  walkthrough on `7d381104` kept the reader about 318 pt wide.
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
- Search parse spans can't trap on a mid-scalar offset:
  `SearchParseSpan.utf16Range` offsets with `limitedBy:` and converts
  with `samePosition(in:)`, which returns nil off a scalar boundary,
  native or bridged (`SearchFieldModelTests`).
- Message windows cascade: `NSWindow.cascadeTopLeft(from:)` moves the
  window to the point and returns the next one
  (`apps/macos/Sweetbriar/MessageWindowController.swift:200`).
- The row's text indent follows the marker's actual visibility since
  #610 (`contentX` from `showsMarker`).
- A selector-based `NotificationCenter` registration does not outlive its
  observer on current macOS: the centre holds the observer unowned and
  drops the registration when it dies, so a post after the observer is
  gone is a no-op rather than a message to freed memory. The row cells'
  accessibility observer and the list's clip-view observers are
  untidy, not a crash and not a growing leak (checked with a
  standalone Foundation program). PRs #701 and #703 remove them
  anyway.
- Reply threading ids can't smuggle `> <` into `compose`: reply ids come
  from parsed header summaries (`crates/sb-engine/src/send.rs:215-238`),
  which take them from `mail-parser`'s message-id parser
  (`crates/sb-mime/src/extract.rs:64-70`) without angle brackets, and
  `sb-mime` is workspace-internal. Stricter checks in `compose` would
  only be defence in depth.
- `DisplayLinkClock`'s `@unchecked Sendable` is sound: the waiters list
  is behind a lock and the link is only touched on the main thread
  (2026-12-27 pass).
- `FrameBatcher.post` hopping to the main actor via `Task` is correct;
  the batcher is `@MainActor` and all mutable state is isolated
  (2026-12-27 pass).
- `HangMeter` using `CLOCK_UPTIME_RAW` is intentional: the clock stops
  during sleep, so a sleeping Mac does not register a false hang
  (2026-12-27 pass).
- `ShortcutHelpTests.theCatalogAndTheMenuBarGiveTheSameKeys` already
  enforces that the shortcut catalog and the menu bar give the same
  keys, so the catalog cannot drift silently (2026-12-27 pass).

- Overlapping HTML finds don't mix their results: each find carries
  `findRequest` (`HTMLReaderView.swift:613`) and an older completion is
  dropped (2026-12-27 pass).
- A 401 after a token refresh or from a cached token doesn't loop the
  Microsoft 365 worker: the cached retry clears `api`, and the second
  try has `cached == false`, so another 401 pauses the account and asks
  for a sign-in after one immediate retry (2026-12-27 pass).
- Graph PKCE uses 32 random bytes, S256, a fresh state, strict callback
  shape validation, constant-time state comparison, and no server text
  in user errors (2026-12-27 DeepSeek V4 pass).
- The Microsoft 365 browser-link fallback only accepts a callback whose
  state belongs to the active sign-in, and another app or website
  cannot cancel an in-flight attempt (2026-12-27 DeepSeek V4 pass).
- Graph HTTPS origin validation rejects HTTP, alternate hosts, userinfo,
  nonstandard ports, fragments, and paths outside `/v1.0/`
  (2026-12-27 DeepSeek V4 pass).
- Graph submission commits the request boundary before sending and
  never replays an ambiguous result; only a definite refusal is shown
  as failed (2026-12-27 DeepSeek V4 pass).
- IMAP AUTHENTICATE PLAIN waits for the server's continuation before
  sending credentials, zeroizes temporary copies, and does not send the
  password if the mechanism is refused (2026-12-27 DeepSeek V4 pass).
- IMAP UID range encoding only combines strictly adjacent UIDs and
  preserves the `u32::MAX` case (2026-12-27 DeepSeek V4 pass).
- Hidden HTML text preserves the local CSS cascade for `display:none`,
  `visibility`, and the `hidden` attribute; `display:none` remains
  stronger than a descendant's `visibility:visible`
  (2026-12-27 DeepSeek V4 pass).
- Nested IMAP folder placement cannot form cycles because a parent must
  be a strict prefix with a valid delimiter (2026-12-27 DeepSeek V4
  pass).
- The `mailto:` parser bounds URL, recipient, subject and body input,
  keeps `+` literal, rejects invalid UTF-8, strips controls, and
  validates every recipient through the composer parser
  (2026-12-27 DeepSeek V4 pass).
- The command palette restores the previous first responder before
  sending a menu action, and its ranking keeps equivalent entries stable
  (2026-12-27 DeepSeek V4 pass).
- The generated macOS project, FFI framework, notices bundling and Debug
  app build all succeeded from a clean private checkout configuration
  (2026-12-27 DeepSeek V4 pass).
- The UI-smell scan's two regex hints were false positives in context:
  the command palette's symbol-key map and required sign-in disclosure
  copy (2026-12-27 DeepSeek V4 pass).
- Out Box actions that silently do nothing while archive writes are
  unavailable are specified by spec/08 (`Actions`); this pass does not
  treat them as defects without an owner or spec decision
  (2026-12-27 deepseek-1 pass).
- Graph search-folder detection, refused-message retry and the Graph
  scoped-send paths have focused tests for the main one-message and
  one-folder failures (2026-12-27 deepseek-1 pass).
- Default-browser Microsoft sign-in only takes link mode when the
  callback handler resolves to this app bundle; PKCE, state matching,
  duplicate-callback rejection and custom-scheme checks remain in place
  (2026-12-27 deepseek-1 pass).
- Hidden HTML text is intentionally kept in list snippets and Search
  while excluded from the plain reader rendition, and current tests pin
  that distinction (2026-12-27 deepseek-1 pass).
- The row-by-row list update, settled hidden rows and next-message reader
  preparation have focused tests for ordering, selection, anchor
  restoration, cancellation and lease release; no new correctness bug was
  found there (2026-12-27 deepseek-1 pass).
- The new-mail notifier does not hold a stale bridge after restore:
  `CoreSession.bridge()` returns the same `CoreBridge`, the subscription
  remains on the same engine, and `retireContent` or a new install calls
  `reconcileNewMailNotifications` (2026-12-27 deepseek-2 pass).
- Automatic read marking for Graph is current behavior; manual IMAP
  flags must not silently change the reader's auto-mark policy
  (2026-12-27 deepseek-2 pass).
- The new-mail notifier already suppresses a banner when the active app
  is showing that account's Inbox; PR #865 closes the remaining race
  where an Inbox appears while preview or account reads are in flight
  (2026-12-27 deepseek-2 pass).
- Microsoft 365 sign-in (`connect_graph`) holds the sign-in and
  lifecycle locks, compares the callback's state in constant time,
  requires both write scopes and the profile's object id, and puts the
  previous refresh token back when its write fails
  (`crates/sb-engine/src/graph.rs:151`).
- A Microsoft 365 folder's delta link advances only after its page's
  messages are committed; a 410 restarts a folder once per sync; a
  removed id is only forgotten from `graph_unfetched`, never deleted
  (`graph.rs`, `folder`). Filing reads the live location before each
  write and parks an intent whose message moved elsewhere
  (`graph/filing.rs:63`). A send commits its request boundary before
  the POST, and every answer but 202 becomes a failure the Out Box
  shows or "outcome unknown", never a retry (`graph/send.rs:172`).
- The command palette validates its commands as the menu does, leaves
  out Undo, Redo, Quit and the text commands, and gives the window back
  its focus (`CommandPalette.swift`).
- A mailbox window shows no account marker, Source mode centres the
  reader's measure, and the import sheet closes on Escape (seen live on
  `fdcbd569`, 2026-12-27 GLM 5.4 pass).

- Attachment leases live in unguessable lease directories, are
  quarantined before being returned, are revoked independently of the
  asynchronous open's lifecycle and are swept on close; generated lease
  filenames are a presentation problem, not a path traversal opening
  (2026-12-27 SWE-1 pass).
- Gmail Archive treats All Mail as archival only when Gmail's extension
  and MOVE are both advertised, so a generic IMAP server is not misfilled
  (2026-12-27 SWE-1 pass).

## Notes for agents working on this Mac

- On 2026-12-27 a heavily shared full gate repeatedly failed
  `appearance::tests::malformed_stored_data_is_corrupt` with SQLite
  "database is locked" in `sb-test-support/src/sqlite.rs:40`, including
  an isolated serial rerun. The companion
  `engine::tests::a_finished_open_dropped_unpolled_closes_its_store`
  passed in isolation. Distinguish this shared-host lock failure from
  a product regression, and do not weaken the test's busy handling to
  hide it.

- The deepseek-2 baseline on `fdcbd569` passed formatting, clippy and
  640 workspace tests, then failed
  `received_tests::repair::real_worker_repairs_activates_and_populates_one_hundred_thousand_shared_messages`
  after about 23 minutes under a load average near 30. A later full gate
  also stalled in that test while three other gates ran. Treat it as a
  shared-host load failure unless it fails when run alone on an idle
  machine; hosted CI remains the authority.

- `cargo` is not on PATH: put rustup's proxies first,
  `PATH=$CARGO_HOME/bin:$PATH` with the real `CARGO_HOME` below. They
  pick the stable pin from `rust-toolchain.toml` and the nightly one
  under `rustup run`. With a toolchain's own `bin` first instead
  (`/Users/lkm/.rustup/toolchains/1.99.0-aarch64-apple-darwin/bin`), the
  nightly cargo that check-layers starts finds the stable `rustdoc`.
- `cargo xtask ffi` fails unless `CARGO_HOME` is the real registry path
  (`/Volumes/lexar-2tb-2026/KioxiaData/Rust/cargo`): `~/.cargo` is a
  symlink, and `askama`'s absolute template includes break through it.
- `check-layers` and the `xtask --test check_layers` tests need the
  nightly `rustdoc`: with rustup's proxies first on PATH (above) they
  find it; with the stable `rustdoc` first they fail with "the option
  `document-hidden-items` is only accepted on the nightly compiler".
  Wipe `target/check-layers` between toolchains.
- `xcodebuild test -project apps/macos/Sweetbriar.xcodeproj
  -scheme Sweetbriar -destination 'platform=macOS,arch=arm64'
  -only-testing:SweetbriarTests CODE_SIGN_IDENTITY=-` runs the app-hosted
  bundle in about 90 s. Swift Testing names need their parentheses in
  `-only-testing` (`…/theTest()`), and file-scope tests have no suite
  name to filter by.
- `scripts/build.sh --debug` stages `dist/Sweetbriar.app` and opens
  `dist/` in the Finder; the XcodeGen step can rewrite
  `apps/macos/Sweetbriar/Info.plist`, so restore it if it is dirty.
- Paseo worktrees are not always exclusive: check `git reflog` and
  `git status`, and use a private worktree for multi-branch work. Give
  each checkout its own Rust target directory. Concurrent builds in
  one target directory reused an xtask binary rooted in a different
  checkout and left a Rustdoc dependency unresolved.
- Other agents' apps share the screen. App-hosted tests that need the
  foreground fail spuriously while another app holds it, and
  `desktop` clicks into an occluded window need `--foreground` or a
  window-relative position; never click into another agent's window.
- With several Sweetbriar instances on one screen, the accessibility
  trees cross: `desktop see` and System Events can return another
  instance's window for the same bundle id, and an element click then
  lands in that window. Drive one instance by CGEvent coordinates on
  your own window, or check the frontmost pid before every action.
  Two instances can also open at exactly the same frame (the first-run
  default), so a screenshot may show the other one; check
  `desktop window list --pid <pid>` first. `desktop type` doesn't reach
  the toolbar search field.
- A click that needs no focus: take `snapshot_id` from `desktop see --app
  PID:<pid> --json`, then `desktop click --window-id <id> --at x,y
  --snapshot <snapshot_id>` with window coordinates. Take a new snapshot
  for each click. Keep an import walkthrough's data root on the internal
  disk; on the Lexar the import waits minutes for disk syncs.
- Keep review worktrees, cargo targets and DerivedData on the Lexar:
  `mktemp -d /Volumes/lexar-2tb-2026/Scratch/worktrees/review.XXXXXXXX`,
  then `CARGO_TARGET_DIR` and `-derivedDataPath` under it. A Swift-only
  checkout can copy
  `apps/macos/SweetbriarCore/SweetbriarCoreFFI.xcframework` from an
  existing build instead of running `cargo xtask ffi`.
- A newly signed test app on removable storage can wait inside
  `dyld` before it connects to the runner. On 2026-12-27 the full
  app-hosted suite ran from a disposable internal-disk copy. Keep
  `Sweetbriar.app` and `SweetbriarBridge.framework` together under
  `Products/Debug` beside a copy of the matching `.xctestrun` in
  `Products`. Use `xcodebuild test-without-building -xctestrun` with
  `-only-testing:SweetbriarTests`. Give the test app focus from launch.
  Match its exact bundle path and PID. System Events can resolve a
  process reference by name to another running copy. Remove the
  internal copy when the test exits.
- SwiftUI builds no accessibility children for a hosting view without an
  assistive client, so app-hosted tests can't find SwiftUI controls by
  identifier; measure layout with `sizeThatFits` instead.
- The generated `apps/macos/Sweetbriar.xcodeproj` lists the Swift files
  as they were when XcodeGen last ran: after adding or removing a file
  (or stashing one away), run
  `xcodegen generate --spec apps/macos/project.yml` again, or the build
  fails with "Build input file cannot be found".
- The automated PR review (`.github/workflows/zai-code-review.yml`, the
  "GLM 5.3 PR Review" check) has ended in `startup_failure` on every run
  since 2026-12-01 21:34 UTC ("This run likely failed because of a
  workflow file issue"), so pull requests get no review comments. The
  workflow file didn't change between the last success and the first
  failure, the pinned `L-K-M/zai-code-review` commit exists and that
  repository is public; agents' tokens can't read the repository's
  Actions policy (HTTP 403), so the owner should check the allowed
  actions in the repository's Actions settings. Until then, review a
  branch with helper models and say so in the PR.
- The deepseek-3 private Debug walkthrough imported ten messages from
  `fixtures/fidelity` in Dark Mode, opened the reader and Proton
  sign-in sheet, and observed the selected-row contrast defect fixed by
  PR #809. Its first launch stayed on "Opening the archive..." for about
  90 seconds with no blocked application thread; reproduce before
  filing a performance issue. Light Mode, VoiceOver, keyboard-only
  navigation, Settings, Activity, Out Box/Drafts and a real local
  compose draft still need rendered qualification.
- The stash is one for every checkout of this repository, the other
  agents' included: a `git stash` here can take another agent's work
  off their tree. Set work aside with `git diff > file.patch` or a
  temporary commit.
- A background Sweetbriar takes key events posted to its pid
  (`CGEvent.postToPid`): launched from
  `DerivedData/Build/Products/Debug/Sweetbriar.app/Contents/MacOS/Sweetbriar`
  with `-dataRoot`, `-cacheRoot` and `-ApplePersistenceIgnoreState YES`,
  it answered ⌘1–⌘4, ⇧⌘I, ⌥⌘U, ⌥⌘F, Escape and the arrows in one launch
  of two without the desktop lease; in the other no posted key reached
  it, cause not found. A click posted the same way is spent as a first
  mouse and reaches nothing. `screencapture -x -l <window id>` captures one
  window whatever covers it; list ids with
  `CGWindowListCopyWindowInfo` by pid. Seed mail before launching with
  `sb-cli --data-root <dir> import --variant mboxrd <file>`.
- A helper review that cannot touch the checkout: save `git show
  <commit>` and copies of the changed files into a work directory,
  and tell the model to read only those. DeepSeek V4 Pro through Pi
  (`venice/deepseek-v4-pro-0813`) reviewed three pull requests that
  way in a few minutes each on 2026-12-27, with findings worth a
  commit each.
