"""Read only selected settings files. Do not evaluate JavaScript or fetch credentials."""
import asyncio
import json
import os
import plistlib
import re
import stat
from dataclasses import dataclass
from urllib.parse import urlsplit

from gi.repository import Adw

import sb_ffi as sb
from account_setup import GraphSetup, ImapSetup, dialog, note
from ui import button, choose

MAX_BYTES = 4 * 1024 * 1024


@dataclass(frozen=True)
class Preview:
    name: str
    host: str
    username: str
    email: str
    sender: str
    port: int
    tls: bool
    exchange: bool


def preview(name, host, username, email, sender, port, tls, exchange=False):
    values = [name, host, username, email, sender]
    if not all(isinstance(v, str) and len(v) <= 1024 and (not v or v.isprintable()) for v in values):
        return
    name, host, username, email, sender = (v.strip() for v in values)
    host = host.lower()
    if not email:
        email = username
    if not re.fullmatch(r"[^@\s<>]+@[^@\s<>]+", email):
        return
    if exchange:
        if host and not any(host == domain or host.endswith("." + domain)
                            for domain in ("office365.com", "outlook.com", "office.com")):
            return
        if re.fullmatch(r"(outlook|hotmail|live|msn)\.(com|[a-z]{2}|com?\.[a-z]{2})", email.split("@")[1].lower()):
            return
    else:
        labels = host.split(".")
        if not username or type(port) is not int or not 0 < port < 65536 or type(tls) is not bool:
            return
        if len(labels) < 2 or len(host) > 253 or labels[-1] == "localhost" or not re.match("[a-z]", labels[-1]):
            return
        if any(not re.fullmatch("[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?", part) for part in labels):
            return
    return Preview(name, host, username, email, sender, port, tls and port != 143, exchange)


def thunderbird(data):
    settings = {}
    for line in data.decode().splitlines():
        match = re.fullmatch(r'\s*user_pref\("(mail\.(?:accountmanager|account|identity|server)\.[\w.-]+)",\s*(.+)\);\s*', line)
        if not match:
            continue
        key, value = match.groups()
        if key.rsplit(".", 1)[1] not in {"accounts", "server", "identities", "type", "name", "hostname",
                                         "socketType", "port", "userName", "useremail", "fullName"}:
            continue
        try:
            settings[key] = json.loads(value)
        except ValueError:
            continue

    ids = settings.get("mail.accountmanager.accounts", "").split(",")
    if len(ids) > 256:
        raise ValueError()
    for account in ids:
        prefix = "mail.account." + account.strip() + "."
        server = "mail.server." + str(settings.get(prefix + "server", "")) + "."
        identity = str(settings.get(prefix + "identities", "")).split(",")[0].strip()
        sender = "mail.identity." + identity + "."
        if settings.get(server + "type") != "imap":
            yield None
            continue
        tls = settings.get(server + "socketType") == 3
        yield preview(settings.get(server + "name", ""), settings.get(server + "hostname", ""),
                      settings.get(server + "userName", ""), settings.get(sender + "useremail", ""),
                      settings.get(sender + "fullName", ""), settings.get(server + "port", 993 if tls else 143), tls)


def mailmaven(data):
    rows = plistlib.loads(data)["accounts"]
    if not isinstance(rows, list) or len(rows) > 256:
        raise ValueError()
    for row in rows:
        if not isinstance(row, dict) or row.get("type") not in (0, 1, 6, 4, 8, 9):
            yield None
            continue
        try:
            addresses = row.get("email_address_list", [])
            first = addresses[0] if addresses else {}
            exchange = row["type"] in (4, 8, 9)
            host = row.get("hostname", "")
            if exchange and row.get("ews_service_url"):
                host = urlsplit(row["ews_service_url"].splitlines()[0]).hostname
            yield preview(row.get("name", ""), host, row.get("login_name", ""), first.get("address", ""),
                          first.get("address_comment", ""), row.get("port_number", 0), row.get("ssl", False), exchange)
        except (KeyError, ValueError, IndexError, AttributeError, TypeError):
            yield None


def read_settings(path):
    name = os.path.basename(path)
    if name != "prefs.js" and not name.lower().endswith(".plist"):
        raise ValueError()
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_size > MAX_BYTES:
            raise ValueError()
        data = stream.read(MAX_BYTES + 1)
    if len(data) > MAX_BYTES:
        raise ValueError()
    return list(thunderbird(data) if name == "prefs.js" else mailmaven(data))


def import_settings(win):
    def picked(path):
        async def load():
            rows = await asyncio.to_thread(read_settings, path)
            catalog = await win.core.compose_catalog(sb.CancelToken(), None)
            return rows, {item.email.casefold() for item in catalog.identities}

        def show(result):
            rows, known = result
            sheet, box = dialog(win, "Import Accounts", 510)
            box.append(note("Review a server before entering its password. Only settings are imported."))
            group = Adw.PreferencesGroup()
            box.append(group)
            for item in filter(None, rows):
                status = "Microsoft 365" if item.exchange else item.host
                if item.email.casefold() in known:
                    status += " · Already added"
                row = Adw.ActionRow(title=item.email, subtitle=status, use_markup=False)

                def review(account=item):
                    sheet.close()
                    if account.exchange:
                        GraphSetup(win)
                        return
                    setup = ImapSetup(win)
                    setup.security.set_selected(0 if account.tls else 1)
                    for field in ("host", "username", "email", "sender", "port"):
                        getattr(setup, field).set_text(str(getattr(account, field)))
                    setup.display.set_text(account.name)
                row.add_suffix(button("Review…", review))
                group.add(row)
            if not any(rows):
                box.append(note("No supported accounts found."))
            if None in rows:
                box.append(note(f"Skipped {rows.count(None)} incomplete or unsupported entries."))

        win.run(load(), show, lambda _: win.toast("Choose Thunderbird’s prefs.js or a MailMaven accounts plist"))
    choose(win, "Import Account Settings", picked)
