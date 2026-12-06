from __future__ import annotations

import base64

from app.config import get_settings
from app.extractors import reel
from app.extractors.base import ExtractedContent, flatten, sections
from app.extractors.webpage import TIMEOUT, USER_AGENT, public_client


class InstagramExtractor:
    source = "instagram"

    async def extract(self, url: str, share_text: str | None = None) -> ExtractedContent:
        found = await reel.fetch(url, get_settings().extract_timeout_s * 2 / 3)
        if found is None:
            return await self._from_page(url, share_text)
        return _from_reel(found, share_text)

    async def _from_page(self, url: str, share_text: str | None) -> ExtractedContent:
        async with public_client(
            headers={"User-Agent": USER_AGENT},
            timeout=TIMEOUT,
            follow_redirects=True,
        ) as client:
            try:
                resp = await client.get(url)
                meta = self._parse_meta(resp.text) if resp.status_code == 200 else {}
            except Exception:
                meta = {}

            image_b64 = None
            image_url = meta.get("og:image")
            if image_url:
                try:
                    img_resp = await client.get(image_url)
                    if img_resp.status_code == 200:
                        image_b64 = base64.b64encode(img_resp.content).decode("ascii")
                except Exception:
                    pass

        # Both carry the caption, blank lines and all.
        title = flatten(meta.get("og:title")) or None
        description = flatten(meta.get("og:description"))

        extra: dict[str, str] = {}
        if image_b64:
            extra["image_b64"] = image_b64
            extra["image_mime"] = "image/jpeg"  # IG og:image is almost always jpeg

        return ExtractedContent(
            title=title or "Instagram post",
            thumbnail_url=image_url,
            site_name="Instagram",
            raw_text=sections(
                ("Title: ", title), ("Description: ", description), ("User note:\n", share_text)
            ),
            extra=extra,
        )

    @staticmethod
    def _parse_meta(html: str) -> dict[str, str]:
        try:
            from selectolax.lexbor import LexborHTMLParser as HTMLParser
        except ImportError:
            return {}
        out: dict[str, str] = {}
        tree = HTMLParser(html)
        for node in tree.css("meta"):
            attrs = node.attributes
            key = attrs.get("property") or attrs.get("name")
            content = attrs.get("content")
            if key and content:
                out[key] = content
        return out


async def page_picture(url: str) -> tuple[str, bytes] | None:
    content = await InstagramExtractor()._from_page(url, None)
    picture = content.extra.get("image_b64")
    if not content.thumbnail_url or not picture:
        return None
    return content.thumbnail_url, base64.b64decode(picture)


def _from_reel(found: reel.Reel, share_text: str | None) -> ExtractedContent:
    handle = f"@{found.handle}" if found.handle else None
    by = found.author or handle
    author = f"{found.author} ({handle})" if found.author and handle else by
    return ExtractedContent(
        title=f"Reel by {by}" if by else "Instagram reel",
        author=author,
        site_name="Instagram",
        thumbnail_url=found.thumbnail_url,
        raw_text=sections(
            ("Author: ", author),
            ("Description:\n", found.caption),
            ("Transcript:\n", found.transcript),
            ("User note:\n", share_text),
        ),
        frames=found.frames,
    )
