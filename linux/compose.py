"""Composer, local drafts and the Out Box for the GNOME shell."""

import asyncio
import mimetypes
import os
import time
import uuid
from datetime import datetime, timedelta

import gi

gi.require_version("Gtk", "4.0")
gi.require_version("Adw", "1")
from gi.repository import Adw, Gdk, GLib, Gtk

import sb_ffi as sb
import editing
from postmark import Postmark
from ui import button, choose, confirm, icon

_composers = {}


def _key():
    return str(uuid.uuid4())


def _token():
    return sb.CancelToken()


def _name(value):
    return getattr(value, "name", str(value)).upper()


def _time(ms):
    return "" if ms is None else datetime.fromtimestamp(ms / 1000).strftime("%x %H:%M")


def _recipient(value):
    return f"{value.name} <{value.address}>" if value.name else value.address


def _recipients(values):
    return ", ".join(_recipient(value) for value in values)


def _subject(text):
    return text.strip() or "No Subject"


def _label(text, dim=False, wrap=False):
    label = Gtk.Label(label=text, xalign=0, wrap=wrap)
    if dim:
        label.add_css_class("dim-label")
    return label


def _clear(box):
    while child := box.get_first_child():
        box.remove(child)


def _margins(widget, amount=12):
    for side in ("top", "bottom", "start", "end"):
        getattr(widget, f"set_margin_{side}")(amount)


def _window(parent, title, width, height, modal=False):
    window = Adw.Window(application=parent.get_application(), transient_for=parent, title=title, modal=modal)
    window.set_default_size(width, height)
    return window


def _send_choices():
    now = datetime.now().replace(second=0, microsecond=0)
    today = now.replace(hour=0, minute=0)
    choices = []

    def offer(title, day, hour):
        when = day.replace(hour=hour, minute=0)
        if when >= now + timedelta(hours=1) and all(when != old for _, old in choices):
            choices.append((f"{title}, {when.strftime('%H:%M')}", when))

    offer("This Morning", today, 8)
    offer("This Evening", today, 18)
    offer("Tomorrow Morning", today + timedelta(days=1), 8)
    offer("Monday Morning", today + timedelta(days=(7 - today.weekday()) % 7 or 7), 8)
    return choices


def compose(win, draft_id=None, message=None, mode=None, fields=None, occurrence=None):
    """Open one composer for a new draft, a stored draft, or a reply/forward."""
    if draft_id in _composers:
        _composers[draft_id].window.present()
        return _composers[draft_id]
    if occurrence is None and message and win.selected:
        occurrence = win.selected.occurrence_id
    if message and occurrence not in [item.occurrence_id for item in message.occurrences]:
        win.toast("Select the original message to reply or forward")
        return

    async def open_draft():
        token = _token()
        if draft_id is not None:
            return await win.core.draft(token, draft_id), False, None
        variants = {
            "reply": sb.DraftSource.REPLY,
            "reply_all": sb.DraftSource.REPLY_ALL,
            "forward": sb.DraftSource.FORWARD,
        }
        source = variants[mode](occurrence) if message else sb.DraftSource.NEW()
        created = await win.core.create_draft(token, _key(), source)
        draft = await win.core.draft(token, created.draft_id)
        return draft, message is None, message.account_id if message else None

    def opened(result):
        draft, apply_default, preferred = result
        if draft.draft_id in _composers:
            _composers[draft.draft_id].window.present()
            return
        if draft.state != sb.DraftState.EDITING:
            out_box(win)
            return
        composer = Composer(win, draft, apply_default, preferred)
        if fields:
            for name in ("to", "cc", "bcc", "subject"):
                getattr(composer, name).set_text(fields.get(name, ""))
            composer.buffer.set_text(fields.get("body", ""))
        _composers[draft.draft_id] = composer
        composer.window.present()
        win.refresh()

    win.run(open_draft(), done=opened)


