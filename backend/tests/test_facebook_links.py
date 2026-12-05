"""A shared Facebook link saves the post it points to. Facebook answers a
browser's share link with a page that only redirects (by script and a meta
refresh) and says nothing, and a link-preview client or a crawler with a
redirect to the post and a page whose meta tags describe it."""

from collections.abc import Callable

import httpx
import pytest

from app.extractors.webpage import (
    GOOGLEBOT,
    LINK_PREVIEW,
    SAFARI,
    WebpageExtractor,
    is_facebook_link,
)
from tests.conftest import Handler

SHARE = "https://www.facebook.com/share/v/1A5VPdu3hK/?mibextid=wwXIfr"
REEL = "https://www.facebook.com/reel/1199460056079017/?fs=e&mibextid=wwXIfr"
PICTURE = "https://scontent-iad3-1.xx.fbcdn.net/v/t15.5256-10/906628196_n.jpg"
TITLE = "1.8M views · 45K reactions | Is Ravana really glorified? | Ok Fine I Will Explain"
REDIRECTING = (
    f'<html><head><title>Redirecting...</title><meta http-equiv="refresh" content="0;url={REEL}">'
    f'</head><body><script>window.location.replace("{REEL}")</script></body></html>'
)
CAPTION = "Is Ravana really glorified? #ramayana"
LOGIN = "https://www.facebook.com/login/?next=https%3A%2F%2Fwww.facebook.com%2Fshare%2Fv%2F1A5VPdu3hK%2F"


def _post(title: str, description: str) -> str:
    return (
        f'<html><head><title>Is Ravana really glorified?</title><meta property="og:title" '
        f'content="{title}"><meta property="og:description" content="{description}">'
        f'<meta property="og:image" content="{PICTURE}"></head><body></body></html>'
    )


def _html(text: str) -> httpx.Response:
    return httpx.Response(200, text=text, headers={"Content-Type": "text/html"})


class Facebook:
    """Facebook as it answers a share link: a redirecting page for a browser
    and a redirect for anything else. `blocks` are the clients it turns away.
    Keeps who asked for what."""

    def __init__(
        self,
        blocks: tuple[str, ...] = (),
        title: str = TITLE,
        description: str = CAPTION,
        login: bool = False,
    ) -> None:
        self.blocks = blocks
        self.login = login
        self.post = _post(title, description)
        self.asked: list[tuple[str, str]] = []

    def __call__(self, request: httpx.Request) -> httpx.Response:
        agent = request.headers["User-Agent"]
        self.asked.append((agent, request.url.host + request.url.path))
        if agent in self.blocks:
            return httpx.Response(429)
        if request.url.host == "bit.ly":
            return httpx.Response(302, headers={"Location": SHARE})
        if request.url.path.startswith("/share/"):
            if agent == SAFARI and self.login:
                return httpx.Response(302, headers={"Location": LOGIN})
            if agent == SAFARI:
                return _html(REDIRECTING)
            return httpx.Response(302, headers={"Location": REEL})
        if request.url.path.startswith("/login/"):
            return _html("<html><head><title>Log in to Facebook</title></head></html>")
        if request.url.path.endswith(".pdf"):
            return httpx.Response(
                200, content=b"%PDF-1.7 menu", headers={"Content-Type": "application/pdf"}
            )
        return _html(self.post)


def test_a_facebook_link_is_known_by_its_host() -> None:
    for url in (
        SHARE,
        "https://facebook.com/watch/?v=1199460056079017",
        "https://m.facebook.com/story.php?story_fbid=1&id=2",
        "https://web.facebook.com/reel/1199460056079017",
        "https://fb.watch/vXyZ12AbC/",
        "https://fb.com/reel/1199460056079017",
        "https://www.fb.com/share/v/1A5VPdu3hK/",
        "https://FB.ME/e/abc",
        "https://www.facebook.com./share/v/1A5VPdu3hK/",
    ):
        assert is_facebook_link(url), url
    for url in (
        "https://notfacebook.com/share/v/1A5VPdu3hK/",
        "https://facebook.com.example.net/share/v/1A5VPdu3hK/",
        "https://example.com/www.facebook.com/share",
        "https://scontent-iad3-1.xx.fbcdn.net/v/picture.jpg",
    ):
        assert not is_facebook_link(url), url


async def test_a_facebook_share_link_saves_the_post_it_points_to(
    serve: Callable[[Handler], None],
) -> None:
    facebook = Facebook()
    serve(facebook)
    content = await WebpageExtractor().extract(SHARE)
    assert content.title == TITLE
    assert content.raw_text == f"Title: {TITLE}\n\nSummary: {CAPTION}"
    assert content.thumbnail_url == PICTURE
    # Asked as a link preview: a browser would get the redirecting page.
    assert facebook.asked == [
        (LINK_PREVIEW, "www.facebook.com/share/v/1A5VPdu3hK/"),
        (LINK_PREVIEW, "www.facebook.com/reel/1199460056079017/"),
    ]


async def test_a_facebook_link_is_asked_as_a_crawler_when_the_preview_is_turned_away(
    serve: Callable[[Handler], None],
) -> None:
    facebook = Facebook(blocks=(LINK_PREVIEW,))
    serve(facebook)
    content = await WebpageExtractor().extract(SHARE)
    assert content.title == TITLE
    # Never as a browser: its redirecting page would be saved as the item.
    assert [agent for agent, _ in facebook.asked] == [LINK_PREVIEW, GOOGLEBOT, GOOGLEBOT]


