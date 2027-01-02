"""Account-independent settings, backups, recovery and sync activity."""
from datetime import datetime
import platform

from gi.repository import Adw, Gio, Gtk

import sb_ffi as sb
import desktop
from ui import button, choose, column, confirm, icon, key, scroll, toolbar


def stamp(ms):
    try:
        return datetime.fromtimestamp(ms / 1000).strftime("%x %X")
    except (OverflowError, OSError, ValueError):
        return "Unknown date"


def row(group, title, subtitle="", action=None, callback=None):
    item = Adw.ActionRow(title=title, subtitle=subtitle, use_markup=False)
    if action:
        control = button(action, callback)
        control.set_valign(Gtk.Align.CENTER)
        item.add_suffix(control)
        item.set_activatable_widget(control)
    group.add(item)
    return item


def section(box, title):
    group = Adw.PreferencesGroup(title=title)
    box.append(group)
    return group


class Archive:
    def __init__(self, win, title):
        self.win, self.core = win, win.core
        self.dialog = Adw.Dialog(title=title, content_width=570, content_height=630)
        self.box = column(20, 16)
        view, bar = toolbar(title, scroll(self.box))
        self.dialog.set_child(view)
        self.reload = icon("view-refresh-symbolic", "Refresh", self.load)
        bar.pack_end(self.reload)
        self.dialog.present(win)
        self.load()

    def load(self):
        self.reload.set_sensitive(False)
        self.win.run(self.query(), self.loaded, self.error)

    def error(self, error):
        self.reload.set_sensitive(True)
        self.dialog.set_can_close(True)
        self.box.set_sensitive(True)
        self.win.error(error)

    def loaded(self, result):
        while child := self.box.get_first_child():
            self.box.remove(child)
        self.show(*result)
        self.reload.set_sensitive(True)
        self.box.set_sensitive(True)
        self.dialog.set_can_close(True)

    def perform(self, operation, complete=None):
        self.dialog.set_can_close(False)
        self.box.set_sensitive(False)
        self.reload.set_sensitive(False)

        def done(result):
            if complete:
                complete(result)
            self.win.refresh()
            self.load()
        self.win.run(operation, done, self.error)

    def setting(self, name, value):
        self.perform(self.core.set_setting(sb.CancelToken(), key(), name, value))


class Preferences(Archive):
    async def query(self):
        t = sb.CancelToken()
        return (await self.core.settings(t), await self.core.compose_catalog(t, None),
                await self.core.recipient_allowances(t), await self.core.saved_views(t))

    def show(self, settings, catalog, allowances, views):
        values = {s.key: s.value for s in settings}
        general = section(self.box, "Mail")

        def options(title, name, pairs):
            keys, labels = zip(*pairs)
            control = Adw.ComboRow(title=title, model=Gtk.StringList.new(labels))
            control.set_selected(keys.index(values[name]) if values[name] in keys else Gtk.INVALID_LIST_POSITION)
            control.connect("notify::selected", lambda w, _: self.setting(name, keys[w.get_selected()]))
            general.add(control)

        desktop.default_mail(self.win, general)
        options("Sender Highlight", "appearance.compose_cue", [
            ("minimal", "Minimal"), ("standard", "Standard"), ("strong", "Strong"), ("wash", "Color Wash")])
        options("Mark as Read", "reader.mark_read", [("immediately", "Immediately"),
                ("2", "After 2 seconds"), ("5", "After 5 seconds"), ("10", "After 10 seconds"),
                ("manual", "Manually")])
        options("Notification Previews", "notifications.previews", [("off", "Off"), ("on", "Sender and subject")])
        options("Undo Send", "sending.undo_seconds", [(s, s + " seconds") for s in ("5", "7", "10", "20", "30")])
        options("Default Sender", "identity.default", [("", "Automatic")] +
                [(i.identity_id, i.email) for i in catalog.identities])
        if allowances:
            group = section(self.box, "Allowed Recipients")
            for a in allowances:
                row(group, a.address, a.account_id, "Remove", lambda item=a: self.perform(
                    self.core.remove_recipient_allowance(sb.CancelToken(), key(), item.account_id, item.address)))
        if views:
            group = section(self.box, "Saved Searches")
            for v in views:
                def remove(view=v):
                    def delete():
                        if self.win.spec and self.win.spec.is_view() and self.win.spec.view_id == view.view_id:
                            self.win.show_mail("Inbox", sb.WindowSpec.UNIFIED(sb.MailboxRole.INBOX))
                        self.perform(self.core.delete_saved_view(sb.CancelToken(), key(), view.view_id))
                    confirm(self.win, "Delete Saved Search?", view.name, "Delete", delete, True)
                saved = row(group, v.name, action="Delete", callback=remove)
                edit = button("Edit…", lambda view=v: self.win.run(
                    self.core.format_search(sb.CancelToken(), view.query_json),
                    lambda query: self.edit_search(view, query)))
                edit.set_valign(Gtk.Align.CENTER)
                saved.add_suffix(edit)

    def edit_search(self, view, query):
        from gi.repository import GLib
        import time
        form = column(8)
        name = Gtk.Entry(text=view.name, placeholder_text="Name")
        text = Gtk.Entry(text=query, placeholder_text="Search terms")
        form.append(name)
        form.append(text)

        def save():
            context = sb.ParseContext(tz=GLib.TimeZone.new_local().get_identifier(),
                                      clock=int(time.time() * 1000), typing=False)
            title, terms = name.get_text(), text.get_text()

            async def write():
                parsed = await self.core.parse_search(sb.CancelToken(), terms, context)
                params = sb.SavedViewParams(view_id=view.view_id, name=title, query_json=parsed, sort=view.sort)
                return await self.core.upsert_saved_view(sb.CancelToken(), key(), params)
            self.perform(write())
        confirm(self.win, "Edit Saved Search", "", "Save", save).set_extra_child(form)


