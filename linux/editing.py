"""Keyboard editing, local address completion and Markdown clipboard import."""

import os
from pathlib import Path
import re
import stat
import time
import uuid

from gi.repository import Adw, Gio, GLib, Gtk

import sb_ffi as sb
import edit_files
from ui import button, choose, confirm, icon


def recipients(composer, form, entry):
    choices = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
    form.append(choices)

    pending = None

    def clear():
        nonlocal pending
        if pending:
            pending.cancel()
            pending = None
        while child := choices.get_first_child():
            choices.remove(child)

    def changed(field):
        nonlocal pending
        clear()
        text = field.get_text()
        previous, separator, prefix = text.rpartition(",")
        if len(prefix.strip()) < 2 or composer.loading_ui or composer.locked:
            return

        pending = token = sb.CancelToken()

        def matching(items):
            if pending is not token or field.get_text() != text or composer.finished or composer.locked:
                return
            clear()
            for item in items:

                def insert(address=item.address):
                    if composer.finished or composer.locked or field.get_text() != text:
                        return
                    field.set_text((previous + ", " if separator else "") + address)
                    clear()
                    field.grab_focus()
                    field.set_position(-1)

                choice = button(f"{item.name} <{item.address}>" if item.name else item.address, insert)
                choice.add_css_class("flat")
                choices.append(choice)

        composer.shell.run(
            composer.shell.core.recipient_completions(token, prefix.strip(), 4),
            matching,
            lambda _: clear() if pending is token else None,
        )

    entry.connect("changed", changed)
    entry.connect("activate", lambda _: clear())


def enclose(buffer, marker, suffix=None):
    suffix = marker if suffix is None else suffix
    bounds = buffer.get_selection_bounds()
    start, end = bounds or (buffer.get_iter_at_mark(buffer.get_insert()),) * 2
    text = buffer.get_text(start, end, False)
    offset = start.get_offset()
    buffer.begin_user_action()
    buffer.insert(buffer.get_iter_at_offset(end.get_offset()), suffix)
    buffer.insert(buffer.get_iter_at_offset(offset), marker)
    offset += len(marker)
    buffer.select_range(buffer.get_iter_at_offset(offset + len(text)), buffer.get_iter_at_offset(offset))
    buffer.end_user_action()


def paste_markdown(composer):
    if composer.locked or composer.finished or not composer.body.get_editable():
        return
    clipboard = composer.body.get_clipboard()
    if not clipboard.get_formats().contain_mime_type("text/html"):
        version = composer.edit_version

        def ready(source, result):
            try:
                text = source.read_text_finish(result)
            except GLib.Error:
                composer._status("Could not read the clipboard.")
                return
            if (text and not composer.locked and not composer.finished and composer.body.get_editable()
                    and composer.edit_version == version):
                composer.buffer.begin_user_action()
                composer.buffer.delete_selection(True, True)
                composer.buffer.insert_at_cursor(text)
                composer.buffer.end_user_action()
        clipboard.read_text_async(None, ready)
        return
    version = composer.edit_version
    content = bytearray()

    def insert(paste):
        if composer.locked or composer.external or composer.finished or composer.edit_version != version:
            composer._status("The draft changed. Paste again.")
            return
        buffer = composer.buffer
        buffer.begin_user_action()
        buffer.delete_selection(True, True)
        buffer.insert_at_cursor(paste.markdown)
        buffer.end_user_action()
        if paste.losses:
            composer._status("Some formatting could not be pasted.")

    def chunk(stream, result):
        try:
            data = stream.read_bytes_finish(result).get_data()
        except GLib.Error:
            composer._status("Could not read the clipboard.")
            return
        if not data:
            html = content.decode(errors="replace")
            composer.shell.run(composer.shell.core.markdown_from_html(sb.CancelToken(), html), insert)
            return
        content.extend(data)
        if len(content) > 4 * 1024 * 1024:
            composer._status("Paste a smaller selection.")
            return
        stream.read_bytes_async(65536, GLib.PRIORITY_DEFAULT, None, chunk)

    def ready(source, result):
        try:
            stream, _ = source.read_finish(result)
            stream.read_bytes_async(65536, GLib.PRIORITY_DEFAULT, None, chunk)
        except GLib.Error:
            composer._status("Could not read the clipboard.")

    clipboard.read_async(["text/html"], GLib.PRIORITY_DEFAULT, None, ready)


