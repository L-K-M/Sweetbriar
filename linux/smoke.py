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
import commands
import desktop
import delivery
import edit_files
import time
from types import SimpleNamespace
import account_import
import plistlib
import reading
import reader
import sb_ffi as sb


def private_copy_check():
    with tempfile.TemporaryDirectory() as parent:
        root = Path(parent)
        outside = root / "keep"
        outside.mkdir()
        (root / "draft-link").symlink_to(outside)
        live = edit_files.WorkingCopy("Private", ".txt", root)
        assert live.path.stat().st_mode & 0o777 == 0o600
        old = root / "draft-abandoned"
        old.mkdir(mode=0o700)
        (old / "Message.md").write_text("Old draft")
        edit_files.sweep(root)
        assert live.path.exists() and not old.exists() and outside.exists()
        live.cleanup()
        assert not live.path.exists()


def desktop_checks(win):
    account = win.page.rows[0].account_id
    second = account + "-other"
    original = win.inboxes
    win.inboxes = {account: "Home", second: "Work"}
    win.strands.configure(sb.WindowSpec.UNIFIED(sb.MailboxRole.INBOX))
    win.strands.toggle(True)
    row = win.rows.get_row_at_index(0)
    if win.split.get_width() >= 760:
        assert win.strands.separate and row.span == (0, 2)
    win.strands.toggle(False)
    assert row.get_child() == row.summary
    win.inboxes = original
    win.strands.configure(win.spec)
    win.resize_text(1)
    assert win.text_size.factor > 1
    win.resize_text(0)
    assert win.text_size.factor == 1
    sender = lambda a: SimpleNamespace(address=a)
    assert desktop.single_sender([sender("Home@example.TEST")]) == "home@example.test"
    assert not desktop.single_sender([sender("a@b"), sender("c@d")])
    assert not desktop.single_sender([sender("a@b\nexample")])
    state = sb.AttemptState
    box = SimpleNamespace(live=[SimpleNamespace(state=state.SUBMITTING),
                                SimpleNamespace(state=state.HELD, send_at_ms=50),
                                SimpleNamespace(state=state.QUEUED, waits_for_confirmation=True)])
    assert delivery.sending(box) == 1
    box.live = []
    box.history = [SimpleNamespace(attempt_id="test", state=state.CANCELLED, missed=False,
                                  unanswered=False, answered_at_ms=100)]
    assert not list(delivery.announcements(box, 101))
    assert list(delivery.announcements(box, 100))[0][0] == "answered-test"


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
    draft.postmark.show(time.time() + 7)
    draft.postmark.tick(3)
    assert draft.postmark.stack.get_visible_child_name() == "envelope"
    assert draft.postmark.to.get_text() == "friend+trip@example.test"
    draft.postmark.restore()
    assert draft.postmark.stack.get_visible_child_name() == "editor"
    draft.format.set_selected(1)
    draft.buffer.select_range(draft.buffer.get_start_iter(), draft.buffer.get_end_iter())
    compose.editing.enclose(draft.buffer, "**")
    assert draft.buffer.props.text == "**Ferry\n10**"
    draft.buffer.undo()
    assert draft.buffer.props.text == "Ferry\n10"
    assert compose.editing.mentions_file("Please see the attachment", None)
    assert compose.editing.mentions_file("Anbei die Karte", None)
    assert not compose.editing.mentions_file("> attached\n-- \nci-joint", None)
    draft.external_edit(launch=False)
    assert draft.external and not draft.body.get_editable()
    draft.external.path.write_text("\ufeffFerry\n12")
    draft.external.schedule(finish=True)
    while draft.external:
        yield
    assert draft.buffer.props.text == "Ferry\n12"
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
    assert not draft.send_button.get_sensitive()
    assert not draft._validate_send()
    from gi.repository import Gdk
    image = source.with_name("Test image.png")
    blue = GLib.Bytes.new(bytes([0, 136, 255, 255]))
    texture = Gdk.MemoryTexture.new(1, 1, Gdk.MemoryFormat.R8G8B8A8, blue, 4)
    image.write_bytes(texture.save_to_png_bytes().get_data())
    draft._attach_path(str(image), inline=True)
    while draft.attaching:
        yield
    assert len(draft.attachments) == 2 and "@sweetbriar.invalid)" in draft.buffer.props.text
    draft.buffer.undo()
    assert len(draft.attachments) == 1
    draft.buffer.redo()
    assert len(draft.attachments) == 2
    draft._save()
    while draft.saving:
        yield
    assert not draft.dirty and draft.revision.attachments[1].content_id
    draft.buffer.undo()
    draft._save()
    while draft.saving:
        yield
    assert not draft.dirty and len(draft.revision.attachments) == 1
    draft.buffer.redo()
    draft._save()
    while draft.saving:
        yield
    assert not draft.dirty and len(draft.revision.attachments) == 2
    draft.body.get_clipboard().set(texture)
    draft.body.emit("paste-clipboard")
    while len(draft.attachments) < 3:
        yield
    assert draft.attachments[-1]["media_type"] == "image/png"
    draft._discard_now(close=True)
    while compose._composers:
        yield
    for panel in (compose.drafts(win), compose.out_box(win)):
        for _ in range(3):
            yield
        panel.window.close()