class Backups(Archive):
    async def query(self):
        t = sb.CancelToken()
        settings = await self.core.settings(t)
        return (next(s.value for s in settings if s.key == "backups.destination"),
                await self.core.list_backups(t), await self.core.list_restore_artifacts(t))

    async def copy(self):
        start = await self.core.start_backup(sb.CancelToken(), key())
        if start.copy:
            return await start.copy.finished(sb.CancelToken())

    def copied(self, end):
        if end and end.is_complete() and not end.after:
            self.win.toast("Backup complete")
        else:
            self.win.toast("Check the backup status before relying on this copy")

    def restore(self, generation):
        def restored(result):
            if result.is_refused() or result.is_closed():
                self.win.error(result.cause)
            else:
                self.win.empty_reader()
                self.win.spec = None
                self.win.home = None
                if self.win.watch:
                    self.win.watch.cancel()
                self.win.request += 1
                self.win.page = None
                self.win.search.set_text("")
                self.win.toast("Archive restored" if not result.is_receipt_unrecorded()
                               else "Archive restored but the receipt could not be saved")
        confirm(self.win, "Restore This Backup?",
                f"Replace the open archive with the copy from {stamp(generation.started_at_ms)}. "
                "Changes made since then will no longer appear in the open archive.",
                "Restore", lambda: self.perform(self.core.start_restore(
                    sb.CancelToken(), key(), generation.generation_id), restored), True)

    def show(self, destination, copies, artifacts):
        group = section(self.box, "Backup Location")
        row(group, destination or "Default folder in the archive", "", "Choose…",
            lambda: choose(self.win, "Choose Backup Folder",
                           lambda path: self.setting("backups.destination", path), folder=True))
        if destination:
            row(group, "Use Default Folder", action="Reset", callback=lambda: self.setting("backups.destination", ""))
        start = button("Back Up Now", lambda: self.perform(self.copy(), self.copied))
        start.add_css_class("suggested-action")
        self.box.append(start)
        group = section(self.box, "Backups")
        if not copies:
            row(group, "No Backups Yet")
        for generation in copies:
            status = generation.state.name.title()
            if generation.verification:
                status += " · " + generation.verification.verdict.name.title()
            row(group, stamp(generation.started_at_ms), status + "\n" + generation.location,
                "Restore…" if generation.state == sb.BackupState.COMPLETE else None,
                lambda g=generation: self.restore(g))
        if artifacts:
            group = section(self.box, "Retained Restore Files")
            for artifact in artifacts:
                row(group, artifact.path, artifact.kind.name.replace("_", " ").title())


