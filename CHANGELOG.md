# Changelog

## Unreleased

## 0.1.1 - 2026-12-28

0.1.0 was tagged but never published, because its release check failed.
This version includes its changes.

### Added

- **Send-off:** while Undo Send waits, your message is an envelope in
  the colors of the sending account. Undo Send, Escape or ⌘Z opens it
  again.
- **Separate Accounts** (⌥⌘S, or a pinch over the list) shows two to
  four accounts of the Unified Inbox side by side.
- Archived, moved and deleted messages fly to their folder in the
  sidebar.
- **Get New Mail** (⇧⌘N) checks all accounts right away.
- **Next Message** (⌘↓) and **Previous Message** (⌘↑) also work while
  the keyboard is in the reader.
- You can save an attachment with **Save As…** in its context menu.
- Sweetbriar asks before it sends a message that mentions an attachment
  but has none. It knows phrases in English, German and French.
- You can delete drafts, and closing an empty new message no longer
  leaves one behind.
- IMAP mail can be marked as read and starred. The sidebar shows when an
  IMAP account can't sign in or reach its server.

### Fixed

- **Sending:** quitting or closing the window right after Send no longer
  loses the message. Undo Send keeps its full time when a large
  attachment takes long to prepare. The last edits from an external
  editor are included.
- **IMAP:** after a crash or a lost connection, Sweetbriar checks on the
  server whether an interrupted change went through before it repeats
  it. On servers without a move command, a message is deleted from its
  old folder only once its copy is confirmed.
- **Microsoft 365:** one unusable message or folder no longer stops the
  account. Large messages arrive over slow connections. Messages removed
  on the server leave their folder.
- **Reading:** a message no longer stays blank after its web process
  ends. A note you are still typing is saved when the window closes.
- Many smaller fixes in search, settings, notifications and VoiceOver.

## 0.1.0 - 2026-12-27

- macOS bundle identifiers moved from `com.sweetbriar.*` to the `ch.lkmc`
  namespace: the app is now `ch.lkmc.Sweetbriar` (command namespace,
  signpost subsystem and the macOS verifier xattr follow). The new id is
  a new app identity to macOS — TCC grants and app-group state do not
  carry over.
- `scripts/build.sh` builds the macOS app into `dist/`; `--install` also
  replaces `/Applications/Sweetbriar.app`, quitting and reopening a
  running copy. Earlier history lives in the commit log.