def settings_checks():
    from account_setup import provider
    assert provider("user@aol.com")[0] == "imap.aol.com"
    data = b'''user_pref("mail.accountmanager.accounts", "account1");
    user_pref("mail.account.account1.server", "server1");
    user_pref("mail.server.server1.type", "imap");
    user_pref("mail.server.server1.userName", "example@example.test");
    user_pref("mail.server.server1.hostname", "imap.example.test");'''
    assert list(account_import.thunderbird(data))[0].port == 143
    assert list(account_import.thunderbird(data.replace(b"imap.example.test", b"127.0.0.1"))) == [None]
    backup = plistlib.dumps({"accounts": [{"type": 8, "login_name": "work@example.test"}, {"type": 3}]})
    graph, other = account_import.mailmaven(backup)
    assert graph.exchange and other is None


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
    desktop_checks(win)
    win.open_message()
    detached = win.detached[win.selected.occurrence_id]
    while not detached.reader.get_child():
        yield
    detached.close()
    assert not win.detached
    dialog = commands.commands(win)
    yield
    dialog.close()
    mid = win.selected.message_id
    results = []
    win.run(win.core.reading_document(sb.CancelToken(), mid), results.append)
    while not results:
        yield
    dialog = reading.formatted(win, results[0])
    if dialog:
        yield
        dialog.close()
    results.clear()
    win.run(reading.source(win.core, mid), results.append)
    while not results:
        yield
    assert "Subject: Harbor plans" in results[0]
    results.clear()
    win.run(reader.layout(win.core, mid), results.append)
    while not results:
        yield
    results.clear()
    win.run(win.core.get_message(sb.CancelToken(), mid), results.append)
    while not results:
        yield
    compose.compose(win, message=results[0], mode="reply")
    while not compose._composers:
        yield
    reply = next(iter(compose._composers.values()))
    while reply.locked:
        yield
    assert "mara@example.test" in reply.to.get_text()
    assert "Harbor plans" in reply.subject.get_text()
    reply._discard_now(close=True)
    while compose._composers:
        yield
    while not win.page or not win.page.rows:
        yield
    win.filing.toggle()
    win.rows.select_row(win.rows.get_row_at_index(0))
    assert len(win.filing.targets()) == 1
    win.filing.apply("trash")
    while not getattr(win.filing, "last_undo", None) or not win.page or win.page.rows:
        yield
    win.filing.undo()
    while not win.page or not win.page.rows:
        yield
    win.search.set_text("Harbor")
    while not win.page or not win.page.search or not win.page.rows:
        yield
    assert win.page.rows[0].subject == "Harbor plans"
    assert win.lookup_action("save-view").get_enabled()
    win.search.insert_text("s", -1)
    assert not win.lookup_action("save-view").get_enabled()
    win.search.set_text("mountain")
    assert not win.lookup_action("save-view").get_enabled()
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
    # A checkout has no registered desktop file. Installed builds exercise
    # the same Preferences dialog with default-mail registration available.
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
            copies = []
            win.run(win.core.list_backups(sb.CancelToken()), copies.append)
            while not copies:
                yield
            dialog.restore(copies[0][0])
            yield
            prompt = win.get_visible_dialog()
            prompt.emit("response", "accept")
            prompt.close()
            while not dialog.box.get_sensitive():
                yield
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
    def error(exception):
        raise exception
    app.main.error = error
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
    private_copy_check()
    settings_checks()
    uncertain_send()
    sign_in_checks()
    with tempfile.TemporaryDirectory() as root:
        os.environ.update(XDG_DATA_HOME=root, XDG_CONFIG_HOME=root + "/config", XDG_CACHE_HOME=root + "/cache")
        source = Path(root) / "Harbor.eml"
        source.write_text("From: Mara <mara@example.test>\nTo: Bo <bo@example.test>\n"
                          "Date: Fri, 01 Jan 2027 11:30:00 +0000\nSubject: Harbor plans\n"
                          "Message-ID: <harbor@example.test>\n\nMeet at the pier at noon.\n")
        check()
