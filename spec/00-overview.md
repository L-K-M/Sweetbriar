# 00 — Overview

## The pilot

The first version Sweetbriar builds toward is a **pilot for one user**,
the owner, on macOS. It must be good enough to replace the owner's daily
mail client for Proton Mail.

**In the pilot:**
- **macOS app** (macOS 26+, Apple silicon): an AppKit shell with SwiftUI
  islands.
- **Local archive:** import Apple Mail `.mbox` exports and EML files into
  immutable storage, with a reconciliation report.
- **Proton Mail through Sweetbriar's own Proton API client** (owner
  decision, 2026-11-15; 04-sync-proton): read, search, compose, send,
  flag and file, with no Proton Bridge. Proton offers no programme for
  third-party clients, so this access is best effort: Sweetbriar
  identifies itself honestly, paces its traffic like a standard client,
  and shows any refusal (research/proton-api).
- **Microsoft 365 work or school accounts** via [Graph](04-sync-graph.md)
  with OAuth, sync, local search, flags, filing and sending.
- **Generic IMAP accounts** (owner decision, 2026-12-04;
  04-sync-imap): read, search, flag and file over IMAP with the
  `generic_imap` policy, Dovecot included. IMAP is receive-only:
  no SMTP submission is in this revision.
- **Search:** exact local full-text search (FTS5) with field queries and
  visible coverage.
- **Reader:** sanitized sender layout for HTML and literal plain text.
  The Reading view arrives later, category by category, as a fidelity
  corpus proves it (research D16).
- **Composer:** plain text (sent as flowed text) or Markdown (sent as
  `multipart/alternative`).
- **Classic workflows:** recoverable drafts and an inspectable Out Box;
  saved views; keyboard filing with undo; private notes and tags (D14).
- **Account colors:** the compose identity strip and account markers
  (D31).
- **Durability:**
  - originals are immutable;
  - SQLite is the only authority for mutable state;
  - backups are coordinated generations, and restores are quarantined.
- **Account health surface:** sync state, paused accounts, parked
  intents.

**Not in the pilot:**
- Linux UI: the Rust core builds and passes its tests on Linux from day
  one, but the GTK app comes later.
- Gmail and JMAP backends, and OAuth outside Microsoft 365.
- Rules beyond manual filing; server-rule editing.
- Semantic search and AI.
- A background agent: Sweetbriar syncs while it runs.
- Calendars and contacts sync. Address completion comes from local
  history, and optionally from macOS Contacts.
- Distribution to other users: signing for others, notarization and
  Sparkle updates come before any second user.

## Principles

These rule every decision the spec leaves open.

1. **Never lose what the user acquired or wrote.** Once "Saved" shows,
   it survives crashes and power loss. Archived mail is never deleted or
   overwritten except by an undoable action or a purge or retention
   policy the user chose. A restore never sends, moves or deletes
   anything by itself.
2. **Uncertainty stays visible.** An unknown send outcome, an ambiguous
   match or incomplete coverage is shown, never guessed away.
3. **The core owns meaning; shells own presentation.** Rust holds state,
   rules and durability. Swift and GTK hold windows, editing and
   accessibility.
4. **Strict layering.** Each layer talks only to the one directly below
   it, enforced by a check in CI.
5. **Measure, don't assume.** Performance budgets are tested on the
   owner's Mac. Engine and design choices have registered switch
   criteria.
6. **Small, testable steps.** Every change lands as a reviewed PR with
   acceptance checks.

## Glossary

| Term | Meaning |
|---|---|
| **Account** | A configured mail source in Sweetbriar (the local archive, a Proton account, a generic IMAP account, a Microsoft 365 account). It has a stable UUID that never depends on credentials or remote ids |
| **Identity** | An address the user can send as, belonging to an account (the primary address, aliases) |
| **Acquisition** | Immutable bytes of one message as acquired from one source, stored once per content hash, with provenance |
| **Occurrence** | One remote copy of a message: (account, mailbox, UIDVALIDITY, UID) for IMAP, or (account, label, message id) for Proton. It carries its own flags. The same message in two labels is two occurrences |
| **Logical message** | Sweetbriar's grouping of occurrences known to be the same provider message. It never merges on Message-ID alone |
| **Membership** | An occurrence's presence in a mailbox (folder or label) |
| **Intent** | A durable record of a remote effect the user requested (flag, move, trash, add label), written in the same transaction as the local effect. Sends are tracked as send attempts instead |
| **Send attempt** | A frozen record of one submission: bytes, envelope, identity, per-recipient results |
| **Generation** | A version counter used to invalidate stale query windows, credentials or backups |
| **Coverage** | Which parts of an account are locally available (headers, bodies, attachments, index) |
| **Breaker** | The safety stop that pauses unexplained mass disappearance |
| **Bridge** | Proton Mail Bridge, Proton's local IMAP/SMTP gateway. Sweetbriar no longer uses it (2026-11-15) |
| **Proton API** | Proton's HTTPS API, which Sweetbriar's `sb-proton` crate speaks directly |
