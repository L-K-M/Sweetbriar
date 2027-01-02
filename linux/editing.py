"""Keyboard editing, local address completion and Markdown clipboard import."""

from gi.repository import GLib, Gtk

import sb_ffi as sb
from ui import button, icon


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
        if composer.locked or composer.finished or composer.edit_version != version:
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
    action("edit-paste-symbolic", "Paste as Markdown", "<Control><Shift>v", lambda: paste_markdown(composer))
    composer.format.connect("notify::selected", lambda field, _: strip.set_visible(field.get_selected() == 1))
    strip.set_visible(composer.format.get_selected() == 1)
    return strip
