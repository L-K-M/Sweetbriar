"""Two isolated WebKit views with separate request policies."""
import json
import re
import tempfile
from urllib.parse import urlsplit

from gi.repository import Adw, Gio, GLib, Gtk

from ui import confirm, toolbar


def webkit():
    import gi
    gi.require_version("WebKit", "6.0")
    from gi.repository import WebKit
    return WebKit


def filtered(view, allowed, ready, failed):
    """Load nothing until WebKit has compiled and installed the allowlist."""
    wk = webkit()
    rules = [{"trigger": {"url-filter": ".*"}, "action": {"type": "block"}}]
    for pattern in allowed:
        rules.append({"trigger": {"url-filter": pattern}, "action": {"type": "ignore-previous-rules"}})
    directory = tempfile.TemporaryDirectory()
    store = wk.UserContentFilterStore.new(directory.name)

    def compiled(source, result):
        try:
            blocklist = source.save_finish(result)
            # WebKit's add_filter returns void. A failed compilation must
            # not start any network request.
            if blocklist is None:
                failed("Could not restrict the page’s network access.")
                return
            view.get_user_content_manager().add_filter(blocklist)
            ready()
        except GLib.Error:
            failed("Could not restrict the page’s network access.")
        finally:
            directory.cleanup()

    store.save("sweetbriar", GLib.Bytes.new(json.dumps(rules).encode()), None, compiled)


def proton_url(uri, frame=False):
    if frame and uri in ("about:blank", "about:srcdoc"):
        return True
    try:
        parsed = urlsplit(uri)
    except ValueError:
        return False
    hosts = ("verify.proton.me", "verify-api.proton.me") if frame else ("verify.proton.me",)
    return parsed.scheme == "https" and parsed.netloc.lower() in hosts and "\\" not in uri


def verification_dialog(parent, url, verified, failed):
    if not proton_url(url):
        failed("The verification address is outside Proton’s verification site.")
        return
    try:
        wk = webkit()
    except (ImportError, ValueError):
        failed("Install WebKitGTK 6 to finish Proton verification.")
        return
    dialog = Adw.Dialog(title="Verify You’re Human", content_width=520, content_height=620)
    hosts = "https://verify.proton.me https://verify-api.proton.me"
    policy = (f"connect-src {hosts}; frame-src {hosts}; form-action {hosts}; "
              "object-src 'none'; base-uri 'none'")
    view = wk.WebView(network_session=wk.NetworkSession.new_ephemeral(),
                      default_content_security_policy=policy)
    view.get_settings().set_enable_webrtc(False)
    view.get_settings().set_enable_media_stream(False)
    active = True
    manager = view.get_user_content_manager()
    script = """window.addEventListener('message', e => {
        if (e.source !== window || e.origin !== 'https://verify.proton.me') return;
        window.webkit.messageHandlers.answer.postMessage(
            typeof e.data === 'string' ? e.data : JSON.stringify(e.data));
    });"""
    # Only the isolated script world in the top-level verify page can
    # access the handler, including when the page embeds the CAPTCHA.
    world = "SweetbriarVerification"
    manager.register_script_message_handler("answer", world)
    manager.add_script(wk.UserScript.new_for_world(script, wk.UserContentInjectedFrames.TOP_FRAME,
                       wk.UserScriptInjectionTime.START, world, ["https://verify.proton.me/*"], None))

    def dismiss(*_):
        nonlocal active
        if active:
            active = False
            manager.unregister_script_message_handler("answer", world)
            view.stop_loading()

    def received(_, value):
        if not active or not proton_url(view.get_uri() or "") or not value.is_string():
            return
        try:
            message = json.loads(value.to_string())
        except (ValueError, RecursionError):
            return
        if not isinstance(message, dict):
            return
        payload = message.get("payload")
        if message.get("type") == "HUMAN_VERIFICATION_SUCCESS" and isinstance(payload, dict):
            if all(isinstance(payload.get(k), str) and payload[k] for k in ("token", "type")):
                dismiss()
                dialog.close()
                verified(payload["token"], payload["type"])
        elif message.get("type") in ("ERROR", "CLOSE"):
            dismiss()
            dialog.close()
            failed("Verification did not finish.")

    def decide(_, decision, kind):
        if not active:
            decision.ignore()
            return True
        if kind == wk.PolicyDecisionType.RESPONSE:
            uri = decision.get_response().get_uri()
            allowed = proton_url(uri, not decision.is_main_frame_main_resource())
        elif kind == wk.PolicyDecisionType.NAVIGATION_ACTION:
            allowed = proton_url(decision.get_navigation_action().get_request().get_uri(), True)
        else:
            allowed = False
        (decision.use if allowed else decision.ignore)()
        return True

    manager.connect("script-message-received::answer", received)
    view.connect("decide-policy", decide)
    view.connect("permission-request", lambda _, request: (request.deny(), True)[1])
    dialog.set_child(toolbar("Verify You’re Human", view)[0])
    dialog.connect("closed", dismiss)
    dialog.present(parent)
    filtered(view, [r"^https://verify\.proton\.me/", r"^https://verify-api\.proton\.me/",
                    "^about:", "^blob:", "^data:"],
             lambda: view.load_uri(url) if active else None,
             lambda message: failed(message) if active else None)


