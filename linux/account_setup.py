"""Account setup dialogs and shared small widgets for the GNOME shell."""

import base64
import hashlib
import secrets
import uuid
from urllib.parse import parse_qsl, urlencode, urlparse

import gi

gi.require_version("Adw", "1")
gi.require_version("Gtk", "4.0")
from gi.repository import Adw, Gdk, Gio, GLib, Gtk

import sb_ffi as sb
from ui import button, scroll
from web import verification_dialog

PROVIDERS = {
    "icloud.com": ("imap.mail.me.com", "iCloud needs an app-specific password. Create one at account.apple.com.", False),
    "me.com": ("imap.mail.me.com", "iCloud needs an app-specific password. Create one at account.apple.com.", False),
    "mac.com": ("imap.mail.me.com", "iCloud needs an app-specific password. Create one at account.apple.com.", False),
    "gmail.com": ("imap.gmail.com", "Gmail needs an app password. Create one in your Google Account settings.", True),
    "googlemail.com": ("imap.gmail.com", "Gmail needs an app password. Create one in your Google Account settings.", True),
    "yahoo.com": ("imap.mail.yahoo.com", "Yahoo needs an app password. Create one in your Yahoo account security settings.", True),
    "ymail.com": ("imap.mail.yahoo.com", "Yahoo needs an app password. Create one in your Yahoo account security settings.", True),
    "rocketmail.com": ("imap.mail.yahoo.com", "Yahoo needs an app password. Create one in your Yahoo account security settings.", True),
    "aol.com": ("export.imap.aol.com", "AOL needs an app password. Create one in your AOL account security settings.", True),
    "fastmail.com": ("imap.fastmail.com", "Fastmail needs an app password. Create one in your Fastmail settings.", False),
    "fastmail.fm": ("imap.fastmail.com", "Fastmail needs an app password. Create one in your Fastmail settings.", False),
    "gmx.net": ("imap.gmx.net", "Turn on IMAP access in GMX's email settings first.", False),
    "gmx.de": ("imap.gmx.net", "Turn on IMAP access in GMX's email settings first.", False),
    "gmx.at": ("imap.gmx.net", "Turn on IMAP access in GMX's email settings first.", False),
    "gmx.ch": ("imap.gmx.net", "Turn on IMAP access in GMX's email settings first.", False),
    "gmx.com": ("imap.gmx.com", "Turn on IMAP access in GMX's email settings first.", False),
    "web.de": ("imap.web.de", "Turn on IMAP access in WEB.DE's email settings first.", False),
    "mailbox.org": ("imap.mailbox.org", None, False),
    "posteo.de": ("posteo.de", None, False),
    "posteo.net": ("posteo.de", None, False),
    "bluewin.ch": ("imaps.bluewin.ch", None, False),
    "ik.me": ("mail.infomaniak.com", "Infomaniak needs a device password. Create one in its Mail web app, under Devices.", False),
    "outlook.com": (None, "Microsoft doesn't accept a password for this address, so it can't be added here.", False),
    "hotmail.com": (None, "Microsoft doesn't accept a password for this address, so it can't be added here.", False),
    "live.com": (None, "Microsoft doesn't accept a password for this address, so it can't be added here.", False),
    "msn.com": (None, "Microsoft doesn't accept a password for this address, so it can't be added here.", False),
}

GRAPH_CLIENT = "b27154b6-7506-48c5-896c-29df2a123f97"
GRAPH_REDIRECT = "ch.lkmc.sweetbriar://auth"
GRAPH_SCOPES = "offline_access https://graph.microsoft.com/User.Read https://graph.microsoft.com/Mail.ReadWrite https://graph.microsoft.com/Mail.Send"


def key():
    return str(uuid.uuid4())


def trimmed(text):
    return text.strip()


def clean_password(text, grouped):
    squashed = text.replace(" ", "")
    return squashed if grouped and len(squashed) == 16 and squashed.isalnum() and squashed.isascii() else text


def provider(address):
    if "@" not in address:
        return None
    return PROVIDERS.get(address.rsplit("@", 1)[1].strip().lower())


def sentence(text):
    text = str(text)
    if not text:
        return text
    text = text[0].upper() + text[1:]
    return text if text.endswith(".") else text + "."


def failure_text(error):
    message = getattr(error, "message", None) or getattr(error, "reason", None) or str(error)
    return sentence(message)


def failure_field(error):
    return getattr(error, "field", None)


