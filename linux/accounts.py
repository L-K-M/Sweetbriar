"""Accounts preferences, health, appearance and signatures for GNOME."""

import gi

gi.require_version("Adw", "1")
gi.require_version("Gtk", "4.0")
from gi.repository import Adw, Gtk

import sb_ffi as sb
from ui import button, choose, confirm, icon

from account_setup import (
    GraphSetup,
    ImapSetup,
    ProtonSetup,
    action_row,
    color_button,
    dialog,
    dropdown,
    entry,
    failure_text,
    footer,
    form_rows,
    key,
    note,
    rgba_hex,
    run,
    trimmed,
    verification_dialog,
)

class AccountsPanel:
    def __init__(self, win):
        self.win = win
        self.children = {}
        self.dialog = Adw.PreferencesDialog(title="Accounts")
        self.page = Adw.PreferencesPage()
        self.accounts_group = Adw.PreferencesGroup(title="Accounts")
        self.signature_group = Adw.PreferencesGroup(title="Signatures", description="The composer adds this text to new drafts two line breaks below the text.")
        self.page.add(self.accounts_group)
        self.page.add(self.signature_group)
        self.dialog.add(self.page)
        self.dialog.present(win)
        self.status = note("Loading accounts…")
        self.add(self.accounts_group, self.status)
        self.load()

    def add(self, group, child):
        group.add(child)
        self.children.setdefault(group, []).append(child)

    def clear(self, group):
        for child in self.children.pop(group, []):
            group.remove(child)

    def load(self):
        async def work():
            core = self.win.core
            accounts = await core.accounts(sb.CancelToken())
            health = await core.account_health(sb.CancelToken())
            appearance = await core.appearance(sb.CancelToken())
            catalog = await core.compose_catalog(sb.CancelToken(), None)
            folders, folder_errors = {}, {}
            for account in accounts:
                if account.kind == sb.AccountKind.IMAP and account.username:
                    try:
                        folders[account.account_id] = (await core.mailboxes(sb.CancelToken(), account.account_id)).mailboxes
                    except Exception as error:
                        folder_errors[account.account_id] = failure_text(error)
            return accounts, health, appearance, catalog, folders, folder_errors

        run(self.win, work(), self.build)

    def command(self, work, reload=True):
        def done(_result):
            self.win.refresh()
            if reload:
                self.load()
        run(self.win, work(), done)

    def build(self, result):
        accounts, health, appearance, catalog, folders, folder_errors = result
        self.clear(self.accounts_group)
        self.clear(self.signature_group)
        if not accounts:
            self.add(self.accounts_group, Adw.ActionRow(use_markup=False, title="No accounts yet", subtitle="Add one from the account setup."))
        health_by_id = {item.account_id: item for item in health}
        looks = {item.account_id: item for item in appearance.accounts}
        identities_by_account = {}
        for identity in appearance.identities:
            identities_by_account.setdefault(identity.account_id, []).append(identity)
        for account in accounts:
            self.account_row(account, health_by_id.get(account.account_id), looks.get(account.account_id), identities_by_account.get(account.account_id, []), folders.get(account.account_id, []), folder_errors.get(account.account_id))
        self.signature_rows(catalog)

    def account_row(self, account, health, look, identities, folders, folder_error):
        states = {sb.AccountState.ACTIVE: "Active", sb.AccountState.PAUSED: "Paused", sb.AccountState.NEEDS_ATTENTION: "Needs attention", sb.AccountState.DISCONNECTED: "Disconnected"}
        kinds = {sb.AccountKind.LOCAL: "Local archive", sb.AccountKind.IMAP: "IMAP", sb.AccountKind.PROTON: "Proton", sb.AccountKind.GRAPH: "Microsoft 365"}
        row = Adw.ExpanderRow(use_markup=False)
        row.set_title(account.display_name)
        subtitle = kinds.get(account.kind, "Account") + " · " + states.get(account.state, "Unknown")
        if account.username:
            subtitle += " · " + account.username
        row.set_subtitle(subtitle)
        self.add(self.accounts_group, row)

        name = entry("Display name", account.display_name)
        name.set_show_apply_button(True)
        name.connect("apply", lambda control, account_id=account.account_id: self.rename(account_id, control.get_text()))
        row.add_row(name)

        if account.state_reason:
            row.add_row(Adw.ActionRow(use_markup=False, title="State", subtitle=account.state_reason))
        if health:
            self.health_rows(row, account, health)
        if folders:
            row.add_row(self.folder_menu(account, folders, True))
            row.add_row(self.folder_menu(account, folders, False))
        elif folder_error:
            retry = icon("view-refresh-symbolic", "Retry", self.load)
            row.add_row(action_row("Folder list", folder_error, retry))

        controls = []
        if account.kind != sb.AccountKind.LOCAL:
            pause = button("Resume" if account.state == sb.AccountState.PAUSED else "Pause", lambda account=account: self.pause(account))
            pause.set_sensitive(account.state in (sb.AccountState.ACTIVE, sb.AccountState.PAUSED))
            controls.append(pause)
        if account.kind == sb.AccountKind.PROTON and account.state != sb.AccountState.DISCONNECTED:
            controls.append(button("Disconnect", lambda account=account: self.disconnect(account)))
        if account.kind in (sb.AccountKind.PROTON, sb.AccountKind.GRAPH):
            controls.append(button("Sign In Again…", lambda account=account: self.sign_in(account)))
        elif account.kind == sb.AccountKind.IMAP and account.username:
            controls.append(button("Change Password…", lambda account=account: self.change_password(account)))
        if controls:
            for control in controls:
                row.add_row(action_row("", "", control))
        if look:
            self.appearance_rows(row, look, identities)

    def health_rows(self, row, account, health):
        condition = health.condition
        if isinstance(condition, sb.AccountCondition.HEALTHY):
            text = "Healthy"
        elif isinstance(condition, sb.AccountCondition.PAUSED):
            text = "Paused"
        elif isinstance(condition, sb.AccountCondition.DISCONNECTED):
            text = "Disconnected"
        elif isinstance(condition, sb.AccountCondition.SIGN_IN_AGAIN):
            text = "Sign in again"
        elif isinstance(condition, sb.AccountCondition.ADMINISTRATOR_APPROVAL):
            text = "Only an administrator can allow this app"
        elif isinstance(condition, sb.AccountCondition.VERIFY):
            text = "Proton asks for human verification"
        elif isinstance(condition, sb.AccountCondition.SECRET_STORE):
            text = "Secret store: " + condition.reason
        elif isinstance(condition, sb.AccountCondition.VERSION_REFUSED):
            text = "This version was refused: " + condition.message
        elif isinstance(condition, sb.AccountCondition.RATE_LIMITED):
            text = "Rate limited"
        elif isinstance(condition, sb.AccountCondition.OFFLINE):
            text = "Offline"
        elif isinstance(condition, sb.AccountCondition.NOT_ANSWERING):
            text = "Not answering"
        else:
            text = "Unknown"
        coverage = health.coverage
        details = "{} messages · {} bodies · {} indexed".format(coverage.total_messages, coverage.bodies_acquired, coverage.indexed)
        if health.unfetched:
            details += " · {} not delivered by Microsoft 365".format(health.unfetched)
        refresh = icon("view-refresh-symbolic", "Refresh account health", self.load)
        row.add_row(action_row("Health", text + "\n" + details, refresh))
        if isinstance(condition, sb.AccountCondition.VERIFY):
            row.add_row(action_row("Verification", "Verify in Proton's page when a challenge is held, or try again.", button("Verify or Try Again", lambda account=account: self.verify(account))))
        for warning in health.warnings:
            row.add_row(Adw.ActionRow(use_markup=False, title="Warning", subtitle=warning))
        for event in health.breaker_events:
            accept = button("Accept", lambda event=event: self.breaker(event, True))
            keep = button("Keep", lambda event=event: self.breaker(event, False))
            row.add_row(action_row("Sync safety", "{} messages disappeared".format(event.disappeared), accept, keep))

    def folder_menu(self, account, folders, archive):
        role = sb.FolderRole.ARCHIVE if archive else sb.FolderRole.TRASH
        wanted = sb.MailboxRole.ARCHIVE if archive else sb.MailboxRole.TRASH
        choices = [m for m in folders if m.kind == sb.MailboxKind.FOLDER and m.selectable and not m.gone and (m.role is None or m.role == wanted)]
        chosen = next((m for m in choices if m.role == wanted and m.role_chosen and not m.gone), None)
        menu = dropdown(["Automatic"] + [m.name for m in choices], 0 if chosen is None else 1 + choices.index(chosen))

        def changed(*_args):
            selected = menu.get_selected()
            mailbox_id = None if selected == 0 else choices[selected - 1].mailbox_id

            async def work():
                return await self.win.core.choose_folder(sb.CancelToken(), key(), account.account_id, role, mailbox_id)
            self.command(work())
        menu.connect("notify::selected", changed)
        return action_row("Archive folder" if archive else "Trash folder", "The choice applies at once and moves nothing.", menu)

    def appearance_rows(self, row, look, identities):
        palette = sb.palette()
        color_names = [color.name for color in palette] + ["Custom"]
        selected = len(palette)
        if isinstance(look.assignment, sb.AppearanceAssignment.PALETTE_V1):
            selected = look.assignment.slot
        menu = dropdown(color_names, selected)

        def picked(*_args):
            index = menu.get_selected()
            if index >= len(palette):
                return
            self.write_appearance(look, sb.AccountColor.PALETTE_V1(slot=index), look.symbol)
        menu.connect("notify::selected", picked)

        def custom(rgba):
            self.write_appearance(look, sb.AccountColor.CUSTOM(color_srgb=rgba_hex(rgba)), look.symbol)
        row.add_row(action_row("Color", look.color_srgb + (" · collides with another account" if look.collides else ""), menu, color_button(look.color_srgb, custom)))

        def set_logo(path=None):
            async def write():
                png = None
                if path:
                    with open(path, "rb") as source:
                        png = source.read(65537)
                return await self.win.core.set_account_logo(
                    sb.CancelToken(), key(), look.account_id, look.logo_revision, png)
            self.command(write())

        pick = button("Choose…", lambda: choose(self.win, "Choose Logo", set_logo))
        controls = [pick]
        if look.logo_png:
            controls.append(button("Remove", set_logo))
        row.add_row(action_row("Logo", "128 × 128 PNG, up to 64 KiB", *controls))
        letter = entry("Letter", look.symbol or "")
        letter.set_show_apply_button(True)
        letter.connect("apply", lambda control: self.write_appearance(look, account_color(look), trimmed(control.get_text())[:2] or None))
        row.add_row(letter)
        for identity in identities:
            inherit = Gtk.CheckButton(label="Use account color")
            inherit.set_active(identity.color_override_srgb is None)

            def toggled(_control, identity=identity, inherit=inherit):
                self.write_identity(identity, None if inherit.get_active() else identity.color_srgb)

            signal = inherit.connect("toggled", toggled)

            def picked_identity(rgba, identity=identity, inherit=inherit, signal=signal):
                with inherit.handler_block(signal):
                    inherit.set_active(False)
                self.write_identity(identity, rgba_hex(rgba))
            swatch = color_button(identity.color_srgb, picked_identity)
            row.add_row(action_row("Address color", identity.monogram + " · " + identity.identity_id, inherit, swatch))

    def write_appearance(self, look, color, symbol):
        change = sb.AccountAppearanceChange(color=color, symbol=symbol)

        async def work():
            return await self.win.core.set_account_appearance(sb.CancelToken(), key(), look.account_id, look.revision, change)
        self.command(work())

    def write_identity(self, identity, color):
        change = sb.IdentityAppearanceChange(color_override_srgb=color, symbol_override=identity.symbol_override)

        async def work():
            return await self.win.core.set_identity_appearance(sb.CancelToken(), key(), identity.identity_id, identity.revision, change)
        self.command(work())

    def signature_rows(self, catalog):
        senders = [identity for identity in catalog.identities if identity.sendable != sb.IdentitySendable.UNAVAILABLE]
        if not senders:
            self.add(self.signature_group, Adw.ActionRow(use_markup=False, title="No sending addresses", subtitle="A signature can be saved once an account can send."))
            return
        for identity in senders:
            row = Adw.ExpanderRow(use_markup=False)
            row.set_title(identity.email)
            row.set_subtitle(identity.account_name + (" · default" if identity.is_default else ""))
            self.add(self.signature_group, row)
            text = Gtk.TextView(wrap_mode=Gtk.WrapMode.WORD, accepts_tab=False)
            text.set_size_request(-1, 110)
            buffer = text.get_buffer()
            buffer.set_text(identity.signature_source or "")
            save = button("Save Signature", lambda identity=identity, buffer=buffer: self.save_signature(identity, buffer))
            frame = Gtk.Frame()
            frame.set_child(text)
            box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
            box.append(frame)
            box.append(footer(save))
            row.add_row(box)

    def save_signature(self, identity, buffer):
        text = buffer.get_text(buffer.get_start_iter(), buffer.get_end_iter(), False).replace("\r\n", "\n").replace("\r", "\n")
        signature = text if text.strip() else None

        async def work():
            return await self.win.core.set_identity_signature(sb.CancelToken(), key(), identity.identity_id, identity.revision, signature)
        self.command(work())

    def rename(self, account_id, text):
        name = trimmed(text)
        if not name or len(name.encode()) > 128 or any(ord(ch) < 32 for ch in name):
            self.win.toast("Enter a name of 1 to 128 bytes with no control characters.")
            return

        async def work():
            return await self.win.core.update_account(sb.CancelToken(), key(), account_id, name)
        self.command(work())

    def pause(self, account):
        pausing = account.state != sb.AccountState.PAUSED

        async def work():
            if pausing:
                return await self.win.core.pause_account(sb.CancelToken(), key(), account.account_id)
            return await self.win.core.resume_account(sb.CancelToken(), key(), account.account_id)
        self.command(work())

    def disconnect(self, account):
        def confirmed():
            async def work():
                return await self.win.core.disconnect_account(sb.CancelToken(), key(), account.account_id)
            self.command(work())
        confirm(self.dialog, "Disconnect {}?".format(account.display_name), "Sweetbriar stops syncing this account. Mail already on this device stays.", "Disconnect", confirmed, destructive=True)

    def breaker(self, event, accept):
        resolution = sb.BreakerResolution.ACCEPT if accept else sb.BreakerResolution.KEEP

        def run_resolution():
            async def work():
                return await self.win.core.resolve_breaker_event(sb.CancelToken(), key(), event.event_id, resolution)
            self.command(work())
        if accept:
            confirm(self.dialog, "Accept disappeared messages?", "{} messages no longer appear on the server. Sweetbriar applies that change to its archive.".format(event.disappeared), "Accept", run_resolution)
        else:
            run_resolution()

    def verify(self, account):
        async def challenge():
            return await self.win.core.proton_verification(sb.CancelToken(), account.account_id)

        def answer(held):
            if held:
                verification_dialog(self.dialog, held.url, lambda token, token_type: self.finish_verification(account, token, token_type), self.win.toast)
            else:
                self.finish_verification(account, None, None)
        run(self.win, challenge(), answer)

    def finish_verification(self, account, token, token_type):
        answer = None if token is None else sb.ProtonVerificationAnswer(token=token, token_type=token_type)

        async def work():
            return await self.win.core.verify_proton_account(sb.CancelToken(), key(), account.account_id, answer)
        self.command(work())

    def sign_in(self, account):
        if account.kind == sb.AccountKind.PROTON:
            ProtonSetup(self.win, account)
        elif account.kind == sb.AccountKind.GRAPH and hasattr(self.win.core, "connect_graph"):
            GraphSetup(self.win, account)

    def change_password(self, account):
        win_dialog, box = dialog(self.dialog, "Change Password", 430)
        box.append(note("Enter the new password for {}. The server has to accept it before anything changes.".format(account.username or account.display_name)))
        password = entry("Password", password=True)
        error = note("", error=True)
        error.set_visible(False)
        form_rows(box, [password])
        box.append(error)

        def submit():
            value = password.get_text().encode()
            async def work():
                return await self.win.core.update_imap_password(sb.CancelToken(), key(), account.account_id, value)
            def done(_result):
                win_dialog.close()
                self.load()
                self.win.toast("Password updated")
            run(self.win, work(), done, error)
        box.append(footer(button("Cancel", win_dialog.close), button("Change Password", submit)))


def account_color(look):
    if isinstance(look.assignment, sb.AppearanceAssignment.PALETTE_V1):
        return sb.AccountColor.PALETTE_V1(slot=look.assignment.slot)
    return sb.AccountColor.CUSTOM(color_srgb=look.color_srgb)


def accounts(win):
    return AccountsPanel(win).dialog


def add_account(win):
    chooser, box = dialog(win, "Add Account", 420)
    box.append(note("Choose the kind of account to add."))

    def open_proton():
        chooser.close()
        ProtonSetup(win)

    def open_graph():
        chooser.close()
        GraphSetup(win)

    def open_imap():
        chooser.close()
        ImapSetup(win)

    box.append(button("Proton Account…", open_proton))
    if hasattr(win.core, "connect_graph"):
        box.append(button("Microsoft 365 Account…", open_graph))
    box.append(button("IMAP Account…", open_imap))

    def import_accounts():
        from account_import import import_settings
        chooser.close()
        import_settings(win)
    box.append(button("Import Account Settings…", import_accounts))
    box.append(footer(button("Cancel", chooser.close)))
    return chooser
