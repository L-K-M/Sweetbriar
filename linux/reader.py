"""Read only core renditions. Mail is never interpreted as widget markup."""
import json
from pathlib import Path

from gi.repository import Adw, Gio, Gtk, Pango

import sb_ffi as sb
import reading
import desktop
from ui import button, choose, column, icon, key, scroll


async def read(core, message_id):
    message = await core.get_message(sb.CancelToken(), message_id)
    if message.body_availability != sb.BodyAvailability.ACQUIRED:
        return message, None, [], []
    body = await core.open_body(sb.CancelToken(), message_id, sb.BodyKind.PLAIN_TEXT)
    try:
        text = Path(body.file_path).read_text(errors="replace")
        attachments = json.loads(Path(body.manifest_path).read_bytes())["attachments"]
        warnings = [w.code.name.replace("_", " ").capitalize() for w in body.warnings]
        if body.failed_sender:
            warnings.insert(0, f"This message may not be from {body.failed_sender}. "
                            "Your mail server reported a failed sender check.")
        if body.remote_content_blocked:
            warnings.append("Remote content blocked")
        return message, text, attachments, warnings
    finally:
        core.release_lease(body.lease_id)


async def layout(core, mid):
    body = await core.open_body(sb.CancelToken(), mid, sb.BodyKind.SANITIZED_HTML)
    try:
        if body.kind != sb.BodyKind.SANITIZED_HTML:
            return None
        manifest = Path(body.manifest_path)
        resources = {}
        for item in json.loads(manifest.read_bytes())["resources"]:
            filename = item["file"]
            if Path(filename).name != filename or filename in (".", ".."):
                raise ValueError("Invalid resource path")
            uri = f"sweetbriar-cid://{body.lease_id}/{item['id']}"
            resources[uri] = (manifest.with_name(filename).read_bytes(), item["media_type"])
        return Path(body.file_path).read_text(errors="replace"), resources
    finally:
        core.release_lease(body.lease_id)


async def export(core, mid, part, path):
    if part:
        lease = await core.open_attachment(sb.CancelToken(), mid, part)
    else:
        lease = await core.open_body(sb.CancelToken(), mid, sb.BodyKind.SOURCE)
    try:
        Gio.File.new_for_path(lease.file_path).copy(Gio.File.new_for_path(path),
            Gio.FileCopyFlags.OVERWRITE | Gio.FileCopyFlags.TARGET_DEFAULT_PERMS)
    finally:
        core.release_lease(lease.lease_id)


def addresses(items):
    return ", ".join(f"{a.name} <{a.address}>" if a.name and a.address
                     else a.name or a.address or "" for a in items)


def paragraph(text, *styles):
    return Gtk.Label(label=text, wrap=True, wrap_mode=Pango.WrapMode.WORD_CHAR, xalign=0,
                     selectable=True, css_classes=list(styles))


