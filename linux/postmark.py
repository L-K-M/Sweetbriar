"""The sender remains visible while the core is holding a queued message."""
import time
from pathlib import Path
from datetime import datetime

import gi
from gi.repository import Adw, Gdk, GLib, Gtk, Pango

from ui import column, line


class Postmark:
    def __init__(self, composer, editor):
        self.draft = composer
        self.strike = 0
        self.duration = 1
        self.name = f"compose-{id(self)}"
        composer.window.add_css_class(self.name)
        self.style = Gtk.CssProvider()
        self.display = composer.window.get_display()
        Gtk.StyleContext.add_provider_for_display(self.display, self.style,
                                                 Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)
        self.holding = False
        self.sender = line("", "heading")
        self.sender.set_margin_start(12)
        self.sender.set_margin_end(12)
        self.sender.set_margin_top(8)
        self.sender.set_margin_bottom(8)
        self.band = Gtk.Box(css_classes=["sender-band"])
        self.band.append(self.sender)
        self.band.set_visible(False)
        self.stack = Gtk.Stack(vexpand=True, transition_duration=240)
        self.stack.add_named(editor, "editor")
        self.paper = column(18, 20)
        header_row = Gtk.Box(spacing=10)
        self.address = line("", "heading")
        self.address.set_hexpand(True)
        header_row.append(self.address)
        self.stamp = Gtk.Label(css_classes=["title-2", "stamp"])
        header_row.append(self.stamp)
        self.paper.append(header_row)
        self.paper.append(Gtk.Separator())
        self.to = Gtk.Label(xalign=0, wrap=True, wrap_mode=Pango.WrapMode.WORD_CHAR,
                            lines=3, ellipsize=Pango.EllipsizeMode.END, css_classes=["title-2"])
        self.paper.append(self.to)
        self.subject = line("")
        self.paper.append(self.subject)
        self.time = line("", "caption")
        self.paper.append(self.time)
        self.paper.add_css_class("card")
        self.paper.add_css_class("envelope")
        self.progress = Gtk.ProgressBar()
        envelope = column(12, 18)
        envelope.append(self.paper)
        envelope.append(self.progress)
        envelope.append(line("Hold Space to see the message. Press Esc to undo.", "dim-label"))
        wrap = Gtk.ScrolledWindow(hscrollbar_policy=Gtk.PolicyType.NEVER)
        wrap.set_child(Adw.Clamp(child=envelope, maximum_size=490, valign=Gtk.Align.CENTER))
        self.stack.add_named(wrap, "envelope")
        drag = Gtk.GestureDrag()
        drag.connect("drag-end", lambda _, x, y: self.undo() if y >= 60 else None)
        self.paper.add_controller(drag)
        keys = Gtk.EventControllerKey()
        keys.set_propagation_phase(Gtk.PropagationPhase.CAPTURE)
        keys.connect("key-pressed", self.pressed)
        keys.connect("key-released", self.released)
        composer.window.add_controller(keys)
        self.keys = keys
        self.active_signal = composer.window.connect("notify::is-active", lambda *_: self.cover())

    def refresh(self):
        draft = self.draft
        identity = draft._selected_identity()
        self.band.set_visible(bool(identity))
        draft.send_button.set_label("Send")
        self.style.load_from_string("")
        if not identity:
            return
        mode = draft.shell.settings.get("appearance.compose_cue", "wash")
        self.sender.set_text(f"{identity.account_name}  ·  {identity.email}")
        self.sender.set_tooltip_text(self.sender.get_text())
        self.address.set_text(identity.email)
        self.stamp.set_text(identity.email[:1].upper())
        if mode == "minimal":
            self.band.set_visible(False)
        if mode in ("wash", "strong"):
            name = identity.account_name
            draft.send_button.set_label("Send as " + (name if len(name) <= 12 else name[:11] + "…"))
        looks = getattr(draft.shell, "appearance", None)
        if not looks:
            return
        look = next((i for i in looks.identities if i.identity_id == identity.identity_id), None)
        if not look:
            return
        self.stamp.set_text(look.symbol_override or look.monogram)
        theme = Adw.StyleManager.get_default()
        if theme.get_high_contrast():
            return
        colors = look.tokens.dark if theme.get_dark() else look.tokens.light
        prefix = "." + self.name
        marker, ink = colors.marker_srgb, colors.marker_ink_srgb
        strip = f"background: {colors.strip_srgb}; color: {colors.foreground_srgb};"
        bold = f"background: {marker}; color: {ink};"
        band = bold if mode == "strong" else strip
        rules = [
            f"{prefix} .sender-band {{ {band} border-left: 4px solid {marker}; }}",
            f"{prefix} .stamp {{ {bold} padding: 12px; border-radius: 5px; }}",
            f"{prefix} .envelope {{ {strip} padding: 20px; }}",
        ]
        if mode == "wash":
            rules.append(f"{prefix} {{ background: linear-gradient({colors.wash_top_srgb},"
                         f" {colors.wash_bottom_srgb}); }}")
        self.style.load_from_string("\n".join(rules))

    def sound(self, name):
        # Mail delivery and Undo must also work on a desktop without a
        # sound server. Each recording is a bundled CC0 asset.
        if not self.draft.window.get_settings().get_property("gtk-enable-event-sounds"):
            return
        path = Path(__file__).parent / "sounds" / (name + ".ogg")
        if not path.is_file():
            return
        try:
            gi.require_version("GSound", "1.0")
            from gi.repository import GSound
            app = self.draft.window.get_application()
            if not app:
                return
            if not hasattr(app, "sounds"):
                app.sounds = GSound.Context.new()
            app.sounds.play_simple({GSound.ATTR_MEDIA_FILENAME: str(path),
                                    GSound.ATTR_CANBERRA_VOLUME: "-13"})
        except (ImportError, ValueError, GLib.Error):
            # GSound is optional. Visual status and cancellation always work.
            return

    def land(self):
        self.strike = 0
        if self.holding:
            self.sound("bookPlace3")
            self.stamp.set_opacity(1)

    def show(self, deadline):
        draft = self.draft
        self.holding = True
        self.duration = max(0.01, deadline - time.time())
        self.to.set_text(draft.to.get_text() or draft.cc.get_text() or draft.bcc.get_text())
        self.subject.set_text(draft.subject.get_text() or "(No subject)")
        self.time.set_text(datetime.now().strftime("%x   %H:%M"))
        self.stack.set_transition_type(Gtk.StackTransitionType.SLIDE_UP_DOWN)
        self.cover()
        self.sound("bookFlip3")
        if draft.window.get_settings().get_property("gtk-enable-animations"):
            self.stamp.set_opacity(0)
            self.strike = GLib.timeout_add(550, self.land)
        draft.undo_button.grab_focus()

    def tick(self, remaining):
        share = min(1.0, max(0, remaining / self.duration))
        self.progress.set_fraction(share)
        self.time.set_opacity(0.65 + 0.35 * share)

    def undo(self):
        if self.holding and self.draft.undo_button.get_sensitive():
            self.draft._undo_send()

    def restore(self):
        self.holding = False
        self.cancel_strike()
        self.sound("bookFlip2")
        self.stack.set_visible_child_name("editor")
        self.draft.body.grab_focus()

    def pressed(self, _, symbol, code, state):
        draft = self.draft
        if draft.window.get_visible_dialog():
            return False
        modifiers = state & Gtk.accelerator_get_default_mod_mask()
        ctrl = Gdk.ModifierType.CONTROL_MASK
        if self.holding:
            if symbol == Gdk.KEY_Escape or (symbol == Gdk.KEY_z and modifiers == ctrl):
                self.undo()
                return True
            if symbol == Gdk.KEY_space and not modifiers:
                self.stack.set_visible_child_name("editor")
                return True
        elif modifiers == ctrl and symbol == Gdk.KEY_s:
            if not draft.locked:
                draft._save()
            return True
        elif modifiers == ctrl and symbol == Gdk.KEY_w:
            draft.window.close()
            return True
        elif modifiers == ctrl and symbol == Gdk.KEY_Return:
            if draft.send_button.get_sensitive():
                draft._send_now()
            return True
        return False

    def released(self, _, symbol, code, state):
        if symbol == Gdk.KEY_space:
            self.cover()

    def cover(self):
        if self.holding:
            self.stack.set_visible_child_name("envelope")

    def cancel_strike(self):
        if self.strike:
            GLib.source_remove(self.strike)
            self.strike = 0
        self.stamp.set_opacity(1)

    def dispose(self):
        self.cancel_strike()
        window = self.draft.window
        window.disconnect(self.active_signal)
        window.remove_controller(self.keys)
        window.remove_css_class(self.name)
        Gtk.StyleContext.remove_provider_for_display(self.display, self.style)
