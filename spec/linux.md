# Linux desktop

The GNOME client is a separate target alongside the macOS pilot. It uses
GTK 4 and libadwaita through system PyGObject and the workspace's pinned
UniFFI Python generator. Apply spec/07's shell boundary to Python too.
Only the core opens the archive, interprets mail or contacts providers.
Use platform XDG roots, desktop file choosers and Secret Service on Linux.
Never fall back to a file for credentials. Show only safe reading content,
never load remote content implicitly and retain the core's send fences.

Package the same client for Debian, Fedora and Flatpak. Verify first use,
import, reading and search with synthetic mail in an isolated session.
Check keyboard navigation, narrow windows, light and dark appearance,
reopening the archive, missing keyring, and sandbox access separately.
Port qualifications are separate from the macOS pilot.

## Delivery and acceptance

The port exceeds 4,000 changed lines. Split it at the plan's 1,450-line
review limit. The shell and platform services (about 1,200) cover the
binary Secret Service round trip and synthetic mail smoke test. Archive
management and distribution (about 1,000) need backup and restore, index
controls and installed package checks on both architectures. Account setup
and isolated web views (about 1,300) need failed setup and synthetic
provider checks. Composition (about 1,100) needs draft round trips and
send safeguards. Record untested paths separately.

The desktop integration pass (about 1,100 lines) covers the remaining
reader actions, detached windows, keyboard navigation, multiple selection,
settings import and installed package checks. Exercise Trash and Undo,
a reply from imported mail, opening a separate reader and restoring an
isolated backup. Check the packaged launcher and desktop URI handling.

The final desktop step (about 1,000 lines) adds the unified inbox's
account columns, local text sizing, the saved reading preference,
outgoing mail alerts, the read-only banner and the send countdown.
Confirm that typing a new query immediately disables saving the previous
one. Exercise the envelope, its return to the editor, column layout,
message text scaling and the pending delivery rules with synthetic data.
Use GTK transitions, sound and accessibility settings. Keep the core's
hold deadline authoritative. No animation can start a send or extend
the time to undo it.