def tools(composer):
    strip = Gtk.Box(spacing=4, css_classes=["toolbar"])
    shortcuts = Gtk.ShortcutController()
    composer.body.add_controller(shortcuts)

    def action(name, label, shortcut, callback):
        def activate(*_):
            if not strip.get_visible() or not composer.body.get_editable() or composer.locked:
                return False
            callback()
            return True

        strip.append(icon(name, label, callback))
        if shortcut:
            shortcuts.add_shortcut(
                Gtk.Shortcut.new(Gtk.ShortcutTrigger.parse_string(shortcut), Gtk.CallbackAction.new(activate))
            )

    def surround(marker, suffix=None):
        composer.body.grab_focus()
        enclose(composer.buffer, marker, suffix)

    action("format-text-bold-symbolic", "Bold", "<Control>b", lambda: surround("**"))
    action("format-text-italic-symbolic", "Italic", "<Control>i", lambda: surround("*"))
    action("insert-link-symbolic", "Link", "<Control>k", lambda: surround("[", "](https://)"))
    action("insert-image-symbolic", "Insert Image", None,
           lambda: choose(composer.window, "Insert Image", lambda path: composer._attach_path(path, inline=True)))
    action("edit-paste-symbolic", "Paste as Markdown", "<Control><Shift>v", lambda: paste_markdown(composer))
    composer.format.connect("notify::selected", lambda field, _: strip.set_visible(field.get_selected() == 1))
    strip.set_visible(composer.format.get_selected() == 1)
    return strip


def mentions_file(body, signature):
    if signature:
        body = body.replace(signature, "")
    lines = []
    for line in body.splitlines():
        if line == "-- " or line.startswith("-----"):
            break
        if not line.lstrip().startswith(">"):
            lines.append(line)
    return bool(re.search(
        r"\b(?:attached(?!\s+to\b)|(?:I|we)(?:\s+(?:have|am|are)|['’](?:ve|m|re))?\s+attach(?:ing)?"
        r"|(?:see|find|in)\s+(?:(?:the|my|our)\s+)?(?:attachment|enclosed)"
        r"|anbei|angehängt\w*|beigefügt\w*|(?:im|den)\s+Anhang|in\s+der\s+Anlage"
        r"|ci-joint\w*|en\s+pi[èe]ce\s+jointe)\b", "\n".join(lines), flags=re.I))


def ask_for_file(composer, proceed):
    dialog = Adw.AlertDialog(heading="Send Without an Attachment?",
                             body="Your message mentions a file, but no files are attached.")
    for key, label in (("cancel", "Cancel"), ("attach", "Attach…"), ("send", "Send Anyway")):
        dialog.add_response(key, label)
    dialog.set_close_response("cancel")
    dialog.set_default_response("attach")

    def answer(_, choice):
        if choice == "attach":
            composer._attach()
        elif choice == "send":
            composer.attachment_checked = True
            proceed()
    dialog.connect("response", answer)
    dialog.present(composer.window)


def replace_selection(buffer, text):
    buffer.begin_user_action()
    buffer.delete_selection(True, True)
    buffer.insert_at_cursor(text)
    buffer.end_user_action()


def insert_image(composer, attachment):
    cid = str(uuid.uuid4()) + "@sweetbriar.invalid"
    name = Path(attachment["filename"]).stem or "Image"
    name = re.sub(r"([^\w ])", r"\\\1", " ".join(name.splitlines()))
    reference = f"![{name}](cid:{cid})"
    attachment["content_id"] = cid
    composer.inline[cid] = attachment
    replace_selection(composer.buffer, reference)