class Activity(Archive):
    async def query(self):
        t = sb.CancelToken()
        return (await self.core.health(t), await self.core.account_health(t),
                await self.core.coverage(t, sb.SearchScope.ALL()), await self.core.accounts(t))

    def show(self, health, accounts, coverage, names):
        names = {a.account_id: a.display_name for a in names}
        if health.integrity.is_read_only():
            row(section(self.box, "Read-Only Archive"), "Integrity Check Failed", health.integrity.detail)
        group = section(self.box, "Search Index")
        index = coverage.index_state
        job = coverage.rebuild
        row(group, f"{coverage.indexed:,} of {coverage.total_messages:,} messages indexed",
            f"{coverage.partial:,} partial, {coverage.pending:,} pending, {coverage.failed:,} failed")
        if index.is_paused_io():
            row(group, "Paused", index.message, "Retry Now",
                lambda: self.perform(self.core.retry_search_index(sb.CancelToken(), key())))
        if job:
            if index.is_paused_by_user():
                row(group, "Rebuild Paused", action="Resume", callback=lambda: self.perform(
                    self.core.resume_search_rebuild(sb.CancelToken(), key(), job.job_id)))
            else:
                row(group, job.phase.name.title(), f"{job.processed:,} processed", "Cancel",
                    lambda: self.perform(self.core.cancel_job(sb.CancelToken(), key(), job.job_id)))
        elif index.is_ready() or index.is_running():
            row(group, "Rebuild Search Index", "Search is unavailable during a rebuild.", "Rebuild…",
                lambda: confirm(self.win, "Rebuild Search Index?", "Large archives can take several hours.",
                                "Rebuild", lambda: self.perform(self.core.start_search_rebuild(sb.CancelToken(), key()))))
        group = section(self.box, "Accounts")
        for account in accounts:
            name = names.get(account.account_id, "Account")
            row(group, name, "\n".join([account.state_reason or account.state.name.title(), *account.warnings]))
            for event in account.breaker_events:
                def decide(accept, e=event, n=name):
                    choice = sb.BreakerResolution.ACCEPT if accept else sb.BreakerResolution.KEEP
                    confirm(self.win, "Apply Disappearances?" if accept else "Keep Watching?",
                            f"{e.disappeared:,} messages disappeared from {n}.",
                            "Apply" if accept else "Keep", lambda: self.perform(self.core.resolve_breaker_event(
                                sb.CancelToken(), key(), e.event_id, choice)), accept)
                item = row(group, f"{event.disappeared:,} missing messages", stamp(event.detected_at_ms),
                           "Keep", lambda f=decide: f(False))
                apply = button("Apply…", lambda f=decide: f(True))
                apply.set_valign(Gtk.Align.CENTER)
                item.add_suffix(apply)
        self.box.append(button("Retry Connections", lambda: self.perform(self.core.retry_connections())))
        self.intents = section(self.box, "Pending Changes")
        self.recovery = section(self.box, "Recovery")
        self.changes(sb.IntentAnchor.TOP())
        self.recover(sb.RecoveryAnchor.TOP())
        self.box.append(button("Save Diagnostics…", lambda: choose(
            self.win, "Save Diagnostics", self.diagnostics, save_name="Sweetbriar.json")))

    def changes(self, anchor):
        group = self.intents

        def display(page):
            if not page.rows:
                row(group, "No Pending Changes")
            for item in page.rows:
                def decide(release, intent=item):
                    method = self.core.release_intents if release else self.core.cancel_intents
                    confirm(self.win, "Retry Pending Change?" if release else "Cancel Pending Change?",
                            "Retrying can change mail on the server." if release else "This action cannot be undone.",
                            "Retry" if release else "Cancel Change",
                            lambda: self.perform(method(sb.CancelToken(), key(), [intent.intent_id])), True)
                entry = row(group, item.kind.name.replace("_", " ").title(),
                            item.last_error or item.state.name.title(), "Cancel…", lambda f=decide: f(False))
                retry = button("Retry…", lambda f=decide: f(True))
                retry.set_valign(Gtk.Align.CENTER)
                entry.add_suffix(retry)
            if page.has_more:
                more = row(group, "Older Changes", action="Load", callback=lambda: (
                    group.remove(more), self.changes(sb.IntentAnchor.AFTER(page.after))))
        filters = sb.IntentFilter(account_id=None, state=None)
        self.win.run(self.core.intents(sb.CancelToken(), filters, anchor, 40), display)

    def recover(self, anchor):
        group = self.recovery

        def display(page):
            if not page.rows:
                row(group, "No Recovered Messages")
            for item in page.rows:
                def save(mid=item.message_id):
                    from reader import export
                    choose(self.win, "Save Recovered Message", lambda path: self.win.run(
                        export(self.core, mid, None, path), lambda _: self.win.toast("Message saved")),
                           save_name="Recovered.eml")
                row(group, item.mailbox_name, stamp(item.last_seen_at_ms), "Save…", save)
            if page.has_more:
                more = row(group, "More Messages", action="Load", callback=lambda: (
                    group.remove(more), self.recover(sb.RecoveryAnchor.AFTER(page.after))))
        self.win.run(self.core.recovery(sb.CancelToken(), None, anchor, 40), display)

    def diagnostics(self, path):
        async def write():
            text = await self.core.diagnostics_package(sb.CancelToken(), "0.1.1", platform.release())
            Gio.File.new_for_path(path).replace_contents(text.encode(), None, False, Gio.FileCreateFlags.PRIVATE)
        self.win.run(write(), lambda _: self.win.toast("Diagnostics saved"))
