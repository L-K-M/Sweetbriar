"""Shared native controls. Mail-derived strings are always plain text."""
import uuid

import gi

gi.require_version("Gtk", "4.0")
gi.require_version("Adw", "1")
from gi.repository import Adw, Gio, GLib, Gtk, Pango


def key():
    return str(uuid.uuid4())


def button(label, callback):
    widget = Gtk.Button(label=label)
    widget.connect("clicked", lambda _: callback())
    return widget


def icon(name, tooltip, callback):
    widget = Gtk.Button(icon_name=name, tooltip_text=tooltip)
    widget.connect("clicked", lambda _: callback())
    return widget


def confirm(parent, title, detail, action_label, callback, destructive=False):
    dialog = Adw.AlertDialog(heading=title, body=detail)
    dialog.add_response("cancel", "Cancel")
    dialog.add_response("accept", action_label)
    dialog.set_close_response("cancel")
    dialog.set_response_appearance("accept", Adw.ResponseAppearance.DESTRUCTIVE
                                   if destructive else Adw.ResponseAppearance.SUGGESTED)
    dialog.connect("response", lambda _, value: callback() if value == "accept" else None)
    dialog.present(parent)
    return dialog


def choose(parent, title, callback, folder=False, save_name=None):
    dialog = Gtk.FileDialog(title=title)
    action = "select_folder" if folder else "open"
    if save_name:
        action = "save"
        dialog.set_initial_name(save_name)

    def selected(source, result):
        try:
            path = getattr(source, action + "_finish")(result).get_path()
            if path:
                callback(path)
                return
        except GLib.Error as error:
            if error.matches(Gtk.dialog_error_quark(), Gtk.DialogError.DISMISSED):
                return
        error_dialog = Adw.AlertDialog(heading="Choose a Local File or Folder",
                                       body="Sweetbriar needs access to a local path.")
        error_dialog.add_response("close", "Close")
        error_dialog.present(parent)

    getattr(dialog, action)(parent, None, selected)


def column(gap=0, margin=0):
    return Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=gap,
                   margin_start=margin, margin_end=margin, margin_top=margin, margin_bottom=margin)


def line(text, *styles):
    return Gtk.Label(label=text, xalign=0, css_classes=list(styles),
                     ellipsize=Pango.EllipsizeMode.END, single_line_mode=True)


def scroll(child):
    return Gtk.ScrolledWindow(child=child, hscrollbar_policy=Gtk.PolicyType.NEVER, vexpand=True)


def toolbar(title, child):
    bar = Adw.HeaderBar(title_widget=Adw.WindowTitle(title=title))
    view = Adw.ToolbarView(content=child)
    view.add_top_bar(bar)
    return view, bar


def menu_button(items, tooltip="Main Menu", name="open-menu-symbolic"):
    menu = Gio.Menu()
    for label, action in items:
        menu.append(label, "win." + action)
    return Gtk.MenuButton(menu_model=menu, icon_name=name, tooltip_text=tooltip)