def track_inline(composer):
    # Only undo/redo of an insertion also changes the attachment list.
    # Deleting a reference by hand leaves its attachment in place.
    composer.inline = {}

    def capture(buffer):
        composer.previous = composer._body_text()

    def reconcile(buffer):
        current = composer._body_text()
        for cid, original in composer.inline.items():
            if (cid in current) == (cid in composer.previous):
                continue
            composer.attachments = [a for a in composer.attachments if content_id(a) != cid]
            if cid in current:
                composer.attachments.append(original)
        composer._render_attachments()
        composer.previous = ""
    for action in ("undo", "redo"):
        composer.buffer.connect(action, capture)
        composer.buffer.connect_after(action, reconcile)


def content_id(attachment):
    if "reference" in attachment:
        return attachment["reference"].content_id
    return attachment.get("content_id")


class ExternalEdit:
    """Watch the private directory so that rename-on-save editors also work."""

    def __init__(self, composer):
        self.composer = composer
        self.timer = 0
        self.closing = False
        self.started = None
        suffix = ".md" if composer.format.get_selected() else ".txt"
        self.directory = edit_files.WorkingCopy(composer._body_text(), suffix)
        self.path = self.directory.path
        self.ended = False
        self.monitor = None
        try:
            folder = Gio.File.new_for_path(str(self.directory.folder))
            self.monitor = folder.monitor_directory(Gio.FileMonitorFlags.NONE, None)
            self.monitor.connect("changed", lambda *_: self.schedule())
            self.launcher = Gtk.FileLauncher(file=Gio.File.new_for_path(str(self.path)), writable=True)
        except Exception:
            self.ended = True
            if self.monitor:
                self.monitor.cancel()
            self.directory.cleanup()
            raise

    def launch(self):
        def launched(launcher, result):
            try:
                launcher.launch_finish(result)
            except GLib.Error as error:
                if self.ended:
                    return
                self.end()
                if not error.matches(Gtk.dialog_error_quark(), Gtk.DialogError.DISMISSED):
                    self.composer._status("Could not open an external editor.")
        self.launcher.launch(self.composer.window, None, launched)

    def schedule(self, finish=False, close=False):
        if self.ended:
            return
        self.closing |= close
        if (finish or close) and self.started is None:
            self.started = time.monotonic()
        if self.timer:
            GLib.source_remove(self.timer)
        elapsed = time.monotonic() - self.started if self.started else 0
        self.timer = GLib.timeout_add(max(1, min(250, int(2000 - elapsed * 1000))), self.sync)

    def read(self):
        limit = 16 * 1024 * 1024
        fd = os.open(self.path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
        with os.fdopen(fd, "rb") as stream:
            if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
                raise ValueError()
            data = stream.read(limit + 1)
        if len(data) > limit or b"\0" in data:
            raise ValueError()
        return data.decode("utf-8-sig")

    def sync(self):
        self.timer = 0
        c = self.composer
        try:
            text = self.read()
        except (OSError, ValueError):
            if self.started and time.monotonic() - self.started < 2:
                self.schedule()
                return False
            c._status("Save a valid UTF-8 file up to 16 MiB, then try again.")
            self.started = None
            if self.closing:
                self.closing = False
                def drop():
                    self.end()
                    c.window.close()
                confirm(c.window, "Discard External Edits?", "The latest file could not be read.",
                        "Discard External Edits", drop, True)
            return False
        if text != c._body_text():
            c.buffer.select_range(c.buffer.get_start_iter(), c.buffer.get_end_iter())
            replace_selection(c.buffer, text)
        if self.started:
            self.end()
            if self.closing:
                c.window.close()
        return False

    def end(self):
        if self.ended:
            return
        self.ended = True
        self.monitor.cancel()
        if self.timer:
            GLib.source_remove(self.timer)
            self.timer = 0
        try:
            self.directory.cleanup()
        except OSError:
            self.composer.shell.toast("A temporary draft remains. Sweetbriar will retry cleanup next launch.")
        self.composer.external = None
        self.composer.external_state()
