# Sweetbriar for GNOME

The Linux client uses GTK 4, libadwaita 1.6 or newer and Python 3 with
PyGObject. It uses the same Rust services as the Mac app. Build with the
pinned Rust toolchain, a C compiler and Git. On Debian 13 install
`build-essential git python3-gi gir1.2-adw-1 libsecret-1-0 librsvg2-common
adwaita-icon-theme`. On Fedora install `gcc git python3-gobject libadwaita
libsecret librsvg2 adwaita-icon-theme`.

From the repository root on Linux run

```sh
linux/build.sh
python3 -Es dist/gnome/main.py
```

The local archive lives in `$XDG_DATA_HOME/sweetbriar` (normally
`~/.local/share/sweetbriar`). Account credentials require a Secret Service
provider such as GNOME Keyring. Without it local archives still work.
Never copy the live store between machines or run two clients against it.

## Checks

Run the synthetic import, read and search test with an isolated session
bus and X display. The script sets temporary XDG data and cache roots
for the archive. Install dbus, Xvfb and xauth first.

```sh
GDK_BACKEND=x11 GTK_A11Y=none GSK_RENDERER=cairo dbus-run-session -- xvfb-run -a timeout 45 python3 -Es dist/gnome/smoke.py
```

For the binary credential test use a disposable Linux user, private D-Bus
session and an unlocked test keyring. Run
`cargo test -p sb-platform linux_secret_round_trip -- --ignored` there.

Manually check Ctrl+I to import, F9 to toggle folders, Ctrl+F to find
mail, Esc to leave search, saved searches, paging, stars and read state,
notes and tags, moving to Trash and Undo, and saving attachments. Resize
through 990 and 730 logical pixels, then reopen the archive. Check a
locked keyring separately. Use synthetic mail for screenshots.

See [Linux packages and updates](packaging/README.md) for Debian, Fedora
and Flatpak builds. Use Preferences to set the mark-read delay, notification
previews and Undo Send duration. Check Activity for pending changes, recovery
and search indexing. Backups can write to a folder you choose. Keep a separate
copy of your archive before testing restore.