def dialog(parent, title, width=480):
    box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12)
    for side in ("top", "bottom", "start", "end"):
        getattr(box, f"set_margin_{side}")(18)
    view = Adw.ToolbarView()
    view.add_top_bar(Adw.HeaderBar())
    view.set_content(scroll(box))
    result = Adw.Dialog()
    result.set_title(title)
    result.set_content_width(width)
    result.set_content_height(600 if width >= 480 else 380)
    result.set_child(view)
    result.present(parent)
    return result, box


def note(text, error=False):
    label = Gtk.Label(label=text, xalign=0, wrap=True)
    label.add_css_class("error" if error else "dim-label")
    return label


def entry(title, text="", password=False):
    row = Adw.PasswordEntryRow(title=title) if password else Adw.EntryRow(title=title)
    row.set_text(text)
    return row


def action_row(title, subtitle, *controls):
    row = Adw.ActionRow(title=title, subtitle=subtitle, use_markup=False)
    if controls:
        box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6, valign=Gtk.Align.CENTER)
        for control in controls:
            box.append(control)
        row.add_suffix(box)
    return row


def footer(*controls):
    box = Gtk.Box(spacing=8, halign=Gtk.Align.END)
    for control in controls:
        box.append(control)
    return box


def dropdown(values, selected=0):
    control = Gtk.DropDown.new_from_strings(values)
    control.set_selected(selected)
    return control


def color_button(hex_color, callback):
    rgba = Gdk.RGBA()
    rgba.parse(hex_color)
    control = Gtk.ColorButton()
    control.set_rgba(rgba)
    control.connect("color-set", lambda *_: callback(control.get_rgba()))
    return control


def rgba_hex(rgba):
    return "#{:02x}{:02x}{:02x}".format(
        round(max(0, min(1, rgba.red)) * 255),
        round(max(0, min(1, rgba.green)) * 255),
        round(max(0, min(1, rgba.blue)) * 255),
    )


def run(win, work, done, error_label=None, busy=None, failed=None):
    def failure(error):
        if busy is not None:
            busy.set_sensitive(True)
        if failed is not None:
            failed(error)
        elif error_label is not None:
            error_label.set_label(failure_text(error))
            error_label.set_visible(True)
        else:
            win.toast(failure_text(error))

    win.run(work, done=done, failed=failure)


def form_rows(box, rows):
    group = Adw.PreferencesGroup()
    for row in rows:
        group.add(row)
    box.append(group)


class ImapSetup:
    def __init__(self, win):
        self.win = win
        self.key = key()
        self.sheet_host = ""
        self.win_dialog, box = dialog(win, "Add IMAP Account", 540)
        box.append(note("Sweetbriar reads and files mail on this account. To send mail, choose a Proton or Microsoft 365 account."))
        self.email = entry("Email address")
        self.password = entry("Password", password=True)
        self.provider_note = note("")
        self.username = entry("Username", "")
        self.host = entry("Server")
        self.port = entry("Port", "993")
        self.security = dropdown(["SSL/TLS", "STARTTLS"])
        self.sender = entry("Name for the address (optional)")
        self.display = entry("Account name (optional)")
        rows = (self.email, self.password, self.username, self.host, self.port, self.sender, self.display)
        for row in rows:
            focus = Gtk.EventControllerFocus()
            focus.connect("leave", lambda *_args, row=row: self.commit(row))
            row.add_controller(focus)
        form_rows(box, rows[:5])
        security_row = action_row("Security", "STARTTLS uses the standard port 143.", self.security)
        form_rows(box, [security_row])
        form_rows(box, rows[5:])
        box.append(self.provider_note)
        self.error = note("", error=True)
        self.error.set_visible(False)
        box.append(self.error)
        self.status = note("")
        box.append(self.status)
        self.submit = button("Add Account", self.submit_now)
        box.append(footer(button("Cancel", self.win_dialog.close), self.submit))
        self.security.connect("notify::selected", self.security_changed)

    def text(self, row):
        return trimmed(row.get_text())

    def commit(self, row):
        if row is not self.password:
            row.set_text(trimmed(row.get_text()))
        if row in (self.email, self.username):
            found = provider(self.text(self.email) or self.text(self.username))
            if found and found[0] and (not self.text(self.host) or self.text(self.host) == self.sheet_host):
                self.host.set_text(found[0])
                self.sheet_host = found[0]
            elif not found and self.text(self.host) == self.sheet_host:
                self.host.set_text("")
                self.sheet_host = ""
            self.provider_note.set_label((found or (None, None, False))[1] or "")
        elif row is self.password:
            found = provider(self.text(self.email) or self.text(self.username))
            self.password.set_text(clean_password(self.password.get_text(), bool(found and found[2])))

    def security_changed(self, *_args):
        tls = self.security.get_selected() == 0
        current = self.text(self.port)
        if current in {"", "993", "143"}:
            self.port.set_text("993" if tls else "143")

    def submit_now(self):
        address = self.text(self.email) or self.text(self.username)
        username = self.text(self.username) or self.text(self.email)
        missing = []
        if "@" not in address:
            missing.append("an email address")
        if not self.text(self.host):
            missing.append("the server")
        port = self.text(self.port)
        if not (port.isascii() and port.isdecimal() and len(port) <= 5 and 0 < int(port) < 65536):
            missing.append("a valid port")
        if not self.password.get_text():
            missing.append("the password")
        if missing:
            self.error.set_label("Still needed: " + ", ".join(missing) + ".")
            self.error.set_visible(True)
            return
        self.error.set_visible(False)
        self.submit.set_sensitive(False)
        self.status.set_label("Connecting to " + self.text(self.host) + "…")
        security = sb.EndpointSecurity.TLS if self.security.get_selected() == 0 else sb.EndpointSecurity.START_TLS
        identity = sb.BridgeIdentity(
            email=address,
            display_name=self.text(self.sender),
            is_default=True,
            sendable=sb.IdentitySendable.UNAVAILABLE,
        )
        params = sb.ImapAccountParams(
            display_name=self.text(self.display) or address,
            host=self.text(self.host),
            username=username,
            password=self.password.get_text().encode(),
            imap_port=int(self.port.get_text()),
            imap_security=security,
            identities=[identity],
        )

        async def work():
            return await self.win.core.add_imap_account(sb.CancelToken(), self.key, params)

        def done(_added):
            self.win.refresh()
            self.win_dialog.close()
            self.win.toast("Account added")

        run(self.win, work(), done, self.error, busy=self.submit)


