"""Desktop controls shared by the unified list and reader windows."""
from gi.repository import Adw, Gdk, Gio, GLib, Gtk, Pango

import sb_ffi as sb
from ui import button, column, key


def inboxes(groups):
    return {a.account_id: a.display_name for a, boxes in groups if any(
        b.role == sb.MailboxRole.INBOX and not b.gone and b.selectable for b in boxes)}


class Strands:
    """Keep the same ordered rows, selection and drag sources in both layouts."""
    def __init__(self, win):
        self.win = win
        self.separate = False
        self.accounts = {}
        self.headers = Gtk.Box(homogeneous=True)
        self.headers.set_visible(False)
        win.listing.append(self.headers)
        win.action("strands", lambda: self.toggle(not self.separate), "<Control><Alt>s")
        zoom = Gtk.GestureZoom()
        zoom.connect("scale-changed", lambda gesture, scale: self.pinch(scale))
        win.rows.add_controller(zoom)
        keys = Gtk.EventControllerKey()
        keys.connect("key-pressed", self.move)
        keys.set_propagation_phase(Gtk.PropagationPhase.CAPTURE)
        win.rows.add_controller(keys)

    def pinch(self, factor):
        if (not self.separate and factor >= 1.35) or (self.separate and factor <= 0.74):
            self.toggle(factor > 1)

    def configure(self, spec):
        win = self.win
        accounts = win.inboxes if spec.is_unified() and spec.role == sb.MailboxRole.INBOX else {}
        if accounts != self.accounts:
            self.accounts = accounts
            while child := self.headers.get_first_child():
                self.headers.remove(child)
            for account, name in accounts.items():
                control = button(name, lambda a=account: self.open(a))
                control.add_css_class("flat")
                control.set_tooltip_text(name)
                control.get_child().set_ellipsize(Pango.EllipsizeMode.END)
                self.headers.append(control)
        enabled = 2 <= len(accounts) <= 4
        win.lookup_action("strands").set_enabled(enabled)
        if self.separate:
            self.toggle(enabled)

    def open(self, account):
        target = next((b for b in self.win.mailboxes if b.account_id == account
                       and not b.gone and b.selectable and b.role == sb.MailboxRole.INBOX), None)
        if target:
            self.win.show_mail(self.accounts[account], sb.WindowSpec.MAILBOX(target.mailbox_id))

    def toggle(self, enabled):
        win = self.win
        if enabled and not 2 <= len(self.accounts) <= 4:
            win.toast("Open the unified inbox with two to four accounts")
            return
        width = 220 * len(self.accounts)
        if enabled and win.split.get_width() < width + (0 if win.split.get_collapsed() else 320):
            enabled = False
            win.toast("Widen the window to separate accounts")
        self.separate = enabled
        self.headers.set_visible(enabled)
        win.split.set_max_sidebar_width(max(410, width) if enabled else 410)
        win.split.set_sidebar_width_fraction(0.72 if enabled else 0.4)
        for row in win.rows:
            self.place(row)

    def place(self, row):
        start, end = 0, 1
        if self.separate and row.item.account_id in self.accounts:
            start = list(self.accounts).index(row.item.account_id)
            end = len(self.accounts)
        if getattr(row, "span", None) == (start, end):
            return
        row.span = (start, end)
        if not hasattr(row, "summary"):
            row.summary = row.get_child()
        row.set_child(None)
        if parent := row.summary.get_parent():
            parent.remove(row.summary)
        if end == 1:
            row.set_child(row.summary)
            return
        grid = Gtk.Grid(column_homogeneous=True)
        for index in range(end):
            grid.attach(row.summary if index == start else Gtk.Box(), index, 0, 1, 1)
        row.set_child(grid)

    def move(self, _, symbol, code, state):
        if not self.separate or self.win.filing.active or state & Gdk.ModifierType.CONTROL_MASK:
            return False
        row = self.win.rows.get_selected_row()
        if not row or symbol not in (Gdk.KEY_Left, Gdk.KEY_Right):
            return False
        target = row.span[0] + (1 if symbol == Gdk.KEY_Right else -1)
        choices = [r for r in self.win.rows if r.span[0] == target]
        if not choices:
            return False
        item = min(choices, key=lambda r: abs(r.get_index() - row.get_index()))
        item.grab_focus()
        self.win.select(item.item)
        return True


