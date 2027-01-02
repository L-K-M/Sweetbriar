"""Searchable commands and filing for a captured set of occurrences."""
import unicodedata

from gi.repository import Adw, Gdk, Gtk

import sb_ffi as sb
import desktop
from ui import column, icon, key, line, scroll, toolbar


def fold(text):
    return "".join(ch for ch in unicodedata.normalize("NFKD", text.casefold())
                   if not unicodedata.combining(ch))


def palette(win, title, choices):
    dialog = Adw.Dialog(title=title, content_width=530, content_height=510)
    content = column(10, 12)
    search = Gtk.SearchEntry(placeholder_text="Search")
    content.append(search)
    rows = Gtk.ListBox(css_classes=["boxed-list"])
    content.append(scroll(rows))
    dialog.set_child(toolbar(title, content)[0])

    def update(*_):
        terms = fold(search.get_text()).split()
        rows.remove_all()
        ranking = []
        for label, detail, action in choices:
            text = fold(label + " " + detail)
            if all(word in text for word in terms):
                prefix = all(any(term.startswith(word) for term in text.split()) for word in terms)
                ranking.append((not prefix, label, detail, action))

        for _, label, detail, action in sorted(ranking, key=lambda item: item[0]):
            row = Adw.ActionRow(title=label, subtitle=detail, use_markup=False, activatable=True)
            row.invoke = action
            rows.append(row)
        rows.select_row(rows.get_row_at_index(0))

    def activate(_, row):
        if row:
            dialog.close()
            row.invoke()

    def navigate(_, symbol, code, state):
        row = rows.get_selected_row()
        if symbol == Gdk.KEY_Escape:
            dialog.close()
            return True
        if row and symbol in (Gdk.KEY_Up, Gdk.KEY_Down):
            new = rows.get_row_at_index(row.get_index() + (1 if symbol == Gdk.KEY_Down else -1))
            if new:
                rows.select_row(new)
                rows.get_adjustment().clamp_page(new.get_allocation().y,
                                                new.get_allocation().y + new.get_height())
            return True
        return False

    controller = Gtk.EventControllerKey()
    controller.connect("key-pressed", navigate)
    search.add_controller(controller)
    search.connect("changed", update)
    search.connect("activate", lambda _: activate(None, rows.get_selected_row()))
    rows.connect("row-activated", activate)
    update()
    dialog.present(win)
    search.grab_focus()
    return dialog


def commands(win):
    entries = []
    for row in win.sidebar:
        if hasattr(row, "activate_mail"):
            entries.append((row.get_tooltip_text(), getattr(row, "group", "Mailboxes"), row.activate_mail))
    for name, label in (
        ("compose", "New Message"), ("import", "Import Mail"), ("folder", "Import Folder"),
        ("strands", "Separate Accounts"), ("search", "Search Mail"), ("save-view", "Save Search"), ("refresh", "Check for New Mail"),
        ("add-account", "Add Account"), ("accounts", "Accounts"), ("activity", "Activity"),
        ("backups", "Backups"), ("preferences", "Preferences"), ("sidebar", "Toggle Sidebar"),
        ("open-message", "Open in New Window"), ("bulk", "Select Messages"),
        ("move", "Move to Folder"), ("trash", "Move to Trash"), ("archive", "Archive"),
        ("shortcuts", "Keyboard Shortcuts"), ("about", "About Sweetbriar"),
    ):
        if name in ("open-message", "move", "trash", "archive") and not win.selected:
            continue
        action = win.lookup_action(name)
        if action and action.get_enabled():
            entries.append((label, "Commands", lambda a=action: a.activate(None)))
    return palette(win, "Go to or Run", entries)


def shortcuts(win):
    group = Adw.PreferencesGroup()
    for name, keys in (
        ("Send Message", "Ctrl+Enter"), ("Save Draft", "Ctrl+S"), ("Undo Send", "Esc"),
        ("Larger Text", "Ctrl++"), ("Smaller Text", "Ctrl+−"), ("Reset Text Size", "Ctrl+0"),
        ("Separate Accounts", "Ctrl+Alt+S"), ("New Message", "Ctrl+N"), ("Drafts", "Ctrl+D"), ("Open in New Window", "Ctrl+O"),
        ("Search Mail", "Ctrl+F"), ("Go to or Run", "Ctrl+K"), ("Toggle Sidebar", "F9"),
        ("Import Mail", "Ctrl+I"), ("Check for New Mail", "F5"), ("Activity", "Ctrl+."),
        ("Move to Folder", "Ctrl+Shift+M"), ("Archive", "Ctrl+E"), ("Move to Trash", "Ctrl+Delete"),
        ("Preferences", "Ctrl+,"), ("Close Window", "Ctrl+W"), ("Keyboard Shortcuts", "Ctrl+?"),
    ):
        row = Adw.ActionRow(title=name)
        row.add_suffix(Gtk.Label(label=keys, css_classes=["dim-label"]))
        group.add(row)
    dialog = Adw.Dialog(title="Keyboard Shortcuts", content_width=460, content_height=550)
    dialog.set_child(toolbar("Keyboard Shortcuts", scroll(group))[0])
    dialog.present(win)