class ProtonSetup:
    def __init__(self, win, account=None):
        self.win = win
        self.account = account
        self.key = key()
        self.sign_in_id = None
        self.verify_url = None
        self.step = "credentials"
        self.win_dialog, box = dialog(win, "Sign In Again" if account else "Add Proton Account", 500)
        self.intro = note("Sweetbriar talks to Proton directly. Proton doesn't officially support third-party apps, may ask you to verify that you're human, and could block this access. Your password is used to sign in and is never stored.")
        box.append(self.intro)
        self.name = entry("Name", account.display_name if account else "")
        self.username = entry("Username", (account.username or "") if account else "")
        self.password = entry("Password", password=True)
        self.code = entry("Six-digit code")
        self.mailbox = entry("Mailbox password", password=True)
        self.rows = {"credentials": [self.name, self.username, self.password], "code": [self.code], "mailbox": [self.mailbox], "verify": []}
        form_rows(box, [self.name, self.username, self.password, self.code, self.mailbox])
        if account:
            self.username.set_editable(False)
        self.error = note("", error=True)
        self.error.set_visible(False)
        box.append(self.error)
        self.continue_button = button("Sign In", self.submit)
        box.append(footer(button("Cancel", self.cancel), self.continue_button))
        self.win_dialog.connect("closed", self.abandon)
        self.show()

    def show(self):
        visible = set(self.rows[self.step])
        for row in (self.name, self.username, self.password, self.code, self.mailbox):
            row.set_visible(row in visible)
        self.intro.set_visible(self.step == "credentials")
        self.continue_button.set_label("Sign In" if self.step == "credentials" else "Open Verification…" if self.step == "verify" else "Continue")

    def cancel(self):
        self.win_dialog.close()

    def abandon(self, *_):
        sign_in_id, self.sign_in_id = self.sign_in_id, None
        if sign_in_id:
            async def work():
                await self.win.core.cancel_proton_sign_in(sb.CancelToken(), sign_in_id)
            self.win.run(work(), done=lambda _result: None, failed=lambda _error: None)

    def submit(self):
        self.error.set_visible(False)
        self.continue_button.set_sensitive(False)
        if self.step == "verify":
            if self.verify_url:
                verification_dialog(self.win_dialog, self.verify_url, self.verify, self.fail)
            self.continue_button.set_sensitive(True)
            return
        if self.step == "credentials":
            if not trimmed(self.username.get_text()) or not self.password.get_text():
                self.fail("Enter the username and password.")
                self.continue_button.set_sensitive(True)
                return
            params = sb.ProtonSignInParams(
                display_name=trimmed(self.name.get_text()) or trimmed(self.username.get_text()),
                username=trimmed(self.username.get_text()),
                password=self.password.get_text().encode(),
                account_id=self.account.account_id if self.account else None,
            )
            self.password.set_text("")

            async def work():
                return await self.win.core.begin_proton_sign_in(sb.CancelToken(), self.key, params)
        else:
            if self.step == "code":
                code = "".join(ch for ch in self.code.get_text() if ch.isdigit())
                step = sb.ProtonSignInStep.SECOND_FACTOR(code=code)
            else:
                step = sb.ProtonSignInStep.MAILBOX_PASSWORD(bytes=self.mailbox.get_text().encode())
                self.mailbox.set_text("")
            sign_in_id = self.sign_in_id

            async def work():
                return await self.win.core.continue_proton_sign_in(sb.CancelToken(), sign_in_id, step)

        self.win_dialog.set_can_close(False)
        run(self.win, work(), self.answer, self.error, failed=self.failed)

    def answer(self, result):
        self.win_dialog.set_can_close(True)
        self.continue_button.set_sensitive(True)
        if isinstance(result, sb.BeginProtonSignIn.OPEN):
            self.sign_in_id = result.sign_in_id
            result = result.state
        elif isinstance(result, sb.BeginProtonSignIn.COMPLETE):
            self.finish()
            return
        if isinstance(result, sb.ProtonSignInState.COMPLETE):
            self.finish()
        elif isinstance(result, sb.ProtonSignInState.NEEDS_SECOND_FACTOR):
            self.step = "code"
        elif isinstance(result, sb.ProtonSignInState.NEEDS_MAILBOX_PASSWORD):
            self.step = "mailbox"
        elif isinstance(result, sb.ProtonSignInState.NEEDS_HUMAN_VERIFICATION):
            self.step = "verify"
            self.verify_url = result.url
            verification_dialog(self.win_dialog, result.url, self.verify, self.fail)
        self.show()

    def verify(self, token, token_type):
        step = sb.ProtonSignInStep.HUMAN_VERIFICATION(token=token, token_type=token_type)
        sign_in_id = self.sign_in_id

        async def work():
            return await self.win.core.continue_proton_sign_in(sb.CancelToken(), sign_in_id, step)

        self.win_dialog.set_can_close(False)
        run(self.win, work(), self.answer, self.error, failed=self.failed)

    def failed(self, error):
        self.win_dialog.set_can_close(True)
        self.continue_button.set_sensitive(True)
        if failure_field(error) == "password":
            self.sign_in_id = None
            self.key = key()
            self.step = "credentials"
            self.show()
        self.fail(failure_text(error))

    def fail(self, message):
        self.error.set_label(sentence(message))
        self.error.set_visible(True)

    def finish(self):
        self.sign_in_id = None
        self.win.refresh()
        self.win_dialog.close()
        self.win.toast("Signed in" if self.account else "Account added")


