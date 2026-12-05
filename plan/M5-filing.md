# M5 — Filing

**Revised 2026-11-18 (owner decision, 2026-11-15):** filing acts
through Sweetbriar's own Proton API client: a move labels the message
with its destination folder and unlabels its previous one if it had one, and labels are added and removed with
`label` and `unlabel` (spec/04-sync-proton "Intents and the mutation
matrix"). No M5 step had merged before this revision.

**Revised 2026-12-04 (owner decision):** the generic IMAP policy's
filing (`UID MOVE`, copy-and-delete with UIDPLUS, Dovecot) is
un-deferred as M5.3, with its flags in M3.3.

**Outcome:** archive, move to folder, move to Trash and add label, with
undo for moves (adding and removing a label have none in the pilot;
07). Every action is checked against the Proton mutation matrix and
verified before it completes.

### M5.1 Proton mutation matrix — L, linux

- **Goal:** `move_messages`, `delete_to_trash`, `add_label` and
  `remove_label` under the `proton_api` policy. Local tags (`add_tag`)
  never touch the server.
- **Spec:** 04-sync-proton (Intents and the mutation matrix), 04-sync-imap
  (Intents: execution, Undo), 07 (Messages commands).
- **Depends on:** M4 complete and M2.17 (the `go-proton-api` lane).
- **Deliverables:**
  - a spec commit first: 07 gains `remove_label(selection,
    label_mailbox)`, which the 04-sync-proton matrix allows, and its
    note on `add_label` drops the EXPUNGE reason (label undo stays out
    of the pilot); and 04-sync-proton's move row gains the `unlabel`
    of the previous folder when the confirming read still shows it,
    always after the `label`, so a crash between them leaves the
    message in two folders for a while, never in none;
  - policy checks: the matrix's allowed destinations (Inbox, Archive,
    Spam, Trash or a folder) and source ≠ destination; a move acts on
    the message whichever view it was chosen in (Starred, All Mail or a
    label), since Proton keeps one location; any action in Scheduled is
    refused with an explanation;
  - pre-acquisition: the body is published before any move;
  - execution as `label` to the destination folder, then `unlabel` of
    the message's previous folder only when a metadata read shows both
    (the server may not drop it; Bridge unlabels the old one
    explicitly, research/proton-api/mail-sync.md); until it lands,
    reads may show both folders. `done` needs a final read showing the
    destination as the message's only folder; a read showing the
    message in a third folder, or the destination gone, ends the
    intent with the "moved elsewhere since" outcome rather than acting
    on it. User labels aren't part of the move: other intents and
    other clients may change them meanwhile. A message without a folder
    (only labels) needs the `label` alone;
  - `add_label` and `remove_label` with a user label;
  - `delete_to_trash` as a move to Trash under every move rule;
  - undo intents with the "moved elsewhere since" refusal;
  - the breaker's Explained class covers this client's moves (M3.1);
  - the mutation-matrix suite added to the `go-proton-api` lane
    (M2.17).
- **Acceptance:**
  - no test sends a permanent delete or empties a folder: the fake
    server refuses those calls and the suite asserts none was
    attempted;
  - a move from Starred, All Mail or a label view moves the message's
    folder: the source folder no longer holds it, and its user labels
    stay;
  - an action in Scheduled is refused, and same-folder filing is
    refused with an explanation and sends nothing;
  - `add_label` and `remove_label` return no undo token;
  - in the local archive, `delete_to_trash` moves to a local Trash
    mailbox, sends nothing and deletes nothing;
  - a move without an acquired body fetches it first;
  - a destination the metadata doesn't confirm leaves the intent
    pending for reconciliation rather than marking it done;
  - a drop after the fake applied a move's `label` but not its
    `unlabel` reconciles through the same read: it issues only the
    `unlabel`, and a drop after both issues nothing more (mutation
    counter);
  - crash cuts across move steps never lose or duplicate a message
    (fake server state check);
  - the `go-proton-api` lane passes the matrix.
- **Split (2026-11-21):** M5.1 follows its spec commit (02's
  `remove_label` op and a Proton move's recorded source folder,
  04-sync-proton's move row and undo, 07's `remove_label`) and lands as
  three PRs, estimated from M3.1 and M3.2 at about 3,400 lines in all:
  - M5.1a (~1,300): the migration adding `remove_label`;
    `move_messages`, `delete_to_trash`, `add_label` and `remove_label`
    in the store and engine, with the policy checks, the local effect
    and intent in one transaction for Proton and the local commands for
    the local archive; undo tokens for moves, none for labels, and
    undo's "Moved elsewhere since" refusal; tested on the store and the
    fake without execution. Written, it came to about 2,650 lines, so
    it lands as three stacked PRs (2026-11-21):
    - M5.1a1 (~400): migration 35 and the `remove_label` kind and
      effect through the reader, service, FFI and bridge;
    - M5.1a2 (~1,100): the four commands' policy checks and plans in
      the store: a Proton account's intents with their local effect,
      the local archive's moves and its Trash;
    - M5.1a3 (~1,200): the engine commands with their undo tokens,
      undo of a move ("Moved elsewhere since") and of the local
      archive's moves, and the revert of a cancelled filing intent's
      local effect;
  - M5.1b (~1,300): execution on the Proton account worker: body
    pre-acquisition, `label` then `unlabel` of the previous folder, the
    confirming read, reconcile after a drop re-issuing a missing label,
    the quarantine of a third folder or of neither, the crash cuts and
    the fake's refusal of permanent
    deletes and emptying, asserted as never attempted;
  - M5.1c (~800): the commands through the service and FFI with the
    regenerated bindings, and the mutation-matrix suite on the
    `go-proton-api` lane, using the events support from M3.2d.