def render(win, message, text, attachments, warnings):
    mid = message.message_id
    box = column(10, 18)
    headers = message.headers
    box.append(paragraph(headers.subject or "(No subject)", "title-2"))
    box.append(paragraph(addresses(headers._from) or "Unknown Sender", "heading"))
    for name, items in (("To", headers.to), ("Cc", headers.cc)):
        if items:
            box.append(paragraph(f"{name}   {addresses(items)}", "dim-label"))
    box.append(paragraph(" · ".join(filter(None, (message.account_display_name, reading.date_text(headers.date)))),
                         "dim-label", "caption"))
    if message.note:
        box.append(paragraph(message.note, "accent"))
    if message.tags:
        box.append(paragraph(" · ".join(t.name for t in message.tags), "heading"))

    def save(part=None):
        def copy(path):
            win.run(export(win.core, mid, part and part["part_id"], path), lambda _: win.toast("File saved"))
        choose(win, "Save Attachment" if part else "Save Original Message", copy,
               save_name=Path(part["display_name"]).name if part else "Message.eml")

    actions = Gtk.Box(spacing=3, css_classes=["toolbar"])
    from compose import compose
    for mode, name, symbol in (("reply", "Reply", "mail-reply-sender-symbolic"),
                               ("reply_all", "Reply All", "mail-reply-all-symbolic"),
                               ("forward", "Forward", "mail-forward-symbolic")):
        actions.append(icon(symbol, name, lambda action=mode: compose(getattr(win, "shell", win), message=message, mode=action,
                                                                    occurrence=win.selected.occurrence_id)))
    actions.append(Gtk.Box(hexpand=True))
    selection = sb.MessageSelection.OCCURRENCE_IDS([win.selected.occurrence_id])

    def changed(undo):
        if win.selected and win.selected.message_id == mid:
            win.select(win.selected, mark=False)
        win.refresh()
        if undo:
            toast = Adw.Toast(title="Message updated", button_label="Undo")
            toast.connect("button-clicked", lambda _: win.run(
                win.core.undo(sb.CancelToken(), key(), undo), lambda _: win.refresh()))
            win.overlay.add_toast(toast)

    def flag(name, add):
        if name == "\\Seen":
            win.read_request += 1
        win.run(win.core.set_flags(sb.CancelToken(), key(), selection, [name] if add else [],
                                   [] if add else [name]), changed)
    if message.account_id in win.flag_accounts:
        star, unread = win.selected.flagged, win.selected.unread
        actions.append(icon("starred-symbolic" if star else "non-starred-symbolic",
                            "Remove Star" if star else "Star", lambda: flag("\\Flagged", not win.selected.flagged)))
        actions.append(icon("mail-read-symbolic" if unread else "mail-unread-symbolic",
                            "Mark Read" if unread else "Mark Unread", lambda: flag("\\Seen", win.selected.unread)))
    options = [("Organize Message…", lambda: organize(win, message, selection, changed))]
    if hasattr(win, "open_message"):
        options.append(("Open in New Window", win.open_message))
    if text is not None:
        def show_layout(result):
            if not win.selected or win.selected.message_id != mid:
                return
            if not result:
                win.toast("Only plain text is available")
                return
            from web import sender_view
            try:
                sender_view(win, *result)
            except (ImportError, ValueError):
                win.toast("Install WebKitGTK 6 to view the sender’s layout")
        def current(callback):
            return lambda data: callback(win, data) if win.selected and win.selected.message_id == mid else None
        shell = getattr(win, "shell", win)
        sender = desktop.single_sender(headers._from)
        field = "reader.reading_view_senders"
        prefer = sender and sender in shell.settings.get(field, "").splitlines()
        serial = 0
        formatted = None

        def show(mode):
            nonlocal serial
            serial += 1
            ticket = serial
            if mode != "reading":
                if formatted:
                    formatted.set_visible(False)
                body.set_visible(True)
                find.set_search_mode(mode == "find")
                return

            def display(window, document):
                nonlocal formatted
                if ticket != serial or body.get_root() != window:
                    return
                if formatted is None:
                    formatted = reading.paragraphs(window, document)
                    if not formatted:
                        return
                    box.insert_child_after(formatted, find)
                formatted.set_visible(True)
                body.set_visible(False)
                find.set_search_mode(False)
            win.run(win.core.reading_document(sb.CancelToken(), mid), current(display))

        def remember():
            senders = set(shell.settings.get(field, "").splitlines())
            if prefer:
                senders.discard(sender)
            else:
                senders.add(sender)
            value = "\n".join(sorted(senders))
            def saved(_):
                shell.settings[field] = value
                if win.selected and win.selected.message_id == mid:
                    win.select(win.selected, mark=False)
            win.run(win.core.set_setting(sb.CancelToken(), key(), field, value), saved)

        if sender:
            options.append(("Forget Reading View for Sender" if prefer else "Always Use Reading View for Sender",
                            remember))
        options.extend([
            ("Reading View", lambda: show("reading")),
            ("Plain Text", lambda: show("plain")),

            ("Larger Text", lambda: shell.resize_text(1)),
            ("Smaller Text", lambda: shell.resize_text(-1)),
            ("Reset Text Size", lambda: shell.resize_text(0)),
            ("Sender Layout", lambda: win.run(layout(win.core, mid), show_layout)),
            ("Find in Message…", lambda: show("find")),
            ("View Message Source", lambda: win.run(reading.source(win.core, mid), current(reading.show_source))),
            ("Save Original Message…", save),
        ])
    actions.append(reading.more(options))
    box.append(actions)
    box.append(Gtk.Separator())
    for warning in dict.fromkeys(warnings):
        box.append(paragraph(warning, "dim-label", "caption"))
    if text is None:
        box.append(paragraph("Message body unavailable. Check the account’s sync status."))
    else:
        body = Gtk.TextView(editable=False, cursor_visible=True, wrap_mode=Gtk.WrapMode.WORD_CHAR,
                            pixels_below_lines=3, css_classes=["view"])
        body.get_buffer().set_text(text.replace("\0", "�"))
        find = reading.find_in(body)
        box.append(find)
        body.add_css_class("message-text")
        box.append(body)
        if prefer:
            show("reading")
    for part in attachments:
        item = button(part["display_name"], lambda p=part: save(p))
        item.get_child().set_ellipsize(Pango.EllipsizeMode.MIDDLE)
        item.set_tooltip_text(part["display_name"])
        box.append(item)
    win.reader.set_child(scroll(Adw.Clamp(child=box, maximum_size=760)))