class Composer:
    def __init__(self, shell, draft, apply_default, preferred_account):
        self.shell, self.draft, self.revision = shell, draft, draft.revision
        self.draft_id = draft.draft_id
        self.base_revision_id = self.revision.revision_id if self.revision else None
        self.is_reply = draft.reply_to_occurrence_id is not None
        self.apply_default, self.preferred_account = apply_default, preferred_account
        self.identities, self.identity_ids = [], [None]
        self.edit_version = 0
        self.locked = True
        self.dirty = self.saving = self.finished = self.force_close = False
        self.after_save, self.attachments = [], []
        self.autosave_source = self.countdown_source = 0
        self.auto_signature = None
        self.attaching = False
        self.attachment_checked = False
        self.external = None
        self.loading_ui = True
        self._build()
        self._populate()
        self.loading_ui = False
        self._set_editing(False)
        self._load_catalog()

    def _build(self):
        self.window = _window(self.shell, "New Message", 720, 760)
        self.window.connect("close-request", self._close_request)
        header = Adw.HeaderBar()
        self.discard_button = icon("user-trash-symbolic", "Discard draft", self._discard)
        self.attachment_button = icon("mail-attachment-symbolic", "Attach file", self._attach)
        header.pack_start(self.discard_button)
        header.pack_start(self.attachment_button)
        self.save_button = icon("document-save-symbolic", "Save draft", self._save)
        header.pack_start(self.save_button)
        self.send_button = button("Send", self._send_now)
        self.send_button.add_css_class("suggested-action")
        header.pack_end(self.send_button)
        self.later = self._later_button()
        header.pack_end(self.later)
        outer = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        scroll = Gtk.ScrolledWindow(hexpand=True, vexpand=True)
        clamp = Adw.Clamp(maximum_size=760)
        scroll.set_child(clamp)
        self.postmark = Postmark(self, scroll)
        outer.append(self.postmark.band)
        outer.append(self.postmark.stack)
        form = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=9)
        _margins(form)
        clamp.set_child(form)
        self.identity = self._drop(form, "From", ["Loading sending identities…"], self._identity_changed)
        self.to = self._entry(form, "To")
        copies = button("Cc and Bcc", lambda: self.show_copies())
        copies.add_css_class("flat")
        copies.set_halign(Gtk.Align.START)
        form.append(copies)
        self.copies = copies
        self.cc = self._entry(form, "Cc")
        self.bcc = self._entry(form, "Bcc")
        for address in (self.cc, self.bcc):
            address.get_parent().set_visible(False)
            address.connect("changed", lambda entry: self.show_copies() if entry.get_text() else None)
        self.subject = self._entry(form, "Subject")
        self.format = self._drop(form, "Format", ["Plain Text", "Markdown"], lambda *_: self._edited())
        self.attachment_box = Gtk.ListBox(selection_mode=Gtk.SelectionMode.NONE)
        form.append(self.attachment_box)
        body_scroll = Gtk.ScrolledWindow(hexpand=True, vexpand=True, min_content_height=260)
        body_scroll.add_css_class("card")
        self.body = Gtk.TextView(wrap_mode=Gtk.WrapMode.WORD_CHAR, hexpand=True, vexpand=True)
        _margins(self.body, 10)
        self.buffer = self.body.get_buffer()
        self.buffer.connect("changed", lambda *_: self._edited())
        editing.track_inline(self)
        self.body.connect("paste-clipboard", self.paste_image)
        files = Gtk.DropTarget.new(Gdk.FileList, Gdk.DragAction.COPY)
        files.connect("drop", self.drop_files)
        self.window.add_controller(files)
        self.outside = button("Edit in External Editor…", self.external_edit)
        self.outside.add_css_class("flat")
        self.outside.set_halign(Gtk.Align.START)
        form.append(self.outside)
        body_scroll.set_child(self.body)
        self.tools = editing.tools(self)
        form.append(self.tools)
        form.append(body_scroll)
        self.fence_box = Gtk.ListBox(selection_mode=Gtk.SelectionMode.NONE)
        form.append(self.fence_box)
        bottom = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        self.status = _label("", dim=True, wrap=True)
        self.status.set_hexpand(True)
        bottom.append(self.status)
        self.reminder = Gtk.DropDown()
        self.reminder.set_model(
            Gtk.StringList.new(
                ["No reply reminder", "Remind after 1 day", "Remind after 3 days", "Remind after 1 week"]
            )
        )
        self.reminder.set_visible(self.is_reply)
        bottom.append(self.reminder)
        self.undo_button = button("Undo Send", self._undo_send)
        self.undo_button.set_visible(False)
        bottom.append(self.undo_button)
        _margins(bottom, 8)
        outer.append(bottom)
        toolbar = Adw.ToolbarView()
        toolbar.add_top_bar(header)
        toolbar.set_content(outer)
        self.window.set_content(toolbar)

    def external_edit(self, launch=True):
        if self.external:
            self.external.schedule(finish=True)
            return
        if self.attaching or self.locked:
            return
        try:
            self.external = editing.ExternalEdit(self)
        except (OSError, GLib.Error):
            self._status("Could not prepare the external editor.")
            return
        self.external_state()
        if launch:
            self.external.launch()

    def external_state(self):
        active = self.external is not None
        self.body.set_editable(not active)
        self.identity.set_sensitive(not active)
        self.discard_button.set_sensitive(not active)
        self.tools.set_sensitive(not active)
        self.format.set_sensitive(not active)
        self.outside.set_label("Editing Externally · Done" if active else "Edit in External Editor…")
        self._send_enabled()

    def show_copies(self):
        self.copies.set_visible(False)
        self.cc.get_parent().set_visible(True)
        self.bcc.get_parent().set_visible(True)

    def _later_button(self):
        popover = Gtk.Popover()
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        _margins(box, 8)
        self.unless_answered = Gtk.CheckButton(label="Only send if nobody replies")
        self.unless_answered.set_visible(self.is_reply)
        box.append(self.unless_answered)
        listing = Gtk.ListBox(selection_mode=Gtk.SelectionMode.NONE)
        listing.add_css_class("boxed-list")
        for title, when in _send_choices():
            row = Adw.ActionRow(use_markup=False, title=title)
            row.when = when
            listing.append(row)
        box.append(listing)
        popover.set_child(box)

        def picked(_, row):
            when = row.when
            unless = self.is_reply and self.unless_answered.get_active()
            popover.popdown()
            self._flush_then(lambda: self._check_send(when, unless))

        listing.connect("row-activated", picked)
        menu = Gtk.MenuButton(label="Later", popover=popover)
        return menu

    def _drop(self, form, title, values, callback):
        drop = Gtk.DropDown()
        drop.set_model(Gtk.StringList.new(values))
        drop.connect("notify::selected", callback)
        form.append(self._field(title, drop))
        return drop

    def _field(self, title, widget):
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=4)
        caption = _label(title, dim=True)
        caption.add_css_class("caption")
        caption.set_mnemonic_widget(widget)
        box.append(caption)
        box.append(widget)
        return box

    def _entry(self, form, title):
        entry = Gtk.Entry(hexpand=True)
        entry.connect("changed", lambda *_: self._edited())
        form.append(self._field(title, entry))
        if title != "Subject":
            editing.recipients(self, form, entry)
        return entry

    def _populate(self):
        revision = self.revision
        if not revision:
            return
        self.to.set_text(_recipients(revision.to))
        self.cc.set_text(_recipients(revision.cc))
        self.bcc.set_text(_recipients(revision.bcc))
        self.subject.set_text(revision.subject)
        self.buffer.set_text(revision.body_source)
        self.format.set_selected(1 if _name(revision.format) == "MARKDOWN" else 0)
        self.window.set_title(_subject(revision.subject))
        for ref in revision.attachments:
            self.attachments.append(
                {"reference": ref, "filename": ref.filename, "media_type": ref.media_type, "size": ref.size}
            )
        self._render_attachments()

    def _load_catalog(self):
        async def work():
            return await self.shell.core.compose_catalog(_token(), self.preferred_account)

        def done(catalog):
            self._set_editing(True)
            self.loading_ui = True
            self.identities = catalog.identities
            selectable = [i for i in catalog.identities if self._selectable(i)]
            current = self.revision.identity_id if self.revision else None
            missing = next((i for i in catalog.identities if i.identity_id == current), None)
            if missing and missing not in selectable:
                selectable.append(missing)
            self.identity_ids = [None] + [i.identity_id for i in selectable]
            names = ["No sending identity"] + [self._identity_label(i) for i in selectable]
            self.identity.set_model(Gtk.StringList.new(names))
            selected = self.identity_ids.index(current) if current in self.identity_ids else 0
            if (
                not selected
                and self.apply_default
                and catalog.default_identity_id
                and catalog.default_identity_id in self.identity_ids
            ):
                selected = self.identity_ids.index(catalog.default_identity_id)
                self.identity.set_selected(selected)
                self.loading_ui = False
                self._initial_signature()
                self._edited()
            else:
                self.identity.set_selected(selected)
                self.loading_ui = False

            self.postmark.refresh()
            self._send_enabled()

        def failed(error):
            self._set_editing(True)
            self._status("Could not load sending identities. Reopen this draft to try again.")
            self.identity.set_sensitive(False)

        self.shell.run(work(), done=done, failed=failed)

    @staticmethod
    def _selectable(identity):
        return (
            _name(identity.account_kind) in {"PROTON", "GRAPH"} and _name(identity.sendable) != "UNAVAILABLE"
        )

    @staticmethod
    def _identity_label(identity):
        return f"{identity.display_name or identity.email} <{identity.email}> · {identity.account_name}"

    def _initial_signature(self):
        identity = self._selected_identity()
        if identity and identity.signature_source and not self._body_text():
            self.auto_signature = identity.signature_source
            self.buffer.set_text("\n\n" + identity.signature_source)
            self.buffer.place_cursor(self.buffer.get_start_iter())

    def _identity_changed(self, *_):
        if self.loading_ui:
            return
        identity = self._selected_identity()
        self.postmark.refresh()
        new = identity.signature_source if identity else None
        old, text = self.auto_signature, self._body_text()
        if old and text.endswith("\n\n" + old):
            replacement = "\n\n" + new if new else ""
            self.loading_ui = True
            self.buffer.set_text(text[: -(len(old) + 2)] + replacement)
            self.loading_ui = False
            self.auto_signature = new
        self._edited()

    def _selected_identity(self):
        selected = self.identity.get_selected()
        if selected <= 0 or selected >= len(self.identity_ids):
            return None
        wanted = self.identity_ids[selected]
        return next((i for i in self.identities if i.identity_id == wanted), None)

    def _body_text(self):
        return self.buffer.get_text(self.buffer.get_start_iter(), self.buffer.get_end_iter(), False)

    def _send_enabled(self):
        sender = self._selected_identity()
        ready = bool(not self.locked and not self.external and not self.attaching and sender and self._selectable(sender)
                     and any(field.get_text().strip() for field in (self.to, self.cc, self.bcc)))
        for control in (self.send_button, self.later):
            control.set_sensitive(ready)
            control.set_tooltip_text(None if ready else "Choose a sending account and enter a recipient")

    def _edited(self):
        if self.loading_ui or self.finished:
            return
        self._send_enabled()
        self.edit_version += 1
        self.dirty = True
        _clear(self.fence_box)
        self._status("Not saved")
        if self.autosave_source:
            GLib.source_remove(self.autosave_source)
        self.autosave_source = GLib.timeout_add(1500, self._autosave)

    def _autosave(self):
        self.autosave_source = 0
        self._save()
        return False

    def _render_attachments(self):
        _clear(self.attachment_box)
        for index, item in enumerate(self.attachments):
            prefix = "Inline · " if editing.content_id(item) else ""
            row = Adw.ActionRow(use_markup=False, title=item["filename"], subtitle=f"{prefix}{item['size']:,} bytes")
            row.add_suffix(
                icon("edit-delete-symbolic", "Remove attachment", lambda i=index: self._remove_attachment(i))
            )
            self.attachment_box.append(row)

    def _remove_attachment(self, index):
        if self.saving or self.finished or index >= len(self.attachments):
            return
        self.inline.pop(editing.content_id(self.attachments[index]), None)
        del self.attachments[index]
        self._render_attachments()
        self._edited()

    def _attach(self):
        choose(self.window, "Attach File", self._attach_path)

    def drop_files(self, target, value, x, y):
        paths = [file.get_path() for file in value.get_files()]
        if self.locked or self.attaching or not paths or not all(paths):
            return False
        self._attach_path(paths[0], remaining=paths[1:])
        return True

    def paste_image(self, body):
        clipboard = body.get_clipboard()
        formats = clipboard.get_formats()
        texture = any(t.is_a(Gdk.Texture.__gtype__) for t in formats.get_gtypes())
        image = any(formats.contain_mime_type(kind) for kind in ("image/png", "image/jpeg", "image/tiff"))
        if not self.format.get_selected() or not (texture or image):
            return
        body.stop_emission_by_name("paste-clipboard")
        version = self.edit_version

        def ready(source, result):
            if self.finished or self.locked or self.external or self.attaching or version != self.edit_version:
                return
            try:
                texture = source.read_texture_finish(result)
                if not texture or texture.get_width() * texture.get_height() > 25000000:
                    self._status("Choose a smaller image.")
                    return
                data = texture.save_to_png_bytes().get_data()
                self._attach_path("Image.png", inline=True, data=data)
            except GLib.Error:
                self._status("Could not paste this image.")
        clipboard.read_texture_async(None, ready)

    def _attach_path(self, path, inline=False, data=None, remaining=None):
        if inline and (self.external or self.format.get_selected() != 1):
            return
        if not self.locked and not self.attaching:
            if inline:
                self.body.set_editable(False)
                self.tools.set_sensitive(False)
                self.format.set_sensitive(False)
            self.attaching = True
            self._send_enabled()
            self.attachment_button.set_sensitive(False)

            async def publish():
                if inline and mimetypes.guess_type(path)[0] not in ("image/jpeg", "image/png", "image/gif"):
                    raise ValueError("Choose a PNG, JPEG or GIF image.")
                if data is None:
                    obj = await self.shell.core.publish_draft_attachment_file(_token(), path)
                else:
                    obj = await self.shell.core.publish_draft_attachment(_token(), sb.DraftAttachmentPublish(bytes=data))
                return obj, os.path.basename(path), mimetypes.guess_type(path)[0] or "application/octet-stream"

            def done(result):
                self.attaching = False
                self._send_enabled()
                self.attachment_button.set_sensitive(True)
                if inline:
                    self.external_state()
                obj, filename, media_type = result
                item = {"object": obj, "filename": filename, "media_type": media_type, "size": obj.byte_length()}
                self.attachments.append(item)
                if inline:
                    editing.insert_image(self, item)
                self._render_attachments()
                self._edited()
                if remaining:
                    self._attach_path(remaining[0], remaining=remaining[1:])

            def failed(error):
                self.attaching = False
                self._send_enabled()
                self.attachment_button.set_sensitive(True)
                if inline:
                    self.external_state()
                self._status(str(error) if isinstance(error, ValueError) else "Could not attach this file.")

            self.shell.run(publish(), done=done, failed=failed)

    async def _attachment_values(self, token, snapshot, base):
        values = []
        for item in snapshot:
            if "reference" not in item:
                obj = item["object"]
            elif item.get("revision", base) == base:
                values.append(sb.DraftAttachment.RETAINED(item["reference"]))
                continue
            else:
                # Redo can restore an image after its removal was autosaved.
                # The original publication was consumed by the earlier save.
                obj = await self.shell.core.republish_draft_attachment(
                    token, self.draft_id, item["revision"], item["reference"])
            values.append(sb.DraftAttachment.NEW(obj, item["filename"], item["media_type"],
                                                  editing.content_id(item)))
        return values

    def _save(self, after=None):
        if after:
            self.after_save.append(after)
        if self.saving or self.finished or self.locked:
            return
        if self.autosave_source:
            GLib.source_remove(self.autosave_source)
            self.autosave_source = 0
        if not self.dirty:
            callbacks, self.after_save = self.after_save, []
            for callback in callbacks:
                callback()
            return
        version, base = self.edit_version, self.base_revision_id
        fields = tuple(entry.get_text() for entry in (self.to, self.cc, self.bcc, self.subject))
        body, format_index = self._body_text(), self.format.get_selected()
        saving_items, identity = list(self.attachments), self._selected_identity()
        snapshot = [dict(item) for item in saving_items]
        identity_id, core = identity.identity_id if identity else None, self.shell.core
        if not self.identity.get_sensitive() and self.revision:
            identity_id = self.revision.identity_id
        self.saving = True
        self._status("Saving…")

        async def work():
            token = _token()
            to_text, cc_text, bcc_text, subject = fields

            async def parse(text):
                return await core.parse_draft_recipients(token, text) if text.strip() else []

            to, cc, bcc = await asyncio.gather(parse(to_text), parse(cc_text), parse(bcc_text))
            content = sb.DraftContent(
                identity_id=identity_id,
                format=sb.ComposeFormat.MARKDOWN if format_index else sb.ComposeFormat.PLAIN,
                plain_flowed=True,
                subject=subject,
                to=to,
                cc=cc,
                bcc=bcc,
                body_source=body,
                attachments=await self._attachment_values(token, snapshot, base),
            )
            await core.save_draft(token, _key(), self.draft_id, base, content)
            return await core.draft(token, self.draft_id)

        def done(draft):
            self.saving = False
            self.draft, self.revision = draft, draft.revision
            self.base_revision_id = self.revision.revision_id if self.revision else None
            self.dirty = self.edit_version != version
            if self.revision:
                # Update only objects captured by this save. Undo, redo or an
                # attachment picker may already have changed the visible list.
                for item, ref in zip(saving_items, self.revision.attachments):
                    item.update(reference=ref, revision=self.base_revision_id)
                    item.pop("object", None)
                self._render_attachments()
            self._status("Not saved" if self.dirty else "Saved")
            self.shell.refresh()
            callbacks, self.after_save = self.after_save, []
            for callback in callbacks:
                callback()
            if self.dirty and not (self.finished or self.saving or self.autosave_source):
                self.autosave_source = GLib.timeout_add(1500, self._autosave)

        def failed(error):
            self.saving = False
            self.after_save = []
            self._status("Could not save. Check the recipients and try again.")

        self.shell.run(work(), done=done, failed=failed)

    def _flush_then(self, after):
        if self.dirty or self.saving:
            self._save(after=lambda: self._flush_then(after))
        else:
            after()

    def _is_blank(self):
        body = self._body_text()
        if self.auto_signature and body == "\n\n" + self.auto_signature:
            body = ""
        return (
            not any(entry.get_text().strip() for entry in (self.to, self.cc, self.bcc, self.subject))
            and not body.strip()
            and not self.attachments
        )

    def _close_request(self, *_):
        if self.force_close or self.finished:
            self._cleanup()
            return False
        if self.external:
            self.external.schedule(finish=True, close=True)
            return True
        if self.locked or self.attaching:
            return True
        if not self.saving and self.base_revision_id is None and self._is_blank():
            self._discard_now(close=True)
            return True
        if self.saving or self.dirty:
            self._status("Saving…")
            self._flush_then(self._close_after_save)
            return True
        self._cleanup()
        return False

    def _close_after_save(self):
        if not (self.dirty or self.saving or self.locked or self.attaching):
            self.force_close = True
            self.window.close()

    def _cleanup(self):
        self.postmark.dispose()
        _composers.pop(self.draft_id, None)
        for source in ("autosave_source", "countdown_source"):
            if getattr(self, source):
                GLib.source_remove(getattr(self, source))
            setattr(self, source, 0)
        self.shell.refresh()

    def _discard(self):
        if not self.finished:
            confirm(
                self.window,
                f"Delete the draft “{_subject(self.subject.get_text())}”?",
                "You can't undo this.",
                "Delete",
                lambda: self._discard_now(close=True),
                destructive=True,
            )

    def _discard_now(self, close=False):
        if self.saving or self.attaching or self.locked:
            self._status("Wait for the draft to finish saving, then try again.")
            return
        self._set_editing(False)

        async def work():
            return await self.shell.core.discard_draft(_token(), _key(), self.draft_id)

        def done(_):
            self.finished = True
            self.shell.refresh()
            if close:
                self.force_close = True
                self.window.close()

        self.shell.run(work(), done=done, failed=self._unlock_error)

    def _validate_send(self):
        revision = self.revision
        if not revision or self.base_revision_id is None:
            return self._send_problem("Save this draft before sending it.")
        if not revision.to and not revision.cc and not revision.bcc:
            return self._send_problem("Add at least one recipient before sending.")
        identity = next((i for i in self.identities if i.identity_id == revision.identity_id), None)
        if not identity:
            return self._send_problem("Choose a sending identity before sending.")
        if _name(identity.sendable) == "UNAVAILABLE":
            return self._send_problem("This sending identity is unavailable.")
        if _name(identity.account_kind) not in {"PROTON", "GRAPH"}:
            return self._send_problem("Sending currently needs a Proton or Microsoft 365 identity.")
        return True

    def _send_problem(self, text):
        self._status(text)
        return False

    def _send_now(self):
        self._flush_then(lambda: self._check_send(None, False))

    def _check_send(self, send_at, unless_answered):
        if self.locked or self.attaching or self.external or self.finished or not self._validate_send():
            return
        sender = self._selected_identity()
        if (not self.attachment_checked and not self.attachments and
                editing.mentions_file(self._body_text(), sender.signature_source if sender else None)):
            editing.ask_for_file(self, lambda: self._flush_then(lambda: self._check_send(send_at, unless_answered)))
            return
        self._set_editing(False)
        revision_id, core = self.base_revision_id, self.shell.core

        async def work():
            token = _token()
            notice = await core.cross_account_notice(token, self.draft_id, revision_id)
            fence = await core.recipient_fence(token, self.draft_id, revision_id)
            return notice, fence

        def done(result):
            notice, fence = result
            if fence.blocked or not fence.ready:
                self._set_editing(True)
                if fence.blocked:
                    self._show_fence(fence.blocked)
                else:
                    self._status("Could not verify recipients. Check the account and try again.")
            elif notice:
                source, route = (
                    self._account_name(notice.source_account_id),
                    self._account_name(notice.route_account_id),
                )
                dialog = confirm(
                    self.window,
                    "Send from a different account?",
                    f"This message was received by {source}, but it will be sent from {route}.",
                    "Send",
                    lambda: self._queue_send(send_at, unless_answered, [notice.ack]),
                )
                dialog.connect(
                    "response", lambda _, response: self._set_editing(True) if response != "accept" else None
                )
            else:
                self._queue_send(send_at, unless_answered, [])

        self.shell.run(work(), done=done, failed=self._unlock_error)

    def _unlock_error(self, error):
        self._set_editing(True)
        self._status("Could not complete the action. Check the Out Box before trying again.")

    def _account_name(self, account_id):
        identity = next((i for i in self.identities if i.account_id == account_id), None)
        return identity.account_name if identity else account_id

    def _show_fence(self, blocked):
        _clear(self.fence_box)
        account = self.revision.account_id if self.revision else None
        for item in blocked[:4]:
            row = Adw.ActionRow(
                use_markup=False,
                title=item.address,
                subtitle="This address is associated with another sending account.",
            )
            if account:
                row.add_suffix(button("Allow", lambda x=item.address: self._allow_recipient(account, x)))
            self.fence_box.append(row)
        self._status("Sending is blocked until you allow or change the recipients.")

    def _allow_recipient(self, account_id, address):
        confirm(
            self.window,
            f"Allow mail to {address} from this account?",
            "Sweetbriar will remember this recipient for this sending account.",
            "Allow",
            lambda: self._run_allow(account_id, address),
        )

    def _run_allow(self, account_id, address):
        async def work():
            return await self.shell.core.allow_recipient(_token(), _key(), account_id, address)

        def done(_):
            _clear(self.fence_box)
            self._status("Recipient allowed. Try Send again.")

        self.shell.run(work(), done=done)

    def _queue_send(self, send_at, unless_answered, acks):
        revision_id, core = self.base_revision_id, self.shell.core
        days = [0, 1, 3, 7][min(self.reminder.get_selected(), 3)] if self.is_reply else 0

        async def work():
            token = _token()
            if send_at is None:
                queued = await core.send_draft(token, _key(), self.draft_id, revision_id, acks)
            else:
                schedule = sb.SendSchedule(
                    send_at_ms=int(send_at.timestamp() * 1000), unless_answered=unless_answered
                )
                queued = await core.schedule_send(token, _key(), self.draft_id, revision_id, acks, schedule)
            # Once enqueued a read failure must never reopen the draft for submission.
            try:
                box = await core.out_box(token)
                row = next((row for row in box.live if row.attempt_id == queued.attempt_id), None)
            except Exception:
                row = None
            return queued, row

        def done(result):
            queued, row = result
            self.shell.refresh()
            if days:
                when = int(((send_at or datetime.now()) + timedelta(days=days)).timestamp() * 1000)
                self.shell.run(core.set_reply_reminder(_token(), _key(), queued.attempt_id, when),
                               failed=lambda _: self.shell.toast("The reply reminder could not be set"))
            if send_at is not None:
                self.shell.toast("Message scheduled")
            if send_at is not None or not row or not row.hold_until_ms:
                if send_at is None:
                    self.shell.toast("Check the Out Box for delivery status")
                self.finished = self.force_close = True
                self.window.close()
                return
            self.attempt_id = queued.attempt_id
            self.deadline = row.hold_until_ms / 1000
            self.undo_button.set_visible(True)
            self.postmark.show(self.deadline)
            if self._update_countdown():
                self.countdown_source = GLib.timeout_add(250, self._update_countdown)

        def uncertain(error):
            # The command may already have committed. Only reopening from
            # Drafts can establish whether this revision is still editable.
            self.finished = self.force_close = True
            self.window.close()
            self.shell.toast("Could not confirm sending. Check the Out Box before trying again.")

        self.shell.run(work(), done=done, failed=uncertain)

    def _set_editing(self, enabled):
        self.locked = not enabled
        for widget in (
            self.to,
            self.cc,
            self.bcc,
            self.subject,
            self.identity,
            self.format,
            self.body,
            self.send_button,
            self.discard_button,
            self.save_button,
            self.attachment_button,
            self.later,
            self.attachment_box,
            self.reminder,
            self.fence_box,
            self.tools,
            self.outside,
        ):
            widget.set_sensitive(enabled)
        self._send_enabled()

    def _update_countdown(self):
        import math
        self.postmark.tick(self.deadline - time.time())
        remaining = max(0, math.ceil(self.deadline - time.time()))
        if remaining:
            self._status(f"Sending in {remaining} s")
            self.undo_button.set_visible(True)
            return True
        self.countdown_source = 0
        self.postmark.sound("cloth2")
        self.finished = self.force_close = True
        self.window.close()
        return False

    def _undo_send(self):
        self.undo_button.set_sensitive(False)
        if self.countdown_source:
            GLib.source_remove(self.countdown_source)
            self.countdown_source = 0
        attempt = self.attempt_id

        async def work():
            return await self.shell.core.cancel_send(_token(), _key(), attempt)

        def done(_):
            if self.countdown_source:
                GLib.source_remove(self.countdown_source)
            self.countdown_source = 0
            self.undo_button.set_visible(False)
            self.undo_button.set_sensitive(True)
            self._set_editing(True)
            self.postmark.restore()
            self._status("Send cancelled.")
            self.shell.refresh()

        def failed(error):
            self.shell.toast("Could not undo sending. Check the Out Box.")
            self.finished = self.force_close = True
            self.window.close()

        self.shell.run(work(), done=done, failed=failed)

    def _status(self, text):
        self.status.set_text(text)


