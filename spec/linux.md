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

The estimated port exceeds 3,000 changed lines. Split it at the plan's
1,450-line review limit into the desktop shell and platform services
(about 1,200), account and composition workflows (about 1,400), and
archive management and distribution (about 1,000). The first step covers
the binary Secret Service round trip and synthetic mail smoke test. The
second needs local draft round trips, failed setup and synthetic provider
checks. The third needs backup and restore, index controls and installed
package checks on both architectures. Record untested paths separately.
