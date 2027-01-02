"""Run in a private dbus-run-session under xvfb-run, alongside main.py."""
import os
from pathlib import Path
import tempfile
import sys

from main import Activity, App, Backups, GLib, Gtk, Import, Preferences
from accounts import AccountsPanel, GraphSetup, ImapSetup, ProtonSetup
from web import proton_url


def sign_in_checks():
    url = "ch.lkmc.sweetbriar://auth?state=a&code=b"
    assert GraphSetup.callback_code(url, "a") == "b"
    for address in (url + "&code=c", url.replace("state=a", "state=x"),
                    url.replace("auth?", "auth.example.test?")):
        try:
            GraphSetup.callback_code(address, "a")
        except ValueError:
            continue
        raise AssertionError("Unexpected redirect accepted")
    assert proton_url("https://verify.proton.me/")
    assert not proton_url("https://verify.proton.me@example.test/")
    assert not proton_url("https://verify.proton.me.example.test/")


def steps(win, source):
    while not hasattr(win, "list_content") or not win.list_content.get_child():
        yield
    importer = Import(win, str(source))
    while not hasattr(importer, "accept"):
        yield
    importer.submit()
    while not importer.dialog.get_can_close():
        yield
    assert "1 imported" in importer.status.get_text(), importer.status.get_text()
    importer.dialog.close()
    while not win.page or not win.page.rows:
        yield
    assert win.page.rows[0].subject == "Harbor plans"
    win.select(win.page.rows[0])
    while not isinstance(win.reader.get_child(), Gtk.ScrolledWindow):
        yield
    body = win.reader.get_child().get_child()
    while not isinstance(body, Gtk.TextView):
        body = body.get_last_child()
    assert "Meet at the pier" in body.get_buffer().props.text
    for _ in range(10):
        yield
    win.search.set_text("Harbor")
    while not win.page or not win.page.search or not win.page.rows:
        yield
    assert win.page.rows[0].subject == "Harbor plans"
    win.search.set_text("mountain")
    while not win.page or not win.page.search or win.page.rows:
        yield
    win.clear_search()
    while not win.page or not win.page.rows:
        yield
    panel = AccountsPanel(win)
    while panel.status.get_parent():
        yield
    assert panel.children[panel.accounts_group]
    panel.dialog.close()
    for setup in (ImapSetup, ProtonSetup, GraphSetup):
        form = setup(win)
        if setup is ImapSetup:
            form.submit_now()
            assert form.error.get_visible()
        yield
        form.win_dialog.close()
        for _ in range(3):
            yield
    for cls in (Preferences, Activity, Backups):
        dialog = cls(win, cls.__name__)
        while not dialog.box.get_first_child():
            yield
        if cls == Backups:
            outcomes = []
            dialog.perform(dialog.copy(), outcomes.append)
            while not dialog.box.get_sensitive():
                yield
            assert outcomes[0].is_complete()
        dialog.dialog.close()
        for _ in range(4):
            yield
    yield "done"


def check():
    app = App()
    app.register()
    app.activate()
    actions = steps(app.main, source)
    done = False

    def tick():
        nonlocal done
        try:
            if next(actions) == "done":
                done = True
                app.main.close()
                return False
        except StopIteration:
            done = True
            return False
        return True

    GLib.timeout_add(100, tick)
    app.run([sys.argv[0]])
    assert done
    app.main.worker.join(timeout=3)
    assert not app.main.worker.is_alive()


if __name__ == "__main__":
    sign_in_checks()
    with tempfile.TemporaryDirectory() as root:
        os.environ.update(XDG_DATA_HOME=root, XDG_CACHE_HOME=root + "/cache")
        source = Path(root) / "Harbor.eml"
        source.write_text("From: Mara <mara@example.test>\nTo: Bo <bo@example.test>\n"
                          "Date: Fri, 01 Jan 2027 11:30:00 +0000\nSubject: Harbor plans\n"
                          "Message-ID: <harbor@example.test>\n\nMeet at the pier at noon.\n")
        check()