class DraftsWindow:
    def __init__(self, shell):
        self.shell = shell
        self.window = _window(shell, "Drafts", 620, 560)
        header = Adw.HeaderBar()
        header.pack_end(icon("view-refresh-symbolic", "Reload", self.reload))
        header.pack_end(icon("tab-new-symbolic", "New draft", lambda: compose(shell)))
        self.listbox = Gtk.ListBox(selection_mode=Gtk.SelectionMode.NONE)
        self.listbox.add_css_class("boxed-list")
        self.listbox.connect("row-activated", self._activated)
        scroll = Gtk.ScrolledWindow(hexpand=True, vexpand=True)
        clamp = Adw.Clamp(maximum_size=720)
        clamp.set_child(self.listbox)
        scroll.set_child(clamp)
        self.status = _label("Loading drafts…", dim=True)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        _margins(box)
        box.append(self.status)
        box.append(scroll)
        toolbar = Adw.ToolbarView()
        toolbar.add_top_bar(header)
        toolbar.set_content(box)
        self.window.set_content(toolbar)
        self.reload()

    def reload(self):
        self.request = request = object()

        async def work():
            token = _token()
            rows, catalog = await asyncio.gather(
                self.shell.core.drafts(token), self.shell.core.compose_catalog(token, None)
            )
            return rows, catalog.identities

        self.shell.run(work(), done=lambda data: self._render(data) if request is self.request else None)

    def _render(self, result):
        rows, identities = result
        _clear(self.listbox)
        self.status.set_text("" if rows else "No local drafts")
        for draft in rows:
            identity = next((i for i in identities if i.identity_id == draft.identity_id), None)
            sender = (
                f"From {identity.display_name or identity.email} <{identity.email}>"
                if identity
                else "No sending identity"
            )
            detail = " · ".join(
                p for p in (sender, _recipients(draft.to + draft.cc), _time(draft.updated_at_ms)) if p
            )
            if _name(draft.state) == "QUEUED":
                detail = "Queued · " + detail
            row = Adw.ActionRow(use_markup=False, title=_subject(draft.subject), subtitle=detail)
            row.draft_id = draft.draft_id
            row.set_activatable(True)
            if _name(draft.state) != "QUEUED":
                row.add_suffix(icon("user-trash-symbolic", "Delete draft", lambda d=draft: self._delete(d)))
            self.listbox.append(row)

    def _activated(self, _, row):
        compose(self.shell, draft_id=row.draft_id)

    def _delete(self, draft):
        confirm(
            self.window,
            f"Delete the draft “{_subject(draft.subject)}”?",
            "You can't undo this.",
            "Delete",
            lambda: self._discard(draft.draft_id),
            destructive=True,
        )

    def _discard(self, draft_id):
        if draft_id in _composers:
            _composers[draft_id].window.present()
            self.shell.toast("Close the open draft before deleting it")
            return

        async def work():
            return await self.shell.core.discard_draft(_token(), _key(), draft_id)

        def done(_):
            self.shell.refresh()
            self.reload()

        self.shell.run(work(), done=done)


