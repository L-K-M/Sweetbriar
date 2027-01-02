"""Sweetbriar for GNOME. GTK owns the main thread, asyncio polls UniFFI."""
import asyncio
import sys
import threading
import time
from datetime import datetime

from ui import (Adw, Gio, GLib, Gtk, button, choose, column, confirm, icon,
                key, line, menu_button, scroll, toolbar)
import sb_ffi as sb
import compose
import commands
import desktop
import delivery
import edit_files
import mailto
from importer import Import
from accounts import accounts, add_account
from archive import Activity, Backups, Preferences
from reader import MessageWindow, read, render


def date_label(milliseconds):
    try:
        date = datetime.fromtimestamp(milliseconds / 1000)
    except (ValueError, OverflowError, OSError):
        return ""
    return date.strftime("%H:%M" if date.date() == datetime.now().date() else "%x")


def message_row(item):
    box = column(3, 12)
    top = Gtk.Box(spacing=6)
    if item.unread:
        top.append(Gtk.Image(icon_name="mail-unread-symbolic", tooltip_text="Unread",
                             css_classes=["accent"]))
    sender = line(item.sender or "Unknown Sender", "heading" if item.unread else "body")
    sender.set_hexpand(True)
    top.append(sender)
    if item.has_attachments:
        top.append(Gtk.Image(icon_name="mail-attachment-symbolic", tooltip_text="Attachments"))
    if item.flagged:
        top.append(Gtk.Image(icon_name="starred-symbolic", tooltip_text="Starred"))
    top.append(line(date_label(item.sort_date), "caption", "dim-label"))
    box.append(top)
    box.append(line(item.subject or "(No subject)"))
    box.append(line(" ".join(item.snippet.split()), "dim-label"))
    row = Gtk.ListBoxRow(child=box)
    row.item = item
    return row


