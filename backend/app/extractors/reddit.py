from __future__ import annotations

import logging
from urllib.parse import urljoin, urlparse

import httpx

from app.extractors import webpage
from app.extractors.base import ExtractedContent, sections

log = logging.getLogger(__name__)

# Reddit's API rules ask a client to name itself as
# <platform>:<app id>:<version>, and throttle or block one that doesn't.
USER_AGENT = "server:memory-dump:1.0 (self-hosted read-later app)"
OEMBED = "https://www.reddit.com/oembed"


class RedditExtractor:
    source = "reddit"

    async def extract(self, url: str, share_text: str | None = None) -> ExtractedContent:
        async with webpage.public_client(
            headers={"User-Agent": USER_AGENT}, timeout=webpage.TIMEOUT, follow_redirects=True
        ) as client:
            url = await _resolve_share_link(client, url)
            try:
                return await _from_oembed(client, url, share_text)
            except Exception as exc:
                log.warning("reddit: only the link saved for %s: oEmbed %s", url, _reason(exc))
        return ExtractedContent(
            raw_text=sections(("URL: ", url), ("User note:\n", share_text)),
            site_name="Reddit",
        )


async def _resolve_share_link(client: httpx.AsyncClient, url: str) -> str:
    parsed = urlparse(url)
    parts = [p for p in parsed.path.split("/") if p]
    if (parsed.hostname or "").lower() == "redd.it" and parts:
        share = f"https://redd.it/{parts[0]}"
    elif len(parts) >= 4 and parts[0] == "r" and parts[2] == "s":
        share = "https://www.reddit.com/" + "/".join(parts[:4])
    else:
        return url
    try:
        resp = await client.get(share, follow_redirects=False)
    except Exception as exc:
        log.warning("reddit: couldn't follow the share link %s: %s", url, _reason(exc))
        return url
    if not resp.is_redirect:
        log.warning("reddit: the share link %s answered %d", url, resp.status_code)
        return url
    return urljoin(share, resp.headers["Location"])


def _reason(exc: Exception) -> str:
    if isinstance(exc, httpx.HTTPStatusError):
        return f"{exc.response.status_code} {exc.response.reason_phrase}"
    return repr(exc)


async def _from_oembed(
    client: httpx.AsyncClient, url: str, share_text: str | None
) -> ExtractedContent:
    path = urlparse(url).path
    resp = await client.get(OEMBED, params={"url": "https://www.reddit.com" + path})
    resp.raise_for_status()
    data = resp.json()
    parts = path.split("/")
    subreddit = parts[2] if len(parts) > 2 and parts[1] == "r" else None
    return compose(data.get("title"), data.get("author_name"), subreddit, share_text)


def compose(
    title: str | None, author: str | None, subreddit: str | None, share_text: str | None
) -> ExtractedContent:
    known = author if author and author != "[deleted]" else None
    return ExtractedContent(
        title=title,
        author=known,
        site_name=f"r/{subreddit}" if subreddit else "Reddit",
        raw_text=sections(
            ("Title: ", title),
            ("Subreddit: ", f"r/{subreddit}" if subreddit else None),
            ("Author: ", f"u/{known}" if known else None),
            ("User note:\n", share_text),
        ),
    )