class GraphSetup:
    def __init__(self, win, account=None):
        self.win = win
        self.account = account
        self.state = None
        self.verifier = None
        self.win_dialog, box = dialog(win, "Sign In to Microsoft 365" if account else "Add Microsoft 365 Account", 540)
        box.append(note("Use a work or school account. Sweetbriar reads your profile, downloads mail for offline use and sends mail from your Microsoft 365 address. Moves, read status and stars also change in Microsoft 365. An administrator of your organization may have to approve Sweetbriar first."))
        self.own = Gtk.CheckButton(label="Use my organization's own app registration")
        box.append(self.own)
        self.tenant = entry("Directory (tenant) ID")
        self.client = entry("Application (client) ID")
        form_rows(box, [self.tenant, self.client])
        self.reply = entry("Redirect address if the browser cannot return here", password=True)
        self.reply.set_visible(False)
        form_rows(box, [self.reply])
        self.error = note("", error=True)
        self.error.set_visible(False)
        box.append(self.error)
        self.sign_in = button("Sign In", self.start)
        self.connect = button("Connect Mailbox", self.finish)
        self.connect.set_visible(False)
        box.append(footer(button("Cancel", self.win_dialog.close), self.sign_in, self.connect))
        self.win_dialog.connect("closed", self.clear_login)
        self.own.connect("toggled", lambda *_: self.update_registration())
        self.update_registration()

    def clear_login(self, *_):
        if getattr(self.win, "graph_sign_in", None) is self:
            self.win.graph_sign_in = None
        self.state = self.verifier = None

    def redirect(self, uri):
        if not self.state or not self.connect.get_sensitive():
            return
        self.reply.set_text(uri)
        self.finish()

    def update_registration(self):
        enabled = self.own.get_active()
        self.tenant.set_visible(enabled)
        self.client.set_visible(enabled)

    def start(self):
        try:
            tenant = self.canonical_uuid(self.tenant.get_text()) if self.own.get_active() else None
            client = self.canonical_uuid(self.client.get_text()) if self.own.get_active() else GRAPH_CLIENT
        except ValueError as error:
            self.error.set_label(str(error))
            self.error.set_visible(True)
            return
        self.tenant_id, self.client_id = tenant, client
        self.state = secrets.token_urlsafe(32)
        self.verifier = secrets.token_urlsafe(32)
        challenge = base64.urlsafe_b64encode(hashlib.sha256(self.verifier.encode()).digest()).decode().rstrip("=")
        query = {
            "client_id": client, "response_type": "code", "response_mode": "query",
            "redirect_uri": GRAPH_REDIRECT, "scope": GRAPH_SCOPES, "state": self.state,
            "code_challenge": challenge, "code_challenge_method": "S256", "prompt": "select_account",
        }
        url = "https://login.microsoftonline.com/{}/oauth2/v2.0/authorize?{}".format(tenant or "organizations", urlencode(query))
        self.win.graph_sign_in = self
        try:
            launched = Gio.AppInfo.launch_default_for_uri(url, None)
        except GLib.Error:
            launched = False
        if not launched:
            self.error.set_label("The sign-in page couldn't open. Try again.")
            self.error.set_visible(True)
            return
        self.reply.set_visible(True)
        self.connect.set_visible(True)
        self.connect.set_sensitive(True)
        self.sign_in.set_label("Open Page Again")
        self.error.set_visible(False)

    @staticmethod
    def canonical_uuid(text):
        value = trimmed(text)
        try:
            parsed = str(uuid.UUID(value)).lower()
        except ValueError as exc:
            raise ValueError("Enter the directory and application IDs as UUIDs.") from exc
        if parsed != value.lower():
            raise ValueError("Enter the directory and application IDs as UUIDs.")
        return parsed

    def finish(self):
        try:
            code = self.callback_code(self.reply.get_text(), self.state or "")
        except ValueError as error:
            self.error.set_label(str(error))
            self.error.set_visible(True)
            return
        self.connect.set_sensitive(False)
        self.sign_in.set_sensitive(False)
        self.reply.set_text("")
        tenant, client, verifier = self.tenant_id, self.client_id, self.verifier.encode()
        self.clear_login()

        async def work():
            return await self.win.core.connect_graph(
                sb.CancelToken(), key(), tenant, client, code.encode(), verifier
            )

        def done(_account_id):
            self.win.refresh()
            self.win_dialog.close()
            self.win.toast("Account connected")

        run(self.win, work(), done, self.error, busy=self.sign_in)

    @staticmethod
    def callback_code(text, expected_state):
        if len(text) > 65536 or any(ord(c) < 32 for c in text):
            raise ValueError("Invalid redirect address.")
        parts = urlparse(trimmed(text))
        pairs = parse_qsl(parts.query, keep_blank_values=True)
        if parts.scheme != "ch.lkmc.sweetbriar" or parts.netloc != "auth" or parts.path not in ("", "/") or len({name for name, _ in pairs}) != len(pairs):
            raise ValueError("Microsoft returned an invalid sign-in address. Copy the full redirect address and try again.")
        values = {name: value for name, value in pairs}
        if not expected_state or values.get("state") != expected_state:
            raise ValueError("Microsoft's reply didn't match this sign-in attempt. Start sign-in again.")
        if "error" in values:
            description = values.get("error_description", "")
            code = description[6:].split(":", 1)[0] if description.startswith("AADSTS") else ""
            if code in {"50105", "90093", "90094", "90095", "900941"}:
                raise ValueError("Only an administrator can allow this app. Ask yours to approve it, then sign in again.")
            if values["error"] in {"access_denied", "consent_required", "interaction_required"}:
                raise ValueError("Access wasn't granted. If you asked an administrator for approval, sign in again once you have it.")
            raise ValueError("Microsoft refused the sign-in. Ask your administrator to allow Sweetbriar, or check the IDs if you entered your own.")
        if not values.get("code"):
            raise ValueError("Microsoft returned no sign-in code. Copy the full redirect address and try again.")
        return values["code"]
