"""Run separately with WebKitGTK 6 in an isolated display and session bus."""
from unittest.mock import patch

from ui import Adw, GLib
import web


def check():
    Adw.init()
    win = Adw.Window()
    win.present()
    events = []
    with patch.object(web, "filtered") as delayed:
        web.verification_dialog(win, "https://verify.proton.me/", events.append, events.append)
    view, _, ready, failed = delayed.call_args.args
    dialog = win.get_visible_dialog()
    dialog.force_close()
    loop = GLib.MainLoop()
    GLib.timeout_add(500, loop.quit)
    loop.run()
    assert win.get_visible_dialog() is None
    failed("late error")
    assert not events
    with patch.object(view, "load_uri") as load:
        ready()
        load.assert_not_called()
    assert not view.get_settings().get_enable_webrtc()
    assert "connect-src https://verify.proton.me https://verify-api.proton.me" in view.get_default_content_security_policy()
    win.destroy()


if __name__ == "__main__":
    check()
