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

## Using the desktop

- Use Ctrl+K to search mailboxes and commands, Ctrl+? to see shortcuts,
  Ctrl+O for a separate reader and Ctrl+Shift+M to file messages.
- Use the mailbox menu to select several messages. Drag a selection to
  a folder or label, or use the filing command. The local archive
  supports Trash and Undo. The core only changes read and star flags on
  Proton and IMAP accounts.
- Add accounts from the main menu. Import Account Settings accepts a
  Thunderbird prefs.js or a MailMaven accounts plist you select. Review
  each server before entering credentials. Linux cannot query Apple Mail
  through macOS Automation.
- Install WebKitGTK 6 for Proton human verification and Sender Layout
  (`gir1.2-webkit-6.0` on Debian or `webkitgtk6.0` on Fedora). The
  reader starts with plain text. The message menu also offers Reading
  View, message source and a way to save the original.
- Ctrl+N creates a local draft. Ctrl+D opens drafts. Choose a sending
  identity for Proton or Microsoft 365. Review every recipient, including
  any Cc or Bcc supplied by a mail link. The Out Box lists pending sends,
  delivery issues and history. Keep the app running for scheduled mail.
- In Markdown mode use Ctrl+B for bold, Ctrl+I for italic, Ctrl+K for
  links and Ctrl+Shift+V to convert a rich clipboard selection to Markdown.
  Insert Image or paste an image to add an inline attachment. Pasted images
  are encoded as PNG. To work in another app, choose Edit in External
  Editor, save the document, then select Done in Sweetbriar. The editor
  receives a temporary cleartext copy of the body. Use an editor you trust.

## Reading and sending

- Use Ctrl+Alt+S or pinch out on the unified inbox to separate two to
  four accounts. Use Left and Right to switch columns. Pinch in to join
  them again. Right-click a row or press Shift+F10 for filing actions.
- Use Ctrl++ and Ctrl+− to change the reading size, or Ctrl+0 to reset
  it. In the message menu, choose Always Use Reading View for Sender to
  remember a sender. Plain Text switches back for this message.
- Check Search Coverage in the mailbox menu. Use Preferences to edit
  saved searches, set your sender highlight or choose the default mail
  application. If your desktop manages default apps, choose Sweetbriar
  under Default Apps in GNOME Settings.
- Save a draft with Ctrl+S. Ctrl+Enter starts the same checks as Send.
  While Undo Send is available, hold Space to inspect the message.
  Press Esc or Ctrl+Z, pull the envelope down or choose Undo Send to
  return to editing if the core can still cancel the send.
- Quit When Sent waits for immediate outgoing mail. For scheduled mail
  leave Sweetbriar running. A reminder or missed send opens the Out Box
  when you click the notification. The notifications omit the subject.
- The send countdown uses GTK animation settings and the system sound
  setting. Sound needs GSound (gir1.2-gsound-1.0 or gsound) and audio access. The default
  Flatpak grants no audio server access. The [recordings](../media-sources/send-off/README.md)
  have a CC0 licence.

## Qualification limits

This is a pilot. The isolated session test uses generated mail. It checks
import, search, reader windows, drafts and attachments, filing and Undo,
account input checks, backup and restore. It does not qualify real provider
sign-in, CAPTCHA, live delivery, notifications, assistive technology or
large-archive latency. Use test accounts for those checks. Do not run
smoke.py in the session of a running Sweetbriar instance.