class Window(Adw.ApplicationWindow):
    def __init__(self, app):
        super().__init__(application=app, title="Sweetbriar", default_width=1160, default_height=750)
        self.loop = asyncio.new_event_loop()
        self.worker = threading.Thread(target=self.loop.run_forever)
        self.worker.start()
        self.closing = False
        self.delivery = None
        self.core = self.page = self.selected = self.spec = None
        self.settings = {}
        self.text_size = desktop.TextSize(self)
        self.request = self.sidebar_request = self.read_request = 0
        self.watch = None
        self.mailboxes = []
        self.pending_links = []
        self.detached = {}
        self.badge_style = Gtk.CssProvider()
        self.overlay = Adw.ToastOverlay()
        self.set_content(self.overlay)
        self.overlay.set_child(Adw.StatusPage(title="Opening Mail", child=Gtk.Spinner(spinning=True)))
        self.connect("close-request", self.close_requested)
        try:
            config = sb.platform_default_config()
        except Exception as error:
            self.open_error(error)
        else:
            self.run(sb.open_core(sb.CancelToken(), config), self.ready, self.open_error)

    def run(self, coroutine, done=lambda result: None, failed=None):
        def finish(future):
            try:
                result = future.result()
            except Exception as error:
                GLib.idle_add(deliver, failed or self.error, error)
            else:
                GLib.idle_add(deliver, done, result)

        def deliver(callback, value):
            if not self.closing:
                callback(value)
            return GLib.SOURCE_REMOVE

        asyncio.run_coroutine_threadsafe(coroutine, self.loop).add_done_callback(finish)

    def close_requested(self, *_):
        if not self.delivery:
            return not hasattr(self, "open_failed")
        if not self.closing:
            if self.get_visible_dialog() and not self.get_visible_dialog().get_can_close():
                return True
            for child in self.get_application().get_windows():
                if child != self:
                    child.present()
                    self.toast("Close the other windows first")
                    return True
            if not self.delivery.approved:
                self.delivery.request()
                return True
            self.closing = True
            if hasattr(self, "network_signal"):
                Gio.NetworkMonitor.get_default().disconnect(self.network_signal)
                self.notifications.cancel()
            self.set_sensitive(False)
            if self.watch:
                self.watch.cancel()
            future = asyncio.run_coroutine_threadsafe(self.core.shutdown(), self.loop)
            future.add_done_callback(lambda f: GLib.idle_add(self.closed, f))
        return True

    def closed(self, future):
        if future.exception():
            self.closing = False
            self.set_sensitive(True)
            self.error(future.exception())
        else:
            Gtk.StyleContext.remove_provider_for_display(self.get_display(), self.badge_style)
            self.delivery.stop()
            self.text_size.close()
            Adw.StyleManager.get_default().disconnect(self.mode_signal)
            self.destroy()
            self.loop.call_soon_threadsafe(self.loop.stop)

    def open_error(self, error):
        self.open_failed = True
        self.overlay.set_child(Adw.StatusPage(title="Could Not Open Mail",
                               description="Check that the archive is writable and no other copy is running.",
                               icon_name="dialog-error-symbolic"))
        self.error(error)
        self.loop.call_soon_threadsafe(self.loop.stop)

    def toast(self, text):
        self.overlay.add_toast(Adw.Toast(title=text, use_markup=False))

    def error(self, error):
        if isinstance(error, sb.CoreError.Cancelled):
            return
        if isinstance(error, sb.CoreError.InvalidInput):
            detail = error.message
        elif isinstance(error, sb.CoreError.SearchParse):
            detail = f"Check the search near character {error.start + 1}."
        elif isinstance(error, sb.CoreError.Locked):
            detail = "Close the other copy of Sweetbriar and try again."
        else:
            detail = f"{type(error).__name__}. Check the archive and account status, then try again."
        dialog = Adw.AlertDialog(heading="Could Not Complete Action", body=detail)
        dialog.add_response("close", "Close")
        dialog.present(self)

    def action(self, name, callback, *shortcuts):
        action = Gio.SimpleAction.new(name, None)
        action.connect("activate", lambda *_: callback())
        self.add_action(action)
        self.get_application().set_accels_for_action("win." + name, shortcuts)

    def ready(self, core):
        self.core = core
        try:
            edit_files.sweep()
        except OSError:
            self.toast("Could not check for temporary drafts left by an external editor")
        Gtk.StyleContext.add_provider_for_display(self.get_display(), self.badge_style,
                                                  Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)
        self.mode_signal = Adw.StyleManager.get_default().connect("notify::dark", lambda *_: self.refresh())
        self.action("larger", lambda: self.resize_text(1), "<Control>plus", "<Control>equal")
        self.action("smaller", lambda: self.resize_text(-1), "<Control>minus")
        self.action("reset-size", lambda: self.resize_text(0), "<Control>0")
        self.action("compose", lambda: compose.compose(self), "<Control>n")
        self.action("drafts", lambda: compose.drafts(self), "<Control>d")
        self.action("outbox", lambda: compose.out_box(self))
        self.action("open-message", self.open_message, "<Control>o")
        self.action("commands", lambda: commands.commands(self), "<Control>k")
        self.action("shortcuts", lambda: commands.shortcuts(self), "<Control>question")
        self.action("bulk", lambda: self.filing.toggle())
        self.action("move", lambda: self.filing.apply("move"), "<Control><Shift>m")
        self.action("archive", lambda: self.filing.apply("archive"), "<Control>e")
        self.action("trash", self.trash, "<Control>Delete")
        self.action("import", lambda: self.start_import(False), "<Control>i")
        self.action("folder", lambda: self.start_import(True))
        self.action("search", self.search_focus, "<Control>f")
        self.action("refresh", lambda: self.run(core.check_for_new_mail(), lambda _: self.refresh()),
                    "<Control>r", "F5")
        self.action("close", self.close, "<Control>w", "<Control>q")
        self.action("save-view", self.save_view)
        self.lookup_action("save-view").set_enabled(False)
        self.action("coverage", self.show_coverage)
        self.lookup_action("coverage").set_enabled(False)
        self.action("about", self.about)
        self.action("accounts", lambda: accounts(self))
        self.action("add-account", lambda: add_account(self))
        self.action("preferences", lambda: Preferences(self, "Preferences"), "<Control>comma")
        self.action("backups", lambda: Backups(self, "Backups"))
        self.action("activity", lambda: Activity(self, "Activity"), "<Control>period")
        self.action("mark-all", self.mark_all)
        self.action("sort", self.toggle_sort)
        self.action("scope", self.toggle_scope)
        self.lookup_action("scope").set_enabled(False)
        self.sidebar = Gtk.ListBox(css_classes=["navigation-sidebar"])
        self.sidebar.connect("row-activated", lambda _, row: row.activate_mail())
        side, bar = toolbar("Sweetbriar", scroll(self.sidebar))
        bar.pack_end(menu_button([("Add Account…", "add-account"), ("Accounts", "accounts"),
                                  ("Import Mail…", "import"), ("Import Folder…", "folder"),
                                  ("Check for New Mail", "refresh"), ("Activity", "activity"),
                                  ("Backups", "backups"), ("Preferences", "preferences"),
                                  ("Go to or Run…", "commands"), ("Keyboard Shortcuts", "shortcuts"),
                                  ("About Sweetbriar", "about")]))
        self.rows = Gtk.ListBox(show_separators=True)
        self.filing = commands.Filing(self)
        self.action("undo-filing", self.filing.undo)
        self.lookup_action("undo-filing").set_enabled(False)
        self.rows.connect("row-activated", lambda _, row: None if self.filing.active else self.select(row.item))
        self.listing = column()
        self.search = Gtk.SearchEntry(placeholder_text="Search mail", hexpand=True)
        self.parsing = None
        self.query_text = None
        self.search.connect("changed", self.edited_query)
        self.search.connect("activate", lambda _: self.search_mail())
        self.search.connect("stop-search", lambda _: self.clear_search())
        self.search.connect("search-changed", self.changed)
        self.save = icon("bookmark-new-symbolic", "Save Search", self.save_view)
        search = Gtk.Box(spacing=4, margin_start=8, margin_end=8, margin_bottom=6)
        search.append(self.search)
        self.save.set_visible(False)
        search.append(self.save)
        self.integrity = Adw.Banner(title="The archive is read-only", button_label="Details")
        self.integrity.connect("button-clicked", lambda _: Activity(self, "Activity"))
        self.listing.append(self.integrity)
        self.listing.append(search)
        self.listing.append(self.filing.toolbar)
        self.coverage = line("", "caption", "dim-label")
        self.coverage.set_margin_start(12)
        self.listing.append(self.coverage)
        self.strands = desktop.Strands(self)
        self.list_content = Adw.Bin(vexpand=True)
        self.listing.append(self.list_content)
        self.list_scroll = scroll(self.rows)
        self.more = button("Load More", self.load_more)
        self.listing.append(self.more)
        listing, self.list_bar = toolbar("Mail", self.listing)
        self.toggle = icon("sidebar-show-symbolic", "Mailboxes", self.toggle_sidebar)
        self.list_bar.pack_start(self.toggle)
        self.list_bar.pack_end(icon("mail-message-new-symbolic", "New Message",
                                    lambda: compose.compose(self)))
        self.list_bar.pack_end(menu_button([("Select Messages", "bulk"),
                                            ("Move to Folder…", "move"), ("Archive", "archive"),
                                            ("Move to Trash", "trash"), ("Undo Filing", "undo-filing"),
                                            ("Mark All as Read…", "mark-all"),
                                            ("Separate Accounts", "strands"),
                                            ("Search Coverage", "coverage"),
                                            ("Toggle Mailbox Search", "scope"),
                                            ("Toggle Relevance Sort", "sort")],
                                           "Mailbox Options", "view-more-symbolic"))
        self.scope = sb.SearchScope.ALL()
        self.sort = sb.SearchSort.DATE
        self.action("sidebar", self.toggle_sidebar, "F9")
        self.reader = Adw.Bin()
        reader, self.reader_bar = toolbar("Message", self.reader)
        self.split = Adw.NavigationSplitView(
            sidebar=Adw.NavigationPage(title="Mail", child=listing),
            content=Adw.NavigationPage(title="Message", child=reader),
            min_sidebar_width=298, max_sidebar_width=410, sidebar_width_fraction=0.4)
        self.layout = Adw.OverlaySplitView(sidebar=side, content=self.split,
                                           min_sidebar_width=210, max_sidebar_width=280,
                                           sidebar_width_fraction=0.21)
        self.reader.add_css_class("view")
        self.set_size_request(320, 360)
        for width, widget in [(990, self.layout), (730, self.split)]:
            bp = Adw.Breakpoint.new(Adw.BreakpointCondition.parse(f"max-width: {width}sp"))
            bp.add_setter(widget, "collapsed", True)
            if widget == self.split:
                bp.add_setter(self.layout, "collapsed", True)
            self.add_breakpoint(bp)
        self.overlay.set_child(self.layout)
        self.connect("notify::is-active", lambda *_: self.run(core.set_app_active(self.is_active())))
        self.run(core.set_app_active(self.is_active()))
        self.refresh()
        self.delivery = delivery.Delivery(self)
        if getattr(self, "pending_outbox", False):
            compose.out_box(self)
        self.notifications = sb.CancelToken()
        self.run(self.monitor_health(), failed=self.error)
        self.run(self.monitor_accounts(), failed=self.error)
        self.run(self.listen(), failed=self.error)
        network = Gio.NetworkMonitor.get_default()
        self.network_signal = network.connect("network-changed", self.network_changed)
        for link in self.pending_links:
            self.open_mailto(link)
        self.pending_links.clear()

    def resize_text(self, change):
        self.text_size.resize(change)

    def open_mailto(self, uri):
        if not self.core:
            self.pending_links.append(uri)
            return
        try:
            fields = mailto.fields(uri)
        except ValueError:
            self.toast("Could not read this mail link")
            return
        compose.compose(self, fields=fields)

    def network_changed(self, monitor, online):
        if online and not self.closing:
            self.run(self.core.retry_connections())

    async def monitor_health(self):
        token = self.notifications
        sub = await self.core.subscribe_health(token)
        while not token.is_cancelled():
            health = await self.core.health(token)
            GLib.idle_add(self.integrity.set_revealed, health.integrity.is_read_only())
            await sub.next(token)

    async def monitor_accounts(self):
        token = self.notifications
        subscription = await self.core.subscribe_account_health(token)
        while not token.is_cancelled():
            await subscription.next(token)
            GLib.idle_add(self.account_changed)

    def account_changed(self):
        if not self.closing:
            self.refresh()

    async def listen(self):
        t = self.notifications
        sub = await self.core.subscribe_new_mail(t)
        while not t.is_cancelled():
            event = await sub.next(t)
            GLib.idle_add(self.arrived, event)

    def arrived(self, event):
        if self.closing:
            return
        self.refresh()
        if self.is_active():
            return

        def notify(message=None):
            notice = Gio.Notification.new("New Mail")
            if message and self.settings.get("notifications.previews") == "on":
                from reader import addresses
                notice.set_body(addresses(message.headers._from) + "\n" + (message.headers.subject or "(No subject)"))
            else:
                notice.set_body("One new message" if event.count == 1 else f"{event.count:,} new messages")
            app = self.get_application()
            notice.set_default_action_and_target("app.inbox", GLib.Variant("s", event.account_id))
            app.send_notification(event.account_id, notice)
        if event.count == 1 and event.message_ids and self.settings.get("notifications.previews") == "on":
            self.run(self.core.get_message(sb.CancelToken(), event.message_ids[0]), notify, lambda _: notify())
        else:
            notify()

    def open_message(self):
        if not self.selected:
            self.toast("Select a message first")
            return
        oid = self.selected.occurrence_id
        if oid not in self.detached:
            self.detached[oid] = MessageWindow(self, self.selected)
        self.detached[oid].present()

    def trash(self):
        focus = self.get_focus()
        if isinstance(focus, (Gtk.Editable, Gtk.TextView)):
            return
        self.filing.apply("trash")

    def mark_all(self):
        if not self.page or not self.page.rows:
            return
        page = self.page
        if any(item.account_id not in self.flag_accounts for item in page.rows):
            self.toast("Mark as Read is available for Proton and IMAP mail")
            return
        selection = sb.MessageSelection.WINDOW(page.window_id, page.generation)
        def ask(flags):
            if not flags.unread:
                self.toast("All messages are already read")
                return
            confirm(self, "Mark All as Read?", f"Mark {flags.unread:,} unread messages as read in this view.",
                    "Mark Read", lambda: self.run(self.core.set_flags(
                        sb.CancelToken(), key(), selection, ["\\Seen"], []), lambda _: self.refresh()))
        self.run(self.core.selection_flags(sb.CancelToken(), selection), ask)

    def toggle_scope(self):
        if self.scope.is_all() and getattr(self, "home", None) and self.home[1].is_mailbox():
            self.scope = sb.SearchScope.MAILBOX(self.home[1].mailbox_id)
            self.search.set_placeholder_text("Search this mailbox")
        else:
            self.scope = sb.SearchScope.ALL()
            self.search.set_placeholder_text("Search mail")
        self.search_focus()
        self.search_mail()

    def toggle_sort(self):
        self.sort = sb.SearchSort.DATE if self.sort == sb.SearchSort.RELEVANCE else sb.SearchSort.RELEVANCE
        self.search_focus()
        self.search_mail()

    def about(self):
        Adw.AboutDialog(application_name="Sweetbriar", application_icon="ch.lkmc.Sweetbriar",
                        developer_name="Sweetbriar contributors", version="0.1.1",
                        website="https://github.com/L-K-M/Sweetbriar").present(self)

    def start_import(self, folder):
        choose(self, "Import Mail", lambda path: Import(self, path), folder=folder)

    def toggle_sidebar(self):
        self.layout.set_show_sidebar(not self.layout.get_show_sidebar())

    def refresh(self):
        self.sidebar_request += 1
        request = self.sidebar_request

        async def load():
            token = sb.CancelToken()
            accounts = await self.core.accounts(token)
            groups = [(a, (await self.core.mailboxes(token, a.account_id)).mailboxes) for a in accounts]
            return (groups, await self.core.saved_views(token), await self.core.settings(token),
                    await self.core.appearance(token))

        self.run(load(), lambda data: self.rebuild(*data) if request == self.sidebar_request else None)

    def sidebar_item(self, name, symbol, callback, count=0):
        box = Gtk.Box(spacing=9, margin_start=6, margin_end=6, margin_top=7, margin_bottom=7)
        box.append(Gtk.Image(icon_name=symbol))
        title = line(name)
        title.set_hexpand(True)
        box.append(title)
        if count:
            box.append(line(str(count), "caption", "numeric"))
        row = Gtk.ListBoxRow(child=box, tooltip_text=name)
        row.activate_mail = callback
        self.sidebar.append(row)
        return row

    def rebuild(self, groups, views, settings, appearance):
        self.settings = {s.key: s.value for s in settings}
        self.inboxes = desktop.inboxes(groups)
        self.appearance = appearance
        for draft in compose._composers.values():
            draft.postmark.refresh()
        self.flag_accounts = {a.account_id for a, _ in groups if a.kind in (sb.AccountKind.IMAP, sb.AccountKind.PROTON)}
        self.sidebar.remove_all()
        self.mailboxes = []
        self.sidebar_item("Inbox", "mail-unread-symbolic",
                          lambda: self.show_mail("Inbox", sb.WindowSpec.UNIFIED(sb.MailboxRole.INBOX)))
        self.sidebar_item("Starred", "starred-symbolic",
                          lambda: self.show_mail("Starred", sb.WindowSpec.FLAGGED()))
        self.sidebar_item("Drafts", "document-edit-symbolic", lambda: compose.drafts(self))
        self.sidebar_item("Out Box", "mail-send-symbolic", lambda: compose.out_box(self))
        for view in views:
            self.sidebar_item(view.name, "user-bookmarks-symbolic",
                              lambda v=view: self.show_mail(v.name, sb.WindowSpec.VIEW(v.view_id)))
        first = None
        styles = []
        for index, (account, boxes) in enumerate(groups):
            heading = Gtk.Box(spacing=7, margin_start=6)
            look = next((a for a in appearance.accounts if a.account_id == account.account_id), None)
            if look:
                from gi.repository import Gdk
                badge = Adw.Avatar(size=24, text=look.symbol or look.monogram, show_initials=True)
                if look.logo_png:
                    try:
                        badge.set_custom_image(Gdk.Texture.new_from_bytes(GLib.Bytes.new(look.logo_png)))
                    except GLib.Error:
                        self.toast("The account logo could not be displayed")
                else:
                    colors = look.tokens.dark if Adw.StyleManager.get_default().get_dark() else look.tokens.light
                    label = f"account-{index}"
                    badge.add_css_class(label)
                    styles.append(f"avatar.{label} {{ background-color: {colors.marker_srgb}; "
                                  f"color: {colors.marker_ink_srgb}; }}")
                heading.append(badge)
            heading.append(line(account.display_name, "heading", "caption"))
            heading.set_margin_top(14)
            self.sidebar.append(Gtk.ListBoxRow(child=heading, selectable=False, activatable=False))
            for box in boxes:
                if box.gone or not box.selectable:
                    continue
                self.mailboxes.append(box)
                row = self.sidebar_item(box.name, "folder-symbolic", lambda b=box: self.show_mail(
                    b.name, sb.WindowSpec.MAILBOX(b.mailbox_id)), box.unread)
                row.group = account.display_name
                self.filing.destination(row, box)
                if first is None or box.role == sb.MailboxRole.INBOX:
                    first = row
                if self.spec and self.spec.is_mailbox() and self.spec.mailbox_id == box.mailbox_id:
                    self.sidebar.select_row(row)
        self.badge_style.load_from_string("\n".join(styles))
        if account := getattr(self, "pending_inbox", None):
            self.pending_inbox = None
            target = next((b for b in self.mailboxes if b.account_id == account
                           and b.role == sb.MailboxRole.INBOX), None)
            if target:
                self.show_mail(target.name, sb.WindowSpec.MAILBOX(target.mailbox_id))
            else:
                self.show_mail("Inbox", sb.WindowSpec.UNIFIED(sb.MailboxRole.INBOX))
        elif self.spec:
            self.open_page(self.spec)
        elif first:
            self.sidebar.select_row(first)
            first.activate_mail()
        else:
            self.empty_reader()
            self.more.set_visible(False)
            self.coverage.set_visible(False)
            self.save.set_sensitive(False)
            actions = column(8)
            start = button("Add Account…", lambda: add_account(self))
            start.add_css_class("suggested-action")
            actions.set_halign(Gtk.Align.CENTER)
            actions.append(start)
            actions.append(button("Import Mail…", lambda: self.start_import(False)))
            self.list_content.set_child(Adw.StatusPage(title="No Mail Yet", icon_name="mail-unread-symbolic",
                                        description="Connect a mailbox or import mbox and EML files.", child=actions))

    def empty_reader(self):
        self.read_request += 1
        self.selected = None
        self.reader.set_child(Adw.StatusPage(title="Select a Message", icon_name="mail-read-symbolic"))
        self.split.set_show_content(False)

    def show_mail(self, name, spec):
        self.lookup_action("scope").set_enabled(spec.is_mailbox())
        self.home = name, spec
        self.scope = sb.SearchScope.ALL()
        self.search.set_placeholder_text("Search mail")
        self.search.set_text("")
        if self.layout.get_collapsed():
            self.layout.set_show_sidebar(False)
        self.navigate(name, spec)

    def navigate(self, name, spec):
        self.empty_reader()
        self.list_bar.get_title_widget().set_title(name)
        self.list_bar.get_title_widget().set_subtitle("")
        self.open_page(spec)

    def open_page(self, spec):
        self.filing.end()
        self.request += 1
        request = self.request
        self.spec = spec
        self.lookup_action("coverage").set_enabled(False)
        can_save = (spec.is_search() and spec.spec.scope.is_all()
                    and self.query_text == self.search.get_text())
        self.save.set_visible(spec.is_search())
        self.save.set_sensitive(can_save)
        self.lookup_action("save-view").set_enabled(can_save)
        self.more.set_visible(False)
        if self.watch:
            self.watch.cancel()
        if self.page:
            self.run(self.core.close_window(self.page.window_id))
            self.page = None
        self.list_content.set_child(Gtk.Spinner(spinning=True, halign=Gtk.Align.CENTER))
        self.run(self.core.open_window(sb.CancelToken(), spec, sb.Anchor.TOP(), 75),
                 lambda page: self.loaded(page, request),
                 lambda error: self.load_error(error) if request == self.request else None)

    def load_error(self, error):
        self.list_content.set_child(Adw.StatusPage(title="Cannot Load Mail",
                                    child=button("Try Again", self.refresh)))
        self.error(error)

    def loaded(self, page, request):
        if request != self.request:
            self.run(self.core.close_window(page.window_id))
            return
        self.rows.remove_all()
        self.strands.configure(self.spec)
        self.append_page(page)
        self.list_scroll.get_vadjustment().set_value(0)
        self.coverage.set_visible(page.search is not None)
        if page.search:
            self.lookup_action("coverage").set_enabled(True)
            c = page.search.coverage
            self.coverage.set_text(f"{c.indexed:,} of {c.total_messages:,} indexed · "
                                   f"{page.search.excluded_unknown:,} unknown")
        if page.rows:
            self.list_content.set_child(self.list_scroll)
        else:
            self.list_content.set_child(Adw.StatusPage(title="No Results" if page.search else "No Mail",
                                        icon_name="system-search-symbolic" if page.search else "mail-unread-symbolic"))
        self.watch = token = sb.CancelToken()

        async def watch():
            sub = await self.core.subscribe(token, page.window_id)
            await sub.next(token)

        self.run(watch(), lambda _: self.refresh() if self.request == request else None,
                 lambda error: self.error(error) if self.request == request else None)

    def append_page(self, page):
        self.page = page
        for item in page.rows:
            row = message_row(item)
            self.filing.drag(row)
            self.strands.place(row)
            desktop.menu_for_row(self, row)
            double_click = Gtk.GestureClick()
            double_click.set_button(1)
            def clicked(_, count, x, y, mail=item):
                if count == 2 and not self.filing.active:
                    self.select(mail)
                    self.open_message()
            double_click.connect("pressed", clicked)
            row.add_controller(double_click)
            self.rows.append(row)
            if self.selected and self.selected.occurrence_id == item.occurrence_id:
                self.rows.select_row(row)
                if (self.selected.flagged, self.selected.unread) != (item.flagged, item.unread):
                    self.select(item, mark=False)
                self.selected = item
        self.more.set_visible(page.has_more_after)
        self.more.set_sensitive(True)

    def load_more(self):
        page = self.page
        self.more.set_sensitive(False)
        self.run(self.core.read_window(sb.CancelToken(), page.window_id, page.generation,
                                       sb.Anchor.AFTER(page.after), 75),
                 lambda result: self.append_page(result) if page is self.page else None,
                 lambda error: self.page_failed(error) if page is self.page else None)

    def page_failed(self, error):
        self.more.set_sensitive(True)
        if isinstance(error, sb.CoreError.ResetRequired):
            self.refresh()
        else:
            self.error(error)

    def select(self, item, mark=True):
        self.selected = item
        row = self.rows.get_row_at_index(0)
        while row:
            if row.item.occurrence_id == item.occurrence_id:
                self.rows.select_row(row)
                break
            row = row.get_next_sibling()
        self.read_request += 1
        request = self.read_request
        self.reader.set_child(Gtk.Spinner(spinning=True, halign=Gtk.Align.CENTER))
        self.split.set_show_content(True)
        def loaded(result):
            if request != self.read_request:
                return
            render(self, *result)
            mode = self.settings.get("reader.mark_read", "manual")
            if (mark and item.unread and item.account_id in self.flag_accounts
                    and result[1] is not None and mode != "manual"):
                def seen():
                    if request == self.read_request and self.is_active() and self.split.get_show_content():
                        selection = sb.MessageSelection.OCCURRENCE_IDS([item.occurrence_id])
                        self.run(self.core.set_flags(sb.CancelToken(), key(), selection, ["\\Seen"], []))
                GLib.timeout_add(1 if mode == "immediately" else int(mode)*1000, seen)

        self.run(read(self.core, item.message_id), loaded,
                 lambda error: self.reader.set_child(Adw.StatusPage(title="Message Unavailable"))
                 if request == self.read_request else None)

    def search_focus(self):
        self.split.set_show_content(False)
        self.search.grab_focus()

    def show_coverage(self):
        if not self.page or not self.page.search:
            return
        info = self.page.search
        c = info.coverage
        details = (f"{c.total_messages:,} messages in scope\n{c.headers_synced:,} headers synced\n"
                   f"{c.bodies_acquired:,} bodies downloaded\n{c.indexed:,} indexed\n"
                   f"{c.partial:,} partial · {c.pending:,} pending · {c.failed:,} failed\n"
                   f"{info.excluded_unknown:,} excluded because their content is unknown")
        confirm(self, "Search Coverage", details, "View Activity", lambda: Activity(self, "Activity"))

    def edited_query(self, *_):
        if self.parsing:
            self.parsing.cancel()
            self.parsing = None
        self.query_text = None
        self.save.set_sensitive(False)
        self.lookup_action("save-view").set_enabled(False)

    def changed(self, entry):
        if entry.get_text():
            self.search_mail()
        elif self.spec and self.spec.is_search():
            self.clear_search()

    def clear_search(self):
        self.search.set_text("")
        if getattr(self, "home", None):
            self.navigate(*self.home)
        else:
            self.show_mail("Inbox", sb.WindowSpec.UNIFIED(sb.MailboxRole.INBOX))

    def search_mail(self):
        self.edited_query()
        text = self.search.get_text()
        if not text.strip():
            return
        context = sb.ParseContext(tz=GLib.TimeZone.new_local().get_identifier(), clock=int(time.time()*1000), typing=False)

        self.parsing = token = sb.CancelToken()
        def parsed(query):
            if token is self.parsing and text == self.search.get_text():
                self.query_text = text
                spec = sb.SearchSpec(query_json=query, scope=self.scope, sort=self.sort)
                self.navigate("Search", sb.WindowSpec.SEARCH(spec))
                scope = "All mail" if self.scope.is_all() else self.home[0]
                self.list_bar.get_title_widget().set_subtitle(f"{scope} · {self.sort.name.title()}")
        def failed(error):
            if token is self.parsing:
                if isinstance(error, sb.CoreError.SearchParse):
                    self.coverage.set_text(f"Check your search near character {error.start + 1}")
                    self.coverage.set_visible(True)
                else:
                    self.error(error)
        self.run(self.core.parse_search(token, text, context), parsed, failed)

    def save_view(self):
        if not self.lookup_action("save-view").get_enabled():
            return
        entry = Gtk.Entry(placeholder_text="Name", text=self.search.get_text())
        query = self.spec.spec.query_json

        def save():
            params = sb.SavedViewParams(view_id=None, name=entry.get_text(), query_json=query,
                                        sort=sb.SavedViewSort.DATE_DESC)
            self.run(self.core.upsert_saved_view(sb.CancelToken(), key(), params), lambda _: self.refresh())
        confirm(self, "Save Search", "", "Save", save).set_extra_child(entry)