class Filing:
    def __init__(self, win):
        self.win = win
        self.active = False
        self.last_undo = None
        self.toolbar = Gtk.Box(spacing=2, css_classes=["toolbar"], visible=False)
        self.count = line("0")
        self.toolbar.append(self.count)
        for symbol, tip, action in (
            ("mail-read-symbolic", "Mark Read", "read"), ("mail-unread-symbolic", "Mark Unread", "unread"),
            ("starred-symbolic", "Star", "star"), ("non-starred-symbolic", "Remove Star", "unstar"),
            ("folder-symbolic", "Move to Folder", "move"), ("user-trash-symbolic", "Move to Trash", "trash"),
        ):
            control = icon(symbol, tip, lambda a=action: self.apply(a))
            control.flag_action = action not in ("move", "trash")
            self.toolbar.append(control)
        self.toolbar.append(icon("window-close-symbolic", "End Selection", self.end))
        win.rows.connect("selected-rows-changed", self.changed)

    def undo(self):
        if not self.last_undo:
            return
        token, self.last_undo = self.last_undo, None
        self.win.lookup_action("undo-filing").set_enabled(False)
        self.win.run(self.win.core.undo(sb.CancelToken(), key(), token), lambda _: self.win.refresh())

    def changed(self, rows):
        if self.active:
            chosen = self.targets()
            self.count.set_text(str(len(chosen)))
            flags = {item.account_id for item in chosen}
            for control in self.toolbar:
                if getattr(control, "flag_action", False):
                    control.set_sensitive(len(flags) == 1 and flags <= self.win.flag_accounts)

    def toggle(self):
        if self.active:
            self.end()
            return
        self.win.empty_reader()
        self.active = True
        self.win.rows.set_selection_mode(Gtk.SelectionMode.MULTIPLE)
        self.win.rows.unselect_all()
        self.changed(self.win.rows)
        self.toolbar.set_visible(True)

    def end(self):
        if not self.active:
            return
        self.active = False
        self.win.rows.set_selection_mode(Gtk.SelectionMode.SINGLE)
        self.toolbar.set_visible(False)

    def targets(self):
        if self.active:
            return [row.item for row in self.win.rows.get_selected_rows()]
        return [self.win.selected] if self.win.selected else []

    def apply(self, action, target=None, items=None):
        win = self.win
        core = win.core
        if items is None:
            items = self.targets()
        if not items:
            win.toast("Select a message first")
            return
        if len(items) > 1000:
            win.toast("Choose up to 1,000 messages at a time")
            return
        selection = sb.MessageSelection.OCCURRENCE_IDS([item.occurrence_id for item in items])
        token = sb.CancelToken()
        if action == "trash":
            operation = core.delete_to_trash(token, key(), selection)
        elif action in ("read", "unread", "star", "unstar"):
            flag = "\\Seen" if action in ("read", "unread") else "\\Flagged"
            add = action in ("read", "star")
            operation = core.set_flags(token, key(), selection, [flag] if add else [], [] if add else [flag])
        else:
            accounts = {item.account_id for item in items}
            if len(accounts) != 1:
                win.toast("Choose messages from one account")
                return
            destinations = [box for box in win.mailboxes if box.account_id in accounts
                            and box.role not in (sb.MailboxRole.DRAFTS, sb.MailboxRole.SENT)
                            and box.kind in (sb.MailboxKind.FOLDER, sb.MailboxKind.LABEL)]
            if action == "archive":
                target = next((box for box in destinations if box.takes_archived), None)
                if not target:
                    win.toast("Choose an Archive folder in Accounts first")
                    return
            if not target:
                choices = []
                request = win.request
                for box in desktop.ordered(win, destinations):
                    label = box.kind == sb.MailboxKind.LABEL
                    def invoke(b=box):
                        if win.request != request:
                            win.toast("Mail changed. Select the messages again.")
                            return
                        self.apply("move", b, items)
                    choices.append((box.name, "Add Label" if label else "Move to Folder", invoke))
                if not choices:
                    win.toast("There are no filing destinations for this account")
                    return
                palette(win, "Move to Folder or Add Label", choices)
                return
            if target not in destinations:
                win.toast("Choose a folder or label from the same account")
                return
            method = core.add_label if target.kind == sb.MailboxKind.LABEL else core.move_messages
            operation = method(token, key(), selection, target.mailbox_id)

        def done(undo):
            if target and action == "move":
                desktop.recent(win, target)
            self.end()
            if win.selected and win.selected in items and action in ("archive", "trash", "move"):
                win.empty_reader()
            win.refresh()
            toast = Adw.Toast(title="Mail updated")
            self.last_undo = undo
            win.lookup_action("undo-filing").set_enabled(bool(undo))
            if undo:
                toast.set_button_label("Undo")
                toast.connect("button-clicked", lambda _: self.undo() if undo == self.last_undo else None)
            win.overlay.add_toast(toast)
        win.run(operation, done)

    def drag(self, row):
        source = Gtk.DragSource(actions=Gdk.DragAction.MOVE | Gdk.DragAction.COPY)
        def prepare(*_):
            self.drag_token = key()
            self.dragged = self.targets() if self.active and row.is_selected() else [row.item]
            self.request = self.win.request
            return Gdk.ContentProvider.new_for_value(self.drag_token)
        def clear(*_):
            self.drag_token = None
            self.dragged = []
        source.connect("prepare", prepare)
        source.connect("drag-end", clear)
        row.add_controller(source)

    def destination(self, row, mailbox):
        action = Gdk.DragAction.COPY if mailbox.kind == sb.MailboxKind.LABEL else Gdk.DragAction.MOVE
        target = Gtk.DropTarget.new(str, action)
        def drop(_, value, x, y):
            if not value or value != getattr(self, "drag_token", None) or self.request != self.win.request:
                return False
            self.apply("move", mailbox, self.dragged)
            return True
        target.connect("drop", drop)
        row.add_controller(target)