### M5.2 Filing in the app — M, macos-ci + owner

- **Goal:** archive, delete (to Trash), move, and add and remove labels
  in the UI,
  with type-to-file and an undo toast.
- **Spec:** 08 (Message list keyboard; Keyboard filing).
- **Depends on:** M5.1.
- **Deliverables:**
  - toolbar and menu commands;
  - drag to sidebar mailboxes;
  - the filing palette (`⇧⌘M`, Move to…) ranked by recent use;
  - the undo toast (10 s);
  - an explanation for actions the policy refuses;
  - no undo offered after adding or removing a label.
- **Acceptance:**
  - XCUITests: archive, then undo, restores the message; the palette
    moves the selection; a refused action shows its explanation;
  - **owner** (agent-run): filing works with the keyboard alone.
- **Split (2026-11-22):** estimated from M3.2b and M3.2c at about
  3,400 lines (tests included), so M5.2 follows its spec commit
  (02's `filing.recent_mailboxes`, 08 Keyboard filing) and lands as
  three stacked PRs:
  - M5.2a (~1,100): the setting, refusals naming their mailbox, and
    the bridge's filing model: the captured selection, one call per
    account, the toast with its tokens, and the palette's ranking;
  - M5.2b (~1,300): the menu and toolbar commands, the palette, the
    toast and the explanation, with the XCUITest;
  - M5.2c (~1,000): drag to the sidebar, the list's context menu and
    the arrow keys after filing.

### M5.3 Generic IMAP filing — L, linux

- **Goal:** archive, move to folder and move to Trash on a generic IMAP
  account, with undo, through durable intents executed on its worker.
- **Spec:** 04-sync-imap (Intents and the mutation matrix: Generic IMAP
  policy, execution, Undo), 02 (`intents`), 07 (Messages commands).
- **Depends on:** M2.5, M2.6 and M3.3.
- **Deliverables:**
  - policy checks for a `generic_imap` account: source and destination
    are selectable folders, source ≠ destination, a virtual mailbox
    (`\All`, `\Flagged`) resolves to a real folder occurrence or the
    action is refused with an explanation, and `delete_to_trash` runs
    as a move to the account's Trash role (refused when the server
    names none);
  - `add_label` as `UID COPY` to the destination mailbox, which adds
    membership and keeps the source; no `remove_label`, which would
    need an EXPUNGE;
  - pre-acquisition: the body is published before any move (M2.6);
  - execution: the live target check, `UID MOVE` when the server
    advertises `MOVE`, otherwise `UID COPY` (checking `COPYUID`), `UID
    STORE +FLAGS.SILENT (\Deleted)` and `UID EXPUNGE <uid>` (UIDPLUS
    required; without it no automatic expunge), never a bare `EXPUNGE`
    and never `CLOSE`;
  - `done` rules: a copy needs `COPYUID` with the destination's
    UIDVALIDITY and a `UID FETCH <uid> (UID)` that finds it; a move
    also needs the source UID gone;
  - reconcile before retry: each phase (copied, flagged, expunged) in
    `intents.evidence_json`, resumed from the last proven phase under
    the live target check;
  - undo as the inverse intent, refused with "Moved elsewhere since"
    when another client moved the message;
  - the breaker's Explained class covers this client's moves (M2.5).
- **Acceptance:**
  - the fake server and the Dovecot suite show one `UID MOVE` per
    action when `MOVE` is advertised, and the copy-and-delete phases
    when it isn't, with no bare `EXPUNGE` in any trace;
  - a drop after the copy but before the expunge resumes from the
    recorded phase and never copies twice (mutation counter);
  - a move whose destination the server does not confirm stays pending
    for reconciliation rather than `done`;
  - a message without an acquired body is fetched before it moves;
  - a virtual-mailbox source resolves to its folder occurrence, and an
    unresolvable one is refused with an explanation and sends nothing;
  - same-folder filing is refused with an explanation and sends
    nothing;
  - crash cuts across the phases never lose or duplicate a message
    (fake server state check).

### M5.Q Qualification

Agent-run on the owner's Mac (plan/README.md), recorded in
`plan/qualification/M5.md`, **using expendable test messages only**,
which the owner names; the agent asks before each effect:
1. Each allowed source/destination pair results in the expected state
   in Proton's web app.
2. Adding and removing a label keeps the folder.
3. Trash, then undo, restores the message.
4. A move from Starred resolves correctly.
5. A lost-completion case (fixture) reconciles without duplicating.
6. Same-folder filing is a no-op.
