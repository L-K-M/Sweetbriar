"""Out Box notifications and decisions about quitting while mail is in flight."""
import time

from gi.repository import Adw, Gio, GLib

import sb_ffi as sb


def sending(box):
    state = sb.AttemptState
    return sum(row.state == state.SUBMITTING
               or (row.state == state.HELD and row.send_at_ms is None)
               or (row.state == state.QUEUED and not row.waits_for_confirmation)
               for row in box.live)


def announcements(box, started):
    for row in box.live + box.history:
        if row.missed:
            yield "missed-" + row.attempt_id, "A scheduled message wasn’t sent", "Send or cancel it in the Out Box."
        elif row.unanswered:
            yield (f"reply-{row.attempt_id}-{row.remind_at_ms}", "Nobody has replied",
                   "Review the message in the Out Box.")
        elif (row.state == sb.AttemptState.CANCELLED and row.answered_at_ms is not None
              and row.answered_at_ms >= started):
            yield ("answered-" + row.attempt_id, "A scheduled message was cancelled",
                   "Someone replied first. The message is back in Drafts.")


class Delivery:
    def __init__(self, win):
        self.win = win
        self.started = time.time() * 1000
        self.shown = set()
        self.checking = False
        self.approved = False
        self.wait = 0
        self.poll = GLib.timeout_add_seconds(60, self.check)
        self.check()

    def check(self):
        if not self.win.closing:
            self.win.run(self.win.core.out_box(sb.CancelToken()), self.announce, lambda _: None)
        return True

    def announce(self, box):
        app = self.win.get_application()
        current = set()
        for ident, title, body in announcements(box, self.started):
            current.add(ident)
            if ident not in self.shown:
                notice = Gio.Notification.new(title)
                notice.set_body(body)
                notice.set_default_action("app.outbox")
                app.send_notification(ident, notice)
        for ident in self.shown - current:
            app.withdraw_notification(ident)
        self.shown = current

    def stop(self):
        GLib.source_remove(self.poll)
        self.cancel_wait()

    def cancel_wait(self):
        if self.wait:
            GLib.source_remove(self.wait)
            self.wait = 0

    def request(self):
        if self.checking:
            return
        self.cancel_wait()
        self.checking = True

        def decide(box):
            self.checking = False
            if not box or not sending(box):
                self.quit()
                return
            prompt = Adw.AlertDialog(heading="Quit While Sending?",
                                     body="Quitting now can delay delivery until Sweetbriar opens again.")
            prompt.add_response("cancel", "Cancel")
            prompt.add_response("wait", "Quit When Sent")
            prompt.add_response("quit", "Quit Anyway")
            prompt.set_close_response("cancel")
            prompt.set_default_response("wait")
            prompt.set_response_appearance("quit", Adw.ResponseAppearance.DESTRUCTIVE)
            prompt.connect("response", self.response)
            prompt.present(self.win)

        self.win.run(self.win.core.out_box(sb.CancelToken()), decide, lambda _: decide(None))

    def quit(self):
        self.approved = True
        self.win.close()
        self.approved = False

    def response(self, _, answer):
        if answer == "quit":
            self.quit()
        elif answer == "wait":
            self.deadline = time.monotonic() + 60
            self.wait = GLib.timeout_add_seconds(1, self.retry)

    def retry(self):
        self.wait = 0
        self.checking = True
        def checked(box):
            self.checking = False
            if box and not sending(box):
                self.quit()
            elif time.monotonic() >= self.deadline:
                self.request()
            else:
                self.wait = GLib.timeout_add_seconds(1, self.retry)
        self.win.run(self.win.core.out_box(sb.CancelToken()), checked, lambda _: checked(None))
