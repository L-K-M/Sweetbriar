"""Native Reading View and message inspection. Interpret only core records."""
from datetime import datetime
from html import escape
from pathlib import Path
import re

from gi.repository import Adw, Gtk, Pango

import sb_ffi as sb
from ui import button, column, confirm, icon, scroll, toolbar


def date_text(value):
    if value is None:
        return ""
    try:
        return datetime.fromtimestamp(value / 1000).strftime("%x %X")
    except (OverflowError, OSError, ValueError):
        return ""


def open_link(win, address):
    if re.match(r"^https?://", address, flags=re.I):
        confirm(win, "Open Link in Browser?", address, "Open",
                lambda: Gtk.UriLauncher(uri=address).launch(win, None, None))
    elif address.lower().startswith("mailto:"):
        win.open_mailto(address)
    else:
        win.toast("This type of link is blocked")
    return True


def text_dialog(win, title, content):
    dialog = Adw.Dialog(title=title, content_width=740, content_height=640)
    view, header = toolbar(title, scroll(content))
    dialog.set_child(view)
    dialog.present(win)
    return dialog


async def source(core, mid):
    lease = await core.open_body(sb.CancelToken(), mid, sb.BodyKind.SOURCE)
    try:
        return Path(lease.file_path).read_text(errors="replace").replace("\0", "�")
    finally:
        core.release_lease(lease.lease_id)


def show_source(win, text):
    body = Gtk.TextView(editable=False, monospace=True, wrap_mode=Gtk.WrapMode.WORD_CHAR,
                        left_margin=12, right_margin=12, top_margin=12)
    body.get_buffer().set_text(text)
    return text_dialog(win, "Message Source", body)


def formatted(win, result):
    content = paragraphs(win, result)
    if content:
        return text_dialog(win, "Reading View", Adw.Clamp(child=content, maximum_size=710))


def paragraphs(win, result):
    if not result.is_supported():
        win.toast("Reading View is unavailable for this message")
        return
    content = column(12, 20)
    links = {}

    def markup(items, linked=False):
        pieces = []
        for inline in items:
            part = inline[0]
            if inline.is_text():
                pieces.append(escape(part.text))
            elif inline.is_line_break():
                pieces.append("\n")
            elif inline.is_image():
                pieces.append(escape(part.alt or "Image"))
            elif inline.is_emphasis():
                tag = "b" if part.strong else "i"
                pieces.append(f"<{tag}>" + markup(part.inlines, linked) + f"</{tag}>")
            elif inline.is_link():
                title = markup(part.inlines, True) or escape(part.destination)
                if linked:
                    pieces.append(title)
                    continue
                key = str(len(links))
                links[key] = part.destination
                pieces.append(f'<a href="{key}" title="{escape(part.destination)}">{title}</a>')
        return "".join(pieces)

    def blocks(items, depth=0):
        for block in items:
            part = block[0]
            if block.is_quote():
                blocks(part.blocks, depth + 1)
                continue
            if block.is_list():
                for item in part.items:
                    line = Gtk.Box(spacing=6)
                    line.append(Gtk.Label(label=f"{item.number}." if item.number is not None else "•"))
                    content.append(line)
                    blocks(item.blocks, depth + 1)
                continue
            label = Gtk.Label(xalign=0, wrap=True, wrap_mode=Pango.WrapMode.WORD_CHAR, selectable=True,
                              margin_start=min(depth, 4) * 12)
            if block.is_preformatted():
                label.set_text(part.text)
                label.add_css_class("monospace")
            else:
                label.set_markup(markup(part.inlines))
                label.connect("activate-link", lambda _, uri: open_link(win, links.get(uri, "")))
                if block.is_heading():
                    label.add_css_class("title-" + str(min(4, part.level.value + 1)))
            content.append(label)
    blocks(result[0].blocks)
    content.add_css_class("message-text")
    return content


def more(actions):
    menu = Gtk.Popover()
    options = column()
    for title, callback in actions:
        def activate(fn=callback):
            menu.popdown()
            fn()
        item = button(title, activate)
        item.add_css_class("flat")
        item.get_child().set_xalign(0)
        options.append(item)
    menu.set_child(options)
    return Gtk.MenuButton(icon_name="view-more-symbolic", tooltip_text="More Message Actions", popover=menu)


def find_in(body):
    search = Gtk.SearchEntry(placeholder_text="Find in message", hexpand=True)
    bar = Gtk.SearchBar()
    controls = Gtk.Box(spacing=5)
    controls.append(search)

    def find(back=False):
        text = search.get_text()
        if not text:
            return
        buf = body.get_buffer()
        begin = buf.get_end_iter() if back else buf.get_start_iter()
        selection = buf.get_selection_bounds()
        at = selection[0 if back else 1] if selection else begin

        def match(start):
            fn = start.backward_search if back else start.forward_search
            return fn(text, Gtk.TextSearchFlags.CASE_INSENSITIVE, None)
        found = match(at) or match(begin)
        if found:
            search.remove_css_class("error")
            buf.select_range(*found)
            body.scroll_to_iter(found[0], 0.1, True, 0, 0.3)
        else:
            search.add_css_class("error")
    controls.append(icon("go-up-symbolic", "Previous Match", lambda: find(True)))
    controls.append(icon("go-down-symbolic", "Next Match", find))
    search.connect("activate", lambda _: find())
    search.connect("search-changed", lambda _: find())
    bar.set_child(controls)
    bar.connect_entry(search)
    bar.set_show_close_button(True)
    return bar
