from __future__ import annotations

import re
from urllib.parse import parse_qs, unquote_plus, urlsplit

from app.extractors.base import ExtractedContent, flatten, sections

_GOOGLE = re.compile(r"^(www\.|maps\.)?google\.(com|[a-z]{2}|com?\.[a-z]{2})$")
_COORDINATES = re.compile(r"^(loc:)?\s*-?\d+(\.\d+)?\s*,\s*-?\d+(\.\d+)?$")


def is_maps_link(url: str) -> bool:
    parts = urlsplit(url)
    host = (parts.hostname or "").lower()
    if host == "maps.app.goo.gl":
        return True
    if host == "goo.gl":
        return parts.path.startswith("/maps/")
    if not _GOOGLE.match(host):
        return False
    return host.startswith("maps.") or parts.path == "/maps" or parts.path.startswith("/maps/")


def place_text(url: str) -> str | None:
    if not is_maps_link(url):
        return None
    parts = urlsplit(url)
    query = parse_qs(parts.query)
    segments = parts.path.split("/")
    if segments[1:3] == ["maps", "place"] and len(segments) > 3:
        text = unquote_plus(segments[3])
    else:
        text = (query.get("q") or query.get("query") or [""])[0]
    text = " ".join(text.split())
    return text if text and not _COORDINATES.match(text) else None


def page(url: str, meta: dict[str, str], share_text: str | None) -> ExtractedContent:
    text = place_text(url)
    title = flatten(meta.get("og:title")).removesuffix(" - Google Maps")
    if text is None:
        about = True
    else:
        name = text.split(",")[0].strip().casefold()
        about = bool(name) and title.casefold().startswith(name)
        if not about:
            title = text
    summary = meta.get("og:description") or meta.get("description") if about else None
    return ExtractedContent(
        title=title or None,
        thumbnail_url=(meta.get("og:image") or None) if about else None,
        site_name="Google Maps",
        raw_text=sections(
            ("Title: ", title),
            ("Place: ", text),
            ("Summary: ", summary),
            ("User note:\n", share_text),
        ),
    )