def organize(win, message, selection, changed):
    from ui import toolbar
    dialog = Adw.Dialog(title="Organize Message", content_width=420, content_height=480)
    box = column(10, 16)
    dialog.set_child(toolbar("Organize Message", scroll(box))[0])
    core = win.core

    def update(coroutine, moved=False):
        def complete(result):
            dialog.close()
            if win.selected and message.message_id == win.selected.message_id:
                if moved:
                    win.empty_reader()
                else:
                    win.select(win.selected)
            changed(result if isinstance(result, str) else None)
        win.run(coroutine, complete)

    note = Gtk.TextView(wrap_mode=Gtk.WrapMode.WORD_CHAR, height_request=80)
    note.get_buffer().set_text(message.note or "")
    box.append(paragraph("Private Note", "heading"))
    box.append(note)
    box.append(button("Save Note", lambda: update(core.set_note(
        sb.CancelToken(), key(), message.message_id, note.get_buffer().props.text))))
    tag = Gtk.Entry(placeholder_text="New tag")
    box.append(paragraph("Tags", "heading"))
    box.append(tag)
    box.append(button("Add Tag", lambda: update(core.add_tag(
        sb.CancelToken(), key(), selection, tag.get_text()))))
    for current in message.tags:
        box.append(button(f"Remove {current.name}", lambda t=current: update(
            core.remove_tag(sb.CancelToken(), key(), selection, t.name))))
    if message.thread_id is not None:
        def thread():
            dialog.close()
            win.show_mail("Conversation", sb.WindowSpec.THREAD(message.thread_id))
        box.append(button("Show Conversation", thread))
    box.append(paragraph("Filing", "heading"))
    existing = {o.mailbox_id for o in message.occurrences}
    for target in win.mailboxes:
        if target.account_id != message.account_id:
            continue
        if target.kind == sb.MailboxKind.LABEL:
            remove = target.mailbox_id in existing
            action = core.remove_label if remove else core.add_label
            title = "Remove Label" if remove else "Add Label"
            box.append(button(f"{title} “{target.name}”", lambda t=target, f=action: update(
                f(sb.CancelToken(), key(), selection, t.mailbox_id))))
        elif target.kind == sb.MailboxKind.FOLDER and target.mailbox_id not in existing:
            box.append(button(f"Move to {target.name}", lambda t=target: update(
                core.move_messages(sb.CancelToken(), key(), selection, t.mailbox_id), True)))
    box.append(button("Move to Trash", lambda: update(
        core.delete_to_trash(sb.CancelToken(), key(), selection), True)))
    dialog.present(win)


class MessageWindow(Adw.ApplicationWindow):
    def __init__(self, shell, item):
        super().__init__(application=shell.get_application(), title=item.subject or "No Subject",
                         default_width=700, default_height=710)
        from ui import toolbar
        self.shell = shell
        self.core = shell.core
        self.mailboxes = shell.mailboxes
        self.settings = shell.settings
        self.flag_accounts = shell.flag_accounts
        self.run = shell.run
        self.refresh = shell.refresh
        self.read_request = 0
        self.reader = Adw.Bin()
        self.overlay = Adw.ToastOverlay()
        self.overlay.set_child(toolbar(self.get_title(), self.reader)[0])
        self.set_content(self.overlay)
        self.connect("close-request", self.closing)
        self.select(item)

    def closing(self, *_):
        self.read_request += 1
        if self.selected:
            self.shell.detached.pop(self.selected.occurrence_id, None)
        self.selected = None
        return False

    def select(self, item, mark=True):
        self.selected = item
        self.read_request += 1
        request = self.read_request
        def display(result):
            if request == self.read_request:
                render(self, *result)
        self.run(read(self.core, item.message_id), display)

    def toast(self, text):
        self.overlay.add_toast(Adw.Toast(title=text, use_markup=False))

    def empty_reader(self):
        self.close()

    def show_mail(self, *args):
        self.shell.present()
        self.shell.show_mail(*args)

    def open_mailto(self, uri):
        self.shell.open_mailto(uri)
