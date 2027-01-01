"""Inventory, explicit variant selection, progress and the import report."""
from gi.repository import Adw, GLib, Gtk

import sb_ffi as sb
from ui import button, column, key, scroll, toolbar


class Import:
    def __init__(self, win, path):
        self.win = win
        self.dialog = Adw.Dialog(title="Import Mail", content_width=470, content_height=400)
        self.box = column(12, 18)
        self.status = Gtk.Label(label="Checking mail…", wrap=True, xalign=0)
        self.box.append(self.status)
        self.items = column(6)
        self.box.append(self.items)
        view, bar = toolbar("Import Mail", scroll(self.box))
        self.cancel = button("Cancel", self.stop)
        self.cancel.set_sensitive(False)
        self.dialog.set_can_close(False)
        bar.pack_start(self.cancel)
        self.dialog.set_child(view)
        self.dialog.present(win)
        self.choices = {}
        win.run(win.core.start_import(sb.CancelToken(), key(), [path], sb.ImportTarget.LOCAL_ARCHIVE),
                self.started, self.error)

    def error(self, error):
        self.status.set_text("Import interrupted")
        self.dialog.set_can_close(True)
        self.win.error(error)

    def started(self, start):
        self.job = start.job_id
        self.cancel.set_sensitive(True)
        self.poll()

    def poll(self):
        self.win.run(self.win.core.import_job(sb.CancelToken(), self.job), self.update, self.error)

    def update(self, job):
        states = sb.ImportJobState
        totals = job.totals
        if job.state == states.AWAITING_CONFIRMATION:
            self.status.set_text(f"{sum(s.messages for s in job.sources):,} messages to check for duplicates")
            for source in job.sources:
                self.items.append(Gtk.Label(label=f"{source.mailbox} · {source.messages:,}", wrap=True, xalign=0))
                if source.needs_variant:
                    choice = Gtk.DropDown.new_from_strings(["Choose mbox format", "mboxo", "mboxrd"])
                    self.choices[source.ordinal] = choice
                    self.items.append(choice)
            for problem in job.problems:
                self.items.append(Gtk.Label(label=problem.detail, wrap=True, xalign=0))
            self.accept = button("Import to Local Archive", self.submit)
            self.accept.add_css_class("suggested-action")
            self.box.append(self.accept)
        elif job.state in (states.INVENTORY, states.RUNNING):
            if job.state == states.RUNNING:
                self.status.set_text(f"Checked {totals.processed:,} messages")
            GLib.timeout_add(300, self.poll)
        else:
            self.cancel.set_visible(False)
            self.dialog.set_can_close(True)
            self.status.set_text(f"{job.state.name.title()}\n{totals.imported:,} imported, "
                                 f"{totals.duplicates:,} duplicates, {totals.rejected:,} rejected")
            if job.failure:
                self.box.append(Gtk.Label(label=job.failure, wrap=True))
            if job.report_path:
                self.box.append(button("View Report", self.report))
            self.win.refresh()

    def report(self):
        def show(report):
            if report:
                text = Gtk.TextView(editable=False, wrap_mode=Gtk.WrapMode.WORD_CHAR)
                text.get_buffer().set_text(report.json)
                self.dialog.set_child(toolbar("Import Report", scroll(text))[0])
        self.win.run(self.win.core.import_report(sb.CancelToken(), self.job), show)

    def submit(self):
        variants = []
        for ordinal, choice in self.choices.items():
            if not choice.get_selected():
                choice.grab_focus()
                self.status.set_text("Choose the format used by the exporting app.")
                return
            variants.append(sb.VariantChoice(ordinal=ordinal, variant=list(sb.MboxVariant)[choice.get_selected()-1]))
        self.items.set_visible(False)
        self.accept.set_visible(False)
        self.win.run(self.win.core.confirm_import(sb.CancelToken(), key(), self.job, variants),
                     lambda _: self.poll(), self.error)

    def stop(self):
        self.cancel.set_sensitive(False)
        self.win.run(self.win.core.cancel_job(sb.CancelToken(), key(), self.job),
                     lambda _: self.dialog.force_close(), self.error)