class App(Adw.Application):
    def __init__(self):
        super().__init__(application_id="ch.lkmc.Sweetbriar", flags=Gio.ApplicationFlags.HANDLES_OPEN)

        action = Gio.SimpleAction.new("inbox", GLib.VariantType.new("s"))
        action.connect("activate", self.open_inbox)
        self.add_action(action)

        outbox = Gio.SimpleAction.new("outbox", None)
        outbox.connect("activate", self.open_outbox)
        self.add_action(outbox)

    def open_outbox(self, *_):
        self.do_activate()
        if self.main.core:
            compose.out_box(self.main)
        else:
            self.main.pending_outbox = True

    def open_inbox(self, action, account):
        self.do_activate()
        win = self.main
        win.pending_inbox = account.get_string()
        if win.core:
            win.refresh()

    def do_open(self, files, count, hint):
        self.do_activate()
        for file in files:
            if file.has_uri_scheme("mailto"):
                self.main.open_mailto(file.get_uri())
            elif file.has_uri_scheme("ch.lkmc.sweetbriar"):
                pending = getattr(self.main, "graph_sign_in", None)
                if pending:
                    pending.redirect(file.get_uri())
                else:
                    self.main.toast("Start Microsoft sign-in from Accounts first")

    def do_activate(self):
        if not self.get_windows():
            self.main = Window(self)
        self.main.present()


if __name__ == "__main__":
    sys.exit(App().run(sys.argv))
