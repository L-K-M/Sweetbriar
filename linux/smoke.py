"""Run in a private dbus-run-session under xvfb-run, alongside main.py."""
import os
from pathlib import Path
import tempfile
import sys

from main import Activity, App, Backups, GLib, Gtk, Import, Preferences
from accounts import AccountsPanel, GraphSetup, ImapSetup, ProtonSetup
from web import proton_url
import compose
import mailto


def draft_checks(win, source):
    uri = ("mailto:friend+trip@example.test?subject=Trip%0D%0Aplans&body=Ferry%0D%0A10"
           "&from=other@example.test&attach=/etc/hosts#ignored")
    assert mailto.fields(uri) == {"to": "friend+trip@example.test", "subject": "Tripplans",
                                  "body": "Ferry\n10"}
    assert mailto.fields("mailto:?cc=first&cc=second")["cc"] == "first, second"
    win.open_mailto(uri)
    while not compose._composers:
        yield
    draft = next(iter(compose._composers.values()))
    while draft.locked:
        yield
    draft.format.set_selected(1)
    draft.buffer.select_range(draft.buffer.get_start_iter(), draft.buffer.get_end_iter())
    compose.editing.enclose(draft.buffer, "**")
    assert draft.buffer.props.text == "**Ferry\n10**"
    draft.buffer.undo()
    assert draft.buffer.props.text == "Ferry\n10"
    draft._save()
    draft.subject.set_text("Trip <plans>")
    draft._attach_path(str(source))
    while draft.attaching:
        yield
    assert len(draft.attachments) == 1
    draft.window.close()
    while compose._composers:
        yield
    compose.compose(win, draft_id=draft.draft_id)
    while not compose._composers:
        yield
    draft = next(iter(compose._composers.values()))
    while draft.locked:
        yield
    assert draft.subject.get_text() == "Trip <plans>"
    assert draft.to.get_text() == "friend+trip@example.test"
    assert draft.buffer.props.text == "Ferry\n10"
    assert draft.attachments[0]["filename"] == source.name
    assert not draft._validate_send()
    draft._discard_now(close=True)
    while compose._composers:
        yield
    for panel in (compose.drafts(win), compose.out_box(win)):
        for _ in range(3):
            yield
        panel.window.close()


def uncertain_send():
    import asyncio
    from unittest.mock import Mock

    async def lost(*args):
        raise RuntimeError()

    def run(work, done, failed):
        try:
            asyncio.run(work)
        except RuntimeError as error:
            failed(error)

    draft = compose.Composer.__new__(compose.Composer)
    draft.window, draft.shell, draft.status = Mock(), Mock(), Mock()
    draft.draft_id = draft.base_revision_id = "test"
    draft.shell.run = run
    draft.shell.core.send_draft = lost
    draft.is_reply = False
    draft._set_editing = Mock()
    draft._queue_send(None, False, [])
    draft._set_editing.assert_not_called()
    draft.window.close.assert_called_once()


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
    yield from draft_checks(win, source)
    yield "done"


def check():
    failed = False

    def fail(*args):
        nonlocal failed
        failed = True
        # Python exceptions from GTK callbacks usually leave the main loop running.
        sys.__excepthook__(*args)
        if hasattr(app, "main"):
            app.main.loop.call_soon_threadsafe(app.main.loop.stop)
        app.quit()

    app = App()
    sys.excepthook = fail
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
    assert done and not failed
    app.main.worker.join(timeout=3)
    assert not app.main.worker.is_alive()


if __name__ == "__main__":
    uncertain_send()
    sign_in_checks()
    with tempfile.TemporaryDirectory() as root:
        os.environ.update(XDG_DATA_HOME=root, XDG_CACHE_HOME=root + "/cache")
        source = Path(root) / "Harbor.eml"
        source.write_text("From: Mara <mara@example.test>\nTo: Bo <bo@example.test>\n"
                          "Date: Fri, 01 Jan 2027 11:30:00 +0000\nSubject: Harbor plans\n"
                          "Message-ID: <harbor@example.test>\n\nMeet at the pier at noon.\n")
        check()
