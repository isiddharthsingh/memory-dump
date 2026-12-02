from __future__ import annotations

import uuid
from datetime import UTC, datetime, timedelta
from typing import Annotated, Any, Literal

from pydantic import (
    AfterValidator,
    AwareDatetime,
    BaseModel,
    ConfigDict,
    Field,
    HttpUrl,
    StringConstraints,
    field_validator,
    model_validator,
)

from app.ai.analyze import KINDS
from app.ai.retrieval import SOURCES


class IngestRequest(BaseModel):
    url: HttpUrl
    share_text: str | None = Field(default=None, max_length=20_000)


class ItemSummary(BaseModel):
    model_config = ConfigDict(from_attributes=True)

    id: uuid.UUID
    url: str
    source: str
    status: str
    title: str | None
    summary: str | None
    thumbnail_url: str | None
    tags: list[str] | None
    error: str | None = None
    created_at: datetime
    # What the save is for: place, recipe, product, media, howto or other.
    # Null until an item analysed before kinds is classified.
    kind: str | None = None
    # When the user marked it done; null while it isn't.
    done_at: datetime | None = None
    # When the user asked to be reminded of it; null when they didn't.
    remind_at: datetime | None = None


class ItemDetail(ItemSummary):
    # What its kind keeps: `places` ([{name, address}]), `ingredients`,
    # `steps`, `price`.
    details: dict[str, Any] | None = None
    raw_text: str | None
    people: list[str] | None
    handles: list[str] | None
    brands_products: list[str] | None
    topics: list[str] | None
    share_text: str | None


class ItemPatch(BaseModel):
    share_text: str | None = Field(default=None, max_length=20_000)


class ItemDone(BaseModel):
    done: bool


# A reminder is at most this far ahead: five years, leap days included.
MAX_REMINDER_AHEAD = timedelta(days=1827)


class ItemReminder(BaseModel):
    """When to remind the user of the item: ISO 8601 with an offset. Null, or
    left out (the app's encoder drops a nil), clears it."""

    at: AwareDatetime | None = None

    @field_validator("at", mode="before")
    @classmethod
    def _text(cls, value: Any) -> Any:
        # A JSONEncoder writes a Date as a number of seconds since 2001 by
        # default, which would be read as seconds since 1970: refuse it.
        if isinstance(value, int | float):
            raise ValueError("a time is an ISO 8601 string with an offset")
        return value

    @field_validator("at")
    @classmethod
    def _soon_enough(cls, value: datetime | None) -> datetime | None:
        if value is not None and value > datetime.now(UTC) + MAX_REMINDER_AHEAD:
            raise ValueError("a reminder can be at most 5 years ahead")
        return value


class ItemProgress(BaseModel):
    """How many of the user's ready items of a kind there are, and how many
    are done."""

    total: int
    done: int


class PlaceOut(BaseModel):
    """One place a saved item names, for the map."""

    item: uuid.UUID
    title: str | None
    name: str
    address: str
    done: bool
    # When the item was saved, and from where (its source).
    saved: datetime
    source: str


def _one_of(allowed: tuple[str, ...]) -> AfterValidator:
    def check(value: str) -> str:
        if value not in allowed:
            raise ValueError(f"must be one of {', '.join(allowed)}")
        return value

    return AfterValidator(check)


def _unique[T](values: list[T]) -> list[T]:
    return list(dict.fromkeys(values))


ListWord = Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=40)]


class ListFilter(BaseModel):
    """What a smart list holds: ready items matching any of `words` (in their
    text or tags), from one of `sources`, of one of `kinds`, done or not.
    Empty means any. Keys are single words because the app sends request
    bodies without snake_case conversion; a filter left out is empty, `done`
    null, as the app's encoder drops nils."""

    words: Annotated[list[ListWord], Field(max_length=10), AfterValidator(_unique)] = Field(
        default_factory=list
    )
    sources: Annotated[
        list[Annotated[str, _one_of(SOURCES)]], Field(max_length=8), AfterValidator(_unique)
    ] = Field(default_factory=list)
    kinds: Annotated[
        list[Annotated[str, _one_of(KINDS)]], Field(max_length=6), AfterValidator(_unique)
    ] = Field(default_factory=list)
    # Null: done or not. False: not done yet. True: done only.
    done: bool | None = None


class SmartListIn(ListFilter):
    name: Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=60)]


class SmartListOut(BaseModel):
    model_config = ConfigDict(from_attributes=True)

    id: uuid.UUID
    name: str
    words: list[str]
    sources: list[str]
    kinds: list[str]
    done: bool | None
    # How many items match it now.
    count: int
    created_at: datetime
    updated_at: datetime


class ListPreview(BaseModel):
    """How many items a filter matches, and the newest three."""

    count: int
    items: list[ItemSummary]