async def test_a_link_that_leads_to_facebook_is_asked_again_as_a_preview(
    serve: Callable[[Handler], None],
) -> None:
    facebook = Facebook()
    serve(facebook)
    content = await WebpageExtractor().extract("https://bit.ly/3fBsHaRe")
    assert content.title == TITLE
    assert content.thumbnail_url == PICTURE
    # Any other link is asked as a browser first, which lands on the
    # redirecting page; the link is then asked again as a link preview.
    assert facebook.asked == [
        (SAFARI, "bit.ly/3fBsHaRe"),
        (SAFARI, "www.facebook.com/share/v/1A5VPdu3hK/"),
        (LINK_PREVIEW, "bit.ly/3fBsHaRe"),
        (LINK_PREVIEW, "www.facebook.com/share/v/1A5VPdu3hK/"),
        (LINK_PREVIEW, "www.facebook.com/reel/1199460056079017/"),
    ]


async def test_a_link_that_leads_to_facebooks_login_still_saves_the_post(
    serve: Callable[[Handler], None],
) -> None:
    # The browser is sent on to the login page, which names no post: the link
    # itself is asked again, so the preview reaches the post through it.
    serve(Facebook(login=True))
    content = await WebpageExtractor().extract("https://bit.ly/3fBsHaRe")
    assert content.title == TITLE
    assert content.thumbnail_url == PICTURE


async def test_a_pdf_a_link_led_to_on_facebook_is_kept(
    serve: Callable[[Handler], None],
) -> None:
    def handler(request: httpx.Request) -> httpx.Response:
        if request.url.host == "bit.ly":
            return httpx.Response(302, headers={"Location": "https://www.facebook.com/menu.pdf"})
        return facebook(request)

    facebook = Facebook()
    serve(handler)
    content = await WebpageExtractor().extract("https://bit.ly/3fBsHaRe")
    assert content.pdf == b"%PDF-1.7 menu"
    # A file isn't a redirecting page: nothing is asked again.
    assert facebook.asked == [(SAFARI, "www.facebook.com/menu.pdf")]


async def test_a_caption_in_paragraphs_stays_one_section(
    serve: Callable[[Handler], None],
) -> None:
    # Facebook's title and description both carry the caption, blank lines
    # and all; the app's reader splits sections at blank lines.
    serve(
        Facebook(
            title="1.8M views | Is Ravana really glorified?\n\n#ravana",
            description="Is Ravana really glorified?\n\n\n#ramayana  \n\nCredit - Ok Fine",
        )
    )
    content = await WebpageExtractor().extract(SHARE)
    assert content.title == "1.8M views | Is Ravana really glorified?\n#ravana"
    assert content.raw_text == (
        "Title: 1.8M views | Is Ravana really glorified?\n#ravana\n\n"
        "Summary: Is Ravana really glorified?\n#ramayana\nCredit - Ok Fine"
    )


async def test_a_facebook_link_facebook_fails_on_is_tried_again_later(
    serve: Callable[[Handler], None],
) -> None:
    asked: list[str] = []

    def failing(request: httpx.Request) -> httpx.Response:
        asked.append(request.headers["User-Agent"])
        return httpx.Response(503)

    serve(failing)
    # Raised, so the job retries it, instead of asking as a browser.
    with pytest.raises(httpx.HTTPStatusError):
        await WebpageExtractor().extract(SHARE)
    assert asked == [LINK_PREVIEW]


async def test_a_post_a_crawler_reached_is_not_asked_for_again(
    serve: Callable[[Handler], None],
) -> None:
    # The browser is turned away, so the shortener is followed as Googlebot,
    # which Facebook answers with the post: that page is kept as it is.
    facebook = Facebook(blocks=(SAFARI,))
    serve(facebook)
    content = await WebpageExtractor().extract("https://bit.ly/3fBsHaRe")
    assert content.title == TITLE
    assert facebook.asked == [
        (SAFARI, "bit.ly/3fBsHaRe"),
        (GOOGLEBOT, "bit.ly/3fBsHaRe"),
        (GOOGLEBOT, "www.facebook.com/share/v/1A5VPdu3hK/"),
        (GOOGLEBOT, "www.facebook.com/reel/1199460056079017/"),
    ]


async def test_a_note_in_paragraphs_stays_one_section(
    serve: Callable[[Handler], None],
) -> None:
    serve(Facebook())
    content = await WebpageExtractor().extract(SHARE, share_text="Watch\n\nlater  \n\n\nwith Sam")
    assert content.raw_text == (
        f"Title: {TITLE}\n\nSummary: {CAPTION}\n\nUser note:\nWatch\nlater\nwith Sam"
    )


async def test_a_post_read_through_the_reader_stays_one_section(
    serve: Callable[[Handler], None],
) -> None:
    # Facebook turns both away; the reader's markdown keeps paragraphs apart
    # with blank lines, which would split the body into sections.
    asked: list[str] = []

    def handler(request: httpx.Request) -> httpx.Response:
        asked.append(request.headers["User-Agent"])
        if request.url.host == "r.jina.ai":
            return httpx.Response(
                200,
                text=f"Title: {CAPTION}\nURL Source: {SHARE}\n\nMarkdown Content:\n"
                "Is Ravana really glorified?\n\n\nCredit - Ok Fine\n",
            )
        return httpx.Response(429)

    serve(handler)
    content = await WebpageExtractor().extract(SHARE, share_text="for\n\nlater")
    assert content.raw_text == (
        f"Title: {CAPTION}\n\nBody:\nIs Ravana really glorified?\nCredit - Ok Fine"
        "\n\nUser note:\nfor\nlater"
    )
    # Never as a browser, even when both are turned away.
    assert SAFARI not in asked
    assert asked[:2] == [LINK_PREVIEW, GOOGLEBOT]