def drafts(win):
    """Open the local Drafts window."""
    window = DraftsWindow(win)
    window.window.present()
    return window


def _recipient_state(state):
    return {
        "PENDING": "Pending",
        "RCPT_ACCEPTED": "Accepted by server",
        "REJECTED_PERMANENT": "Rejected",
        "REJECTED_TRANSIENT": "Rejected (temporary)",
        "SENT": "Sent",
        "UNSENT": "Not sent",
        "UNKNOWN": "Unknown",
    }.get(_name(state), _name(state).title())


def _outbox_status(row):
    state = _name(row.state)
    if state == "HELD":
        if row.send_at_ms is not None:
            when = _time(row.send_at_ms)
            if row.missed:
                return f"Not sent: Sweetbriar wasn't open at {when}"
            return f"Sends {when} unless someone replies first" if row.cancel_if_answered else f"Sends {when}"
        return f"Sending in {max(0, int((row.hold_until_ms or 0) / 1000 - time.time()))} s"
    if state == "QUEUED":
        return "Account changed; confirm sending with the new settings" if row.waits_for_confirmation else "Queued"
    if state == "SUBMITTING":
        return "Sending"
    if state == "OUTCOME_UNKNOWN":
        resolution = _name(row.resolution) if row.resolution else ""
        return {"MARKED_SENT": "Marked as sent", "SEND_AGAIN": "Sent again", "KEPT_AS_DRAFT": "Kept as draft"}.get(
            resolution, "Outcome unknown"
        )
    if state == "ACCEPTED":
        return "Sent"
    if state == "FAILED":
        return "Failed"
    if state == "CANCELLED":
        return "Cancelled" if row.answered_at_ms is None else "Not sent: someone replied first"
    return state.title()


