import logging
from collections.abc import Callable
from urllib.parse import urlsplit

import httpx
import pytest

from app.extractors import reddit, webpage
from app.extractors.reddit import RedditExtractor
from tests.conftest import Handler

TEXT = "/r/AskHistorians/comments/t1/why_bridges"
GALLERY = "/r/EarthPorn/comments/g1/three_lakes"
IMAGE = "/r/pics/comments/i1/sunset"

POSTS = {
    TEXT: ("Why were Roman bridges built to last?", "alice"),
    GALLERY: ("Three lakes in one hike", "[deleted]"),
    IMAGE: ("Sunset over the bay", "erin"),
}


class Reddit:
    def __init__(self, *, oembed: bool = True) -> None:
        self.oembed = oembed
        self.asked: list[httpx.Request] = []

    def __call__(self, request: httpx.Request) -> httpx.Response:
        self.asked.append(request)
        host, path = request.url.host, request.url.path.rstrip("/")
        if host == "www.reddit.com" and path == "/oembed":
            post = POSTS.get(urlsplit(request.url.params["url"]).path.rstrip("/"))
            if not self.oembed or post is None:
                return httpx.Response(404)
            title, author = post
            return httpx.Response(
                200,
                json={
                    "author_name": author,
                    "html": '<blockquote class="reddit-embed-bq"></blockquote>',
                    "provider_name": "reddit",
                    "title": title,
                    "type": "rich",
                },
            )
        if host == "www.reddit.com" and path == "/r/pics/s/AbC123":
            location = f"https://www.reddit.com{IMAGE}/?share_id=x&utm_source=share"
            return httpx.Response(307, headers={"Location": location})
        if host == "redd.it" and path == "/i1":
            return httpx.Response(301, headers={"Location": f"https://www.reddit.com{IMAGE}/"})
        return httpx.Response(403)


def _asked(site: Reddit) -> list[str]:
    return [f"{r.method} {r.url.host}{r.url.path}" for r in site.asked]


async def test_a_post_keeps_its_title_subreddit_and_author(
    serve: Callable[[Handler], None],
) -> None:
    site = Reddit()
    serve(site)
    content = await RedditExtractor().extract(
        f"https://www.reddit.com{TEXT}/?utm_source=share", "for later"
    )
    assert content.title == POSTS[TEXT][0]
    assert content.author == "alice"
    assert content.site_name == "r/AskHistorians"
    assert content.raw_text == (
        f"Title: {POSTS[TEXT][0]}\n\nSubreddit: r/AskHistorians\n\nAuthor: u/alice"
        "\n\nUser note:\nfor later"
    )
    assert _asked(site) == ["GET www.reddit.com/oembed"]


async def test_a_deleted_author_is_left_out(serve: Callable[[Handler], None]) -> None:
    serve(Reddit())
    content = await RedditExtractor().extract(f"https://www.reddit.com{GALLERY}/")
    assert content.author is None
    assert content.raw_text == f"Title: {POSTS[GALLERY][0]}\n\nSubreddit: r/EarthPorn"


async def test_reddit_is_asked_as_this_app_and_never_as_a_browser(
    serve: Callable[[Handler], None],
) -> None:
    site = Reddit()
    serve(site)
    await RedditExtractor().extract("https://www.reddit.com/r/pics/s/AbC123")
    assert site.asked
    assert {r.headers["User-Agent"] for r in site.asked} == {reddit.USER_AGENT}


async def test_a_share_link_is_followed_to_its_post(serve: Callable[[Handler], None]) -> None:
    site = Reddit()
    serve(site)
    content = await RedditExtractor().extract("https://www.reddit.com/r/pics/s/AbC123")
    assert content.title == POSTS[IMAGE][0]
    oembed = [r for r in site.asked if r.url.path == "/oembed"]
    assert [r.url.params["url"] for r in oembed] == [f"https://www.reddit.com{IMAGE}/"]


async def test_a_short_link_is_followed_to_its_post(serve: Callable[[Handler], None]) -> None:
    site = Reddit()
    serve(site)
    content = await RedditExtractor().extract("https://redd.it/i1")
    assert content.title == POSTS[IMAGE][0]
    assert content.site_name == "r/pics"


async def test_a_share_link_that_cant_be_followed_still_saves_the_link(
    serve: Callable[[Handler], None],
) -> None:
    def blocked(request: httpx.Request) -> httpx.Response:
        raise webpage.NotPublic(request.url.host)

    serve(blocked)
    url = "https://www.reddit.com/r/pics/s/AbC123"
    content = await RedditExtractor().extract(url, "for later")
    assert content.raw_text == f"URL: {url}\n\nUser note:\nfor later"


async def test_when_reddit_answers_nothing_the_link_is_kept_and_the_reason_logged(
    serve: Callable[[Handler], None], caplog: pytest.LogCaptureFixture
) -> None:
    caplog.set_level(logging.WARNING)
    serve(Reddit(oembed=False))
    url = f"https://www.reddit.com{IMAGE}/"
    content = await RedditExtractor().extract(url, "for later")
    assert content.raw_text == f"URL: {url}\n\nUser note:\nfor later"
    assert content.site_name == "Reddit"
    warnings = [r.getMessage() for r in caplog.records if r.levelno == logging.WARNING]
    assert len(warnings) == 1
    assert "oEmbed" in warnings[0] and "404" in warnings[0]