class BriefTheme(BaseModel):
    name: str
    # How many of the week's saves belong to it.
    count: int
    # A sentence or two, citing saves as `[item:<id>]`.
    text: str
    items: list[uuid.UUID]


class BriefOut(BaseModel):
    """The weekly page: what the user's saves between `starts_at` and
    `ends_at` were about, which repeat something saved before, and which to
    try. `items` holds every item it names that still exists."""

    # `try` is a Python keyword: the field is `try_`, sent as `try`.
    model_config = ConfigDict(serialize_by_alias=True, validate_by_name=True)

    id: uuid.UUID
    starts_at: datetime
    ends_at: datetime
    saves: int
    themes: list[BriefTheme]
    repeats: list[uuid.UUID]
    try_: list[uuid.UUID] = Field(alias="try")
    items: list[ItemSummary]
    created_at: datetime


class IngestResponse(BaseModel):
    item: ItemSummary


class SearchRequest(BaseModel):
    q: str = Field(min_length=1, max_length=1_000)
    limit: int = Field(default=10, ge=1, le=50)


class SearchHit(BaseModel):
    kind: str  # "item" | "topic_page"
    id: uuid.UUID
    title: str | None
    url: str | None = None
    slug: str | None = None
    snippet: str
    score: float


class SearchResponse(BaseModel):
    hits: list[SearchHit]


class AskTurn(BaseModel):
    """An earlier question in the chat and its answer, for a follow-up."""

    question: str = Field(max_length=20_000)
    answer: str = Field(default="", max_length=200_000)


class AskRequest(BaseModel):
    """Keys are single words because the app sends request bodies without
    snake_case conversion."""

    question: str = Field(min_length=1, max_length=10_000)
    # Oldest first; only the last few are used.
    history: list[AskTurn] = Field(default_factory=list, max_length=500)
    # Ask about one item, or one wiki page and the items it was written from.
    item: uuid.UUID | None = None
    topic: str | None = Field(default=None, min_length=1, max_length=255)
    # The app's time zone (an IANA name), whose days "today" and "saved
    # yesterday" mean; UTC without it.
    zone: str | None = Field(default=None, max_length=64)

    @model_validator(mode="after")
    def _one_scope(self) -> AskRequest:
        if self.item is not None and self.topic is not None:
            raise ValueError("ask about an item or a topic, not both")
        return self


class CitationOut(BaseModel):
    kind: str
    id: uuid.UUID
    title: str | None = None
    url: str | None = None
    slug: str | None = None


class AskResponse(BaseModel):
    answer: str
    citations: list[CitationOut]


class ChatError(BaseModel):
    title: str = Field(max_length=500)
    detail: str = Field(default="", max_length=4000)


class ChatTurn(BaseModel):
    """One question and its answer. Keys are single words because the app
    sends request bodies without snake_case conversion."""

    id: uuid.UUID
    question: str = Field(min_length=1, max_length=20_000)
    answer: str = Field(default="", max_length=200_000)
    citations: list[CitationOut] = Field(default_factory=list, max_length=200)
    # "streaming" is saved when the question is asked, so it isn't lost if
    # the app quits before the answer finishes.
    status: Literal["streaming", "done", "failed"]
    error: ChatError | None = None


class ChatIn(BaseModel):
    turns: list[ChatTurn] = Field(min_length=1, max_length=500)
    # The version the app last saw (0 for a chat it is creating): a save over a
    # newer one is refused with 409. Without it the save always wins.
    version: int | None = Field(default=None, ge=0)


class ChatSummary(BaseModel):
    id: uuid.UUID
    questions: list[str]
    created_at: datetime
    updated_at: datetime
    version: int


class ChatOut(BaseModel):
    id: uuid.UUID
    turns: list[ChatTurn]
    created_at: datetime
    updated_at: datetime
    version: int


class TopicPageSummary(BaseModel):
    model_config = ConfigDict(from_attributes=True)

    id: uuid.UUID
    slug: str
    title: str
    backlinks: list[str] | None
    source_item_ids: list[uuid.UUID] | None
    version: int
    updated_at: datetime


class Correction(BaseModel):
    """Something the user said a wiki page gets wrong."""

    id: uuid.UUID
    text: str
    at: datetime


class CorrectionIn(BaseModel):
    text: Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=2_000)]


class TopicPageDetail(TopicPageSummary):
    body_md: str
    # Oldest first; every rewrite of the page agrees with them.
    corrections: list[Correction] | None = None


class ItemChanges(BaseModel):
    """What changed in the library since a `since`. `full` means the
    deletions from then aren't all kept any more: walk the list instead."""

    full: bool
    changed: list[uuid.UUID]
    deleted: list[uuid.UUID]
    # Pass back as `since` next time. UTC, ending in Z (no "+" to escape).
    until: str


class RelatedResponse(BaseModel):
    in_wiki: list[TopicPageSummary]
    related: list[ItemSummary]