def menu_for_row(win, row):
    def present(x, y):
        if row.get_parent() != win.rows:
            return
        if win.filing.active and not row.is_selected():
            win.rows.select_row(row)
        items = win.filing.targets() if win.filing.active else [row.item]
        if not items:
            return
        popover = Gtk.Popover()
        popover.set_parent(row)
        rect = Gdk.Rectangle()
        rect.x, rect.y = int(x), int(y)
        rect.width = rect.height = 1
        popover.set_pointing_to(rect)
        popover.connect("closed", lambda pop: pop.unparent())
        options = column()
        popover.set_child(options)

        def add(label, fn):
            def run():
                popover.popdown()
                if row.get_parent() == win.rows:
                    fn()
            control = button(label, run)
            control.add_css_class("flat")
            control.get_child().set_xalign(0)
            options.append(control)

        if not win.filing.active:
            add("Open in New Window", lambda: (win.select(row.item), win.open_message()))
        if all(item.account_id in win.flag_accounts for item in items):
            unread = any(item.unread for item in items)
            star = all(item.flagged for item in items)
            add("Mark Read" if unread else "Mark Unread",
                lambda: win.filing.apply("read" if unread else "unread", items=items))
            add("Remove Star" if star else "Star",
                lambda: win.filing.apply("unstar" if star else "star", items=items))
        for label, operation in (("Move to Folder…", "move"), ("Archive", "archive"), ("Move to Trash", "trash")):
            add(label, lambda op=operation: win.filing.apply(op, items=items))
        popover.popup()

    click = Gtk.GestureClick(button=3)
    click.connect("pressed", lambda gesture, count, x, y: present(x, y))
    row.add_controller(click)
    keys = Gtk.EventControllerKey()
    def keypress(_, symbol, code, state):
        if symbol == Gdk.KEY_Menu or (symbol == Gdk.KEY_F10 and state & Gdk.ModifierType.SHIFT_MASK):
            present(row.get_width() / 2, row.get_height() / 2)
            return True
        return False
    keys.connect("key-pressed", keypress)
    row.add_controller(keys)


def recent(win, mailbox):
    field = "filing.recent_mailboxes"
    ids = win.settings.get(field, "").splitlines()
    ident = str(mailbox.mailbox_id)
    value = "\n".join(([ident] + [item for item in ids if item != ident])[:100])
    win.run(win.core.set_setting(sb.CancelToken(), key(), field, value),
            lambda _: win.settings.update({field: value}),
            lambda _: win.toast("Could not remember the last folder"))


def ordered(win, boxes):
    ids = win.settings.get("filing.recent_mailboxes", "").splitlines()
    indices = {item: index for index, item in enumerate(ids)}
    return sorted(boxes, key=lambda box: indices.get(str(box.mailbox_id), len(ids)))


def default_mail(win, group):
    try:
        app = Gio.DesktopAppInfo.new("ch.lkmc.Sweetbriar.desktop")
    except TypeError:
        # GLib returns NULL for an uninstalled desktop file. PyGObject
        # raises TypeError for NULL constructor results.
        return
    if not app:
        return
    scheme = "x-scheme-handler/mailto"
    row = Adw.ActionRow(title="Default Mail App", use_markup=False)
    group.add(row)
    def change():
        try:
            app.set_as_default_for_type(scheme)
        except GLib.Error:
            win.toast("Choose Sweetbriar in Settings under Default Apps")
        show()
    control = button("Set as Default", change)
    control.set_valign(Gtk.Align.CENTER)
    row.add_suffix(control)
    def show():
        current = Gio.AppInfo.get_default_for_uri_scheme("mailto")
        row.set_subtitle((current.get_display_name() or "Unknown app") if current else "None")
        control.set_sensitive(current is None or current.get_id() != app.get_id())
    show()


def single_sender(addresses):
    if len(addresses) != 1 or not addresses[0].address:
        return None
    sender = addresses[0].address.lower().strip()
    if (sender.count("@") != 1 or not all(sender.split("@")) or len(sender.encode()) > 254
            or any(c.isspace() or not c.isprintable() for c in sender)):
        return None
    return sender


class TextSize:
    """A local reading preference shared by all message windows."""
    def __init__(self, win):
        self.win = win
        self.style = Gtk.CssProvider()
        self.file = Gio.File.new_for_path(GLib.build_filenamev(
            [GLib.get_user_config_dir(), "sweetbriar", "text-size"]))
        try:
            step = int(self.file.load_contents(None)[1])
        except (GLib.Error, ValueError):
            step = 0
        Gtk.StyleContext.add_provider_for_display(win.get_display(), self.style,
                                                  Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)
        self.apply(step)

    def apply(self, step):
        self.step = min(7, max(-2, step))
        self.factor = 1.1 ** self.step
        self.style.load_from_string(f".message-text {{ font-size: {self.factor:.3f}em; }}")

    def resize(self, delta):
        self.apply(self.step + delta if delta else 0)
        try:
            parent = self.file.get_parent()
            if not parent.query_exists():
                parent.make_directory_with_parents()
            self.file.replace_contents(str(self.step).encode(), None, False, Gio.FileCreateFlags.PRIVATE)
        except GLib.Error:
            self.win.toast("Could not save the text size")

    def close(self):
        Gtk.StyleContext.remove_provider_for_display(self.win.get_display(), self.style)
