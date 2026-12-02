"""Smart Lists: filters the user saves and names, shown in the Library. A list
holds no items; the ones that match it are found each time, so it fills itself
as the user saves. `matching` is the one definition of a match, for the lists'
counts, the preview and `GET /items?list=`."""

from __future__ import annotations

import uuid
from collections.abc import Sequence
from typing import Annotated, Any

from fastapi import APIRouter, Depends, HTTPException, status
from sqlalchemy import (
    ColumnClause,
    ColumnElement,
    Text,
    and_,
    delete,
    exists,
    func,
    literal_column,
    or_,
    select,
)
from sqlalchemy.ext.asyncio import AsyncSession

from app.api.schemas import ItemSummary, ListFilter, ListPreview, SmartListIn, SmartListOut
from app.db.models import Item, SmartList, User
from app.db.session import get_session
from app.deps import get_current_user

router = APIRouter(prefix="/lists", tags=["lists"])

MAX_LISTS = 50
PREVIEW_ITEMS = 3

# The generated tsvector over an item's title, summary, text, people, handles
# and brands (alembic 0001); not mapped on the model.
_FTS_DOC: ColumnClause[Any] = literal_column("items.fts_doc")


def _word(word: str) -> ColumnElement[bool]:
    """The item says the word (or phrase), stemmed as search stems it, or one
    of its tags holds it as whole parts of the slug: tags are slugs, so
    "System Design" finds `system-design`, and "design" finds it too, but
    "sign" doesn't, nor "ai" `email`."""
    said = _FTS_DOC.op("@@")(func.phraseto_tsquery(literal_column("'english'::regconfig"), word))
    tag = func.unnest(Item.tags, type_=Text).column_valued("tag")
    slug = "-".join(word.lower().split())
    # A hyphen at each end of both, so a match starts and ends at a part's edge.
    parts = func.concat("-", func.replace(func.lower(tag), " ", "-"), "-")
    tagged = exists().where(parts.contains(f"-{slug}-", autoescape=True))
    return or_(said, tagged)


def matching(
    words: Sequence[str], sources: Sequence[str], kinds: Sequence[str], done: bool | None
) -> ColumnElement[bool]:
    """Whether a ready item matches the filter: any of the words, one of the
    sources and one of the kinds, each only when given, and done or not done
    when `done` says. Scope it to the user's items yourself."""
    conditions: list[ColumnElement[bool]] = [Item.status == "ready"]
    if words:
        conditions.append(or_(*(_word(w) for w in words)))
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
    """The user's list, or 404, which says nothing of other users' lists."""
    smart_list = await session.get(SmartList, list_id)
    if smart_list is None or smart_list.user_id != user.id:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="List not found")
    return smart_list


async def _counts(
    session: AsyncSession, user_id: uuid.UUID, lists: Sequence[SmartList]
) -> list[int]:
    """How many of the user's items match each list, in one pass over them."""
    if not lists:
        return []
    row = (
        await session.execute(
            select(*(func.count().filter(list_matching(sl)) for sl in lists)).where(
                Item.user_id == user_id
            )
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
    session: Annotated[AsyncSession, Depends(get_session)],
    current_user: Annotated[User, Depends(get_current_user)],
) -> list[SmartListOut]:
    """The user's lists, oldest first, each with how many items match it now."""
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
    return [_out(sl, n) for sl, n in zip(lists, counts, strict=True)]


@router.post("", response_model=SmartListOut, status_code=status.HTTP_201_CREATED)
async def create_list(
    body: SmartListIn,
    session: Annotated[AsyncSession, Depends(get_session)],
    current_user: Annotated[User, Depends(get_current_user)],
) -> SmartListOut:
    # The user's row is held while counting, so two creates at once can't
    # both take the last place.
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
    """What a list with this filter would hold: how many items, and the
    newest three."""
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
