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