class OutBoxWindow:
    def __init__(self, shell):
        self.shell = shell
        self.window = _window(shell, "Out Box", 680, 620)
        header = Adw.HeaderBar()
        header.pack_end(icon("view-refresh-symbolic", "Reload", self.reload))
        self.box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12)
        _margins(self.box)
        scroll = Gtk.ScrolledWindow(hexpand=True, vexpand=True)
        clamp = Adw.Clamp(maximum_size=760)
        clamp.set_child(self.box)
        scroll.set_child(clamp)
        toolbar = Adw.ToolbarView()
        toolbar.add_top_bar(header)
        toolbar.set_content(scroll)
        self.window.set_content(toolbar)
        self.window.connect("close-request", self._close)
        self.poll = GLib.timeout_add_seconds(5, self._tick)
        self.reload()

    def _close(self, *_):
        GLib.source_remove(self.poll)
        return False

    def _tick(self):
        self.reload()
        return True

    def reload(self):
        self.request = request = object()

        async def work():
            token = _token()
            box, catalog = await asyncio.gather(
                self.shell.core.out_box(token), self.shell.core.compose_catalog(token, None)
            )
            return box, catalog.identities

        self.shell.run(work(), done=lambda data: self._render(data) if request is self.request else None)

    def _render(self, result):
        box, identities = result
        names = {i.account_id: i.account_name for i in identities}
        _clear(self.box)
        if not box.live and not box.history:
            self.box.append(_label("The Out Box is empty", dim=True))
            return
        for title, rows, history in (("Out Box", box.live, False), ("History", box.history, True)):
            if rows:
                group = Adw.PreferencesGroup(title=title)
                for row in rows:
                    group.add(self._row(row, history, names))
                self.box.append(group)

    def _row(self, row, history, names):
        recipients = ", ".join(r.address for r in row.recipients if _name(r.kind) in {"TO", "CC"})
        sender = names.get(row.account_id, row.envelope_from)
        if sender != row.envelope_from:
            sender += f" · {row.envelope_from}"
        subtitle = " · ".join(p for p in (_outbox_status(row), recipients, _time(row.updated_at_ms)) if p)
        expander = Adw.ExpanderRow(use_markup=False, title=_subject(row.subject), subtitle=subtitle)
        expander.add_row(_label(sender, dim=True))
        for recipient in row.recipients:
            line = f"{_name(recipient.kind).title()}: {recipient.address} · {_recipient_state(recipient.state)}"
            if recipient.scheme and _name(recipient.scheme) == "CLEAR":
                line += " · Not end-to-end encrypted"
            expander.add_row(_label(line, wrap=True))
        for detail in self._details(row):
            expander.add_row(_label(detail, dim=True, wrap=True))
        actions = self._actions(row, history)
        if actions:
            action_row = Adw.ActionRow(use_markup=False, title="Actions")
            controls = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
            for label, callback in actions:
                controls.append(button(label, callback))
            action_row.add_suffix(controls)
            expander.add_row(action_row)
        return expander

    @staticmethod
    def _details(row):
        details = []
        if row.final_reply:
            details.append(f"Server reply: {row.final_reply}")
        if row.sent_copy_warning:
            details.append("The Sent copy hasn't appeared yet.")
        if row.unanswered:
            details.append("No reply yet.")
        elif row.remind_at_ms and row.answered_at_ms is None:
            details.append(f"Reminder {_time(row.remind_at_ms)} if nobody replies")
        return details + list(row.evidence)

    def _actions(self, row, history):
        actions = []
        sent = _name(row.state) == "ACCEPTED" or _name(row.resolution) == "MARKED_SENT"
        waiting = row.remind_at_ms is not None and row.answered_at_ms is None
        if history:
            return [("Remove Reminder", lambda r=row: self._reminder(r, None))] if sent and waiting else []
        state = _name(row.state)
        if row.unanswered:
            actions += [
                ("Remind Me Tomorrow", lambda r=row: self._reminder(r, int((time.time() + 86400) * 1000))),
                ("Remove Reminder", lambda r=row: self._reminder(r, None)),
            ]
        if state in {"HELD", "QUEUED"}:
            if state == "HELD" and row.send_at_ms is not None:
                actions.append(("Send Now", lambda r=row: self._command(r, "send_now")))
            actions.append(("Cancel Send", lambda r=row: self._command(r, "cancel")))
            if state == "QUEUED" and row.waits_for_confirmation:
                actions.append(("Confirm and Send", lambda r=row: self._command(r, "confirm")))
        elif state == "OUTCOME_UNKNOWN" and row.resolution is None:
            actions += [
                ("Mark as Sent", lambda r=row: self._resolve(r, sb.UnknownResolution.MARKED_SENT)),
                ("Send Again…", lambda r=row: self._confirm_resolution(r, sb.UnknownResolution.SEND_AGAIN)),
                ("Keep as Draft…", lambda r=row: self._confirm_resolution(r, sb.UnknownResolution.KEPT_AS_DRAFT)),
            ]
        if any(_name(r.state).startswith("REJECTED") for r in row.recipients):
            actions.append(("Retry Rejected Recipients", lambda r=row: self._command(r, "retry")))
        return actions

    def _command(self, row, action):
        async def work():
            token, key = _token(), _key()
            if action == "send_now":
                return await self.shell.core.send_scheduled_now(token, key, row.attempt_id)
            if action == "cancel":
                return await self.shell.core.cancel_send(token, key, row.attempt_id)
            if action == "confirm":
                return await self.shell.core.confirm_send_route(token, key, row.attempt_id)
            return await self.shell.core.retry_rejected_recipients(token, key, row.attempt_id)

        self._run_action(work())

    def _resolve(self, row, resolution):
        async def work():
            return await self.shell.core.resolve_unknown_send(_token(), _key(), row.attempt_id, resolution)

        self._run_action(work())

    def _confirm_resolution(self, row, resolution):
        send_again = resolution == sb.UnknownResolution.SEND_AGAIN
        title = "Send this message again?" if send_again else "Keep this message as a draft?"
        detail = (
            (
                "Recipients may get it twice: the first send may have arrived. The copy keeps its Message-ID, "
                "so their mail apps can spot the duplicate."
            )
            if send_again
            else "If the first send arrived, sending the same draft again may deliver it twice."
        )
        confirm(
            self.window,
            title,
            detail,
            "Send Again" if send_again else "Keep as Draft",
            lambda: self._resolve(row, resolution),
        )

    def _reminder(self, row, remind_at):
        async def work():
            return await self.shell.core.set_reply_reminder(_token(), _key(), row.attempt_id, remind_at)

        self._run_action(work())

    def _run_action(self, coroutine):
        def done(_):
            self.shell.refresh()
            self.reload()

        self.shell.run(coroutine, done=done)


def out_box(win):
    """Open the inspectable Out Box."""
    window = OutBoxWindow(win)
    window.window.present()
    return window
