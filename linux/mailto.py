"""Extract editable fields only. Never submit mail or open a local path."""

from unicodedata import category
from urllib.parse import unquote, urlsplit


def fields(uri):
    parts = urlsplit(uri)
    if parts.scheme != "mailto" or parts.netloc or len(uri) > 65536:
        raise ValueError("Invalid mail link")

    def clean(value, body=False):
        value = unquote(value, errors="strict")
        if body:
            value = value.replace("\r\n", "\n").replace("\r", "\n")
        return "".join(c for c in value if category(c) != "Cc" or (body and c in "\n\t"))

    result = {"to": clean(parts.path)}
    for pair in parts.query.split("&"):
        name, _, value = pair.partition("=")
        name = unquote(name).lower()
        if name in ("to", "cc", "bcc"):
            result[name] = ", ".join(filter(None, [result.get(name), clean(value)]))
        elif name in ("subject", "body"):
            result.setdefault(name, clean(value, body=name == "body"))
    return result