def sender_view(parent, html, resources):
    """Only core-minted URLs in this rendition resolve. Never read a path from HTML."""
    wk = webkit()
    context = wk.WebContext.new()
    view = wk.WebView(web_context=context, network_session=wk.NetworkSession.new_ephemeral())
    shell = getattr(parent, "shell", parent)
    if hasattr(shell, "text_size"):
        view.set_zoom_level(shell.text_size.factor)
    settings = view.get_settings()
    settings.set_enable_javascript(False)
    settings.set_enable_javascript_markup(False)
    settings.set_enable_html5_local_storage(False)
    settings.set_enable_media(False)
    view.connect("context-menu", lambda *_: True)
    dialog = Adw.Dialog(title="Sender Layout", content_width=780, content_height=660)

    def resource(request, *_):
        blob, mime = resources.get(request.get_uri(), (b"", "application/octet-stream"))
        stream = Gio.MemoryInputStream.new_from_bytes(GLib.Bytes.new(blob))
        request.finish(stream, len(blob), mime)

    context.register_uri_scheme("sweetbriar-cid", resource)
    base = "about:blank"

    def decide(_, decision, kind):
        if kind == wk.PolicyDecisionType.NAVIGATION_ACTION:
            action = decision.get_navigation_action()
            uri = action.get_request().get_uri()
            if action.get_navigation_type() == wk.NavigationType.OTHER and uri == base:
                return False
            if (action.is_user_gesture() and action.get_navigation_type() == wk.NavigationType.LINK_CLICKED
                    and uri.lower().startswith("mailto:")):
                parent.open_mailto(uri)
            if (action.is_user_gesture() and action.get_navigation_type() == wk.NavigationType.LINK_CLICKED
                    and re.match(r"^https?://", uri, flags=re.I)):
                confirm(parent, "Open Link in Browser?", uri, "Open",
                        lambda: Gtk.UriLauncher(uri=uri).launch(parent, None, None))
        elif kind == wk.PolicyDecisionType.RESPONSE:
            if decision.get_response().get_uri() == base:
                return False
        decision.ignore()
        return True

    view.connect("decide-policy", decide)
    dialog.set_child(toolbar("Sender Layout", view)[0])
    dialog.connect("closed", lambda _: view.stop_loading())
    dialog.present(parent)
    policy = "default-src 'none'; style-src 'unsafe-inline'; img-src sweetbriar-cid:; base-uri 'none'"
    prefix = f'<meta http-equiv="Content-Security-Policy" content="{policy}"><style>img{{max-width:100%}}</style>'
    filtered(view, ["^sweetbriar-cid:", "^about:blank$"],
             lambda: view.load_html(prefix + html, base), parent.toast)
