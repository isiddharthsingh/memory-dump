from __future__ import annotations

import uuid
from collections.abc import Callable, Sequence
from typing import Annotated, Any

from fastapi import APIRouter, Depends, HTTPException, Request, Response, status
from pydantic import RootModel
from sqlalchemy import (
    ColumnElement,
    Text,
    and_,
    delete,
    exists,
    func,
    literal_column,
    or_,
    select,
    true,
)
from sqlalchemy.ext.asyncio import AsyncSession

from app.api.cached import cached_json
from app.api.schemas import ItemSummary, ListFilter, ListPreview, SmartListIn, SmartListOut
from app.db.models import Item, SmartList, User
from app.db.session import get_session
from app.deps import get_current_user

router = APIRouter(prefix="/lists", tags=["lists"])

MAX_LISTS = 50
PREVIEW_ITEMS = 3

_Lists = RootModel[list[SmartListOut]]

_FTS_DOC = Item.__table__.c.fts_doc


def _said(doc: ColumnElement[Any], word: str) -> ColumnElement[bool]:
    return doc.op("@@")(func.phraseto_tsquery(literal_column("'english'::regconfig"), word))


def _slug(word: str) -> str:
    return f"-{'-'.join(word.lower().split())}-"


def _word(word: str) -> ColumnElement[bool]:
    tag = func.unnest(Item.tags, type_=Text).column_valued("tag")
    parts = func.concat("-", func.replace(func.lower(tag), " ", "-"), "-")
    tagged = exists().where(parts.contains(_slug(word), autoescape=True))
    return or_(_said(_FTS_DOC, word), tagged)


def matching(
    words: Sequence[str],
    sources: Sequence[str],
    kinds: Sequence[str],
    done: bool | None,
    has_word: Callable[[str], ColumnElement[bool]] = _word,
) -> ColumnElement[bool]:
    conditions: list[ColumnElement[bool]] = [Item.status == "ready"]
    if words:
        conditions.append(or_(*(has_word(w) for w in words)))
    if sources:
        conditions.append(Item.source.in_(sources))
    if kinds:
        conditions.append(Item.kind.in_(kinds))
    if done is not None:
        conditions.append(Item.done_at.is_not(None) if done else Item.done_at.is_(None))
    return and_(*conditions)


def list_matching(smart_list: SmartList) -> ColumnElement[bool]:
    return matching(smart_list.words, smart_list.sources, smart_list.kinds, smart_list.done)


async def owned_list(session: AsyncSession, list_id: uuid.UUID, user: User) -> SmartList:
    smart_list = await session.get(SmartList, list_id)
    if smart_list is None or smart_list.user_id != user.id:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="List not found")
    return smart_list


async def _counts(
    session: AsyncSession, user_id: uuid.UUID, lists: Sequence[SmartList]
) -> list[int]:
    if not lists:
        return []
    # A test on the stored columns unpacks them again for every word. ts_delete finds nothing to
    # delete and returns the text unpacked, and OFFSET keeps Postgres from inlining it back.
    tags = func.array_to_string(func.nullif(Item.tags, literal_column("'{}'")), "-\n-", "")
    once = (
        select(
            func.ts_delete(_FTS_DOC, "").label("doc"),
            func.replace(func.lower("-" + tags + "-"), " ", "-").label("tags"),
        )
        .correlate(Item)
        .offset(0)
        .lateral()
    )

    def has_word(word: str) -> ColumnElement[bool]:
        return or_(_said(once.c.doc, word), func.strpos(once.c.tags, _slug(word)) > 0)

    counts = (
        func.count().filter(matching(sl.words, sl.sources, sl.kinds, sl.done, has_word))
        for sl in lists
    )
    row = (
        await session.execute(
            select(*counts)
            .select_from(Item)
            .join(once, true())
            .where(Item.user_id == user_id, Item.status == "ready")
        )
    ).one()
    return [int(n) for n in row]


def _out(smart_list: SmartList, count: int) -> SmartListOut:
    return SmartListOut(
        id=smart_list.id,
        name=smart_list.name,
        words=smart_list.words,
        sources=smart_list.sources,
        kinds=smart_list.kinds,
        done=smart_list.done,
        count=count,
        created_at=smart_list.created_at,
        updated_at=smart_list.updated_at,
    )


@router.get("", response_model=list[SmartListOut])
async def get_lists(
    request: Request,
    session: Annotated[AsyncSession, Depends(get_session)],
    current_user: Annotated[User, Depends(get_current_user)],
) -> Response:
    lists = (
        (
            await session.execute(
                select(SmartList)
                .where(SmartList.user_id == current_user.id)
                .order_by(SmartList.created_at, SmartList.id)
            )
        )
        .scalars()
        .all()
    )
    counts = await _counts(session, current_user.id, lists)
    out = [_out(sl, n) for sl, n in zip(lists, counts, strict=True)]
    return cached_json(request, _Lists(out))


@router.post("", response_model=SmartListOut, status_code=status.HTTP_201_CREATED)
async def create_list(
    body: SmartListIn,
    session: Annotated[AsyncSession, Depends(get_session)],
    current_user: Annotated[User, Depends(get_current_user)],
) -> SmartListOut:
    await session.execute(select(User.id).where(User.id == current_user.id).with_for_update())
    held = await session.scalar(select(func.count()).where(SmartList.user_id == current_user.id))
    if (held or 0) >= MAX_LISTS:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_CONTENT,
            detail=f"You can keep at most {MAX_LISTS} lists. Delete one to make another.",
        )
    smart_list = SmartList(user_id=current_user.id, **body.model_dump())
    session.add(smart_list)
    await session.commit()
    await session.refresh(smart_list)
    [count] = await _counts(session, current_user.id, [smart_list])
    return _out(smart_list, count)


@router.post("/preview", response_model=ListPreview)
async def preview_list(
    body: ListFilter,
    session: Annotated[AsyncSession, Depends(get_session)],
    current_user: Annotated[User, Depends(get_current_user)],
) -> ListPreview:
    where = and_(
        Item.user_id == current_user.id,
        matching(body.words, body.sources, body.kinds, body.done),
    )
    count = await session.scalar(select(func.count()).select_from(Item).where(where))
    newest = (
        await session.execute(
            select(Item)
            .where(where)
            .order_by(Item.created_at.desc(), Item.id.desc())
            .limit(PREVIEW_ITEMS)
        )
    ).scalars()
    return ListPreview(
        count=count or 0, items=[ItemSummary.model_validate(item) for item in newest]
    )


@router.put("/{list_id}", response_model=SmartListOut)
async def update_list(
    list_id: uuid.UUID,
    body: SmartListIn,
    session: Annotated[AsyncSession, Depends(get_session)],
    current_user: Annotated[User, Depends(get_current_user)],
) -> SmartListOut:
    smart_list = await owned_list(session, list_id, current_user)
    for field, value in body.model_dump().items():
        setattr(smart_list, field, value)
    await session.commit()
    await session.refresh(smart_list)
    [count] = await _counts(session, current_user.id, [smart_list])
    return _out(smart_list, count)


@router.delete("/{list_id}", status_code=status.HTTP_204_NO_CONTENT)
async def delete_list(
    list_id: uuid.UUID,
    session: Annotated[AsyncSession, Depends(get_session)],
    current_user: Annotated[User, Depends(get_current_user)],
) -> None:
    smart_list = await owned_list(session, list_id, current_user)
    await session.execute(delete(SmartList).where(SmartList.id == smart_list.id))
    await session.commit()
