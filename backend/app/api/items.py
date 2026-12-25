import contextlib
import json
import logging
import uuid
from datetime import UTC, datetime, timedelta
from typing import Annotated

from fastapi import APIRouter, Depends, HTTPException, Query, Request, Response, status
from pydantic import RootModel
from redis.exceptions import RedisError
from sqlalchemy import delete, func, select, tuple_, update
from sqlalchemy.dialects.postgresql import insert as pg_insert
from sqlalchemy.ext.asyncio import AsyncSession

from app import kv, thumbnails
from app.ai import routing
from app.ai.analyze import KINDS
from app.api.cached import cached_json
from app.api.lists import list_matching, owned_list
from app.api.schemas import (
    BusyCount,
    ItemChanges,
    ItemDetail,
    ItemDone,
    ItemPatch,
    ItemProgress,
    ItemReminder,
    ItemSummary,
    PlaceOut,
    RelatedResponse,
    TopicPageSummary,
)
from app.auth.rate_limit import rate_limit
from app.db.models import (
    BUSY_STATUSES,
    TOMBSTONE_DAYS,
    Item,
    ItemChunk,
    ItemTombstone,
    TopicPage,
    User,
)
from app.db.session import get_session
from app.deps import get_current_user
from app.errors import ConsentRequired
from app.queue import enqueue, enqueue_ingest, forget_job_id
from app.storage import get_storage

log = logging.getLogger(__name__)

router = APIRouter(prefix="/items", tags=["items"])

_ingest_rate_limit = rate_limit("ingest", "rate_limit_ingest_per_hour")

TAGS_TTL_S = 300
# /items/changes looks back this much further than `since`: a change made in a
# transaction that began before the last call but committed after it carries
# an earlier updated_at than that call's `until`.
CHANGES_OVERLAP = timedelta(seconds=60)

_Summaries = RootModel[list[ItemSummary]]
_Places = RootModel[list[PlaceOut]]
_Tags = RootModel[dict[str, list[dict[str, int | str]]]]


async def _get_owned_item(session: AsyncSession, item_id: uuid.UUID, user: User) -> Item:
    item = await session.get(Item, item_id)
    if item is None or item.user_id != user.id:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Item not found")
    return item


@router.get("", response_model=list[ItemSummary])
async def list_items(
    request: Request,
    session: Annotated[AsyncSession, Depends(get_session)],
    current_user: Annotated[User, Depends(get_current_user)],
    limit: int = Query(50, ge=1, le=200),
    before: Annotated[
        uuid.UUID | None,
        Query(
            description="Id of the last item of the previous page. Pages stay put "
            "while items are saved or deleted, which offset can't promise."
        ),
    ] = None,
    offset: int = Query(0, ge=0, description="Older paging; use `before`."),
    status_filter: str | None = Query(None, alias="status"),
    tag: str | None = Query(None, description="Filter by tag (exact match)"),
    source: str | None = Query(
        None, description="Filter by source: youtube, twitter, instagram, reddit, web"
    ),
    kind: str | None = Query(
        None, description="Filter by kind: place, recipe, product, media, howto, other"
    ),
    done: bool | None = Query(None, description="Only items marked done, or only those not"),
    reminder: bool | None = Query(
        None, description="Only items with a reminder set, or only those without"
    ),
    list_id: Annotated[
        uuid.UUID | None, Query(alias="list", description="Only items matching this smart list")
    ] = None,
) -> Response:
    stmt = select(Item).where(Item.user_id == current_user.id)
    if list_id is not None:
        stmt = stmt.where(list_matching(await owned_list(session, list_id, current_user)))
    if status_filter:
        stmt = stmt.where(Item.status == status_filter)
    if source:
        stmt = stmt.where(Item.source == source)
    if kind:
        stmt = stmt.where(Item.kind == kind)
    if done is not None:
        stmt = stmt.where(Item.done_at.is_not(None) if done else Item.done_at.is_(None))
    if reminder is not None:
        stmt = stmt.where(Item.remind_at.is_not(None) if reminder else Item.remind_at.is_(None))
    if tag:
        stmt = stmt.where(Item.tags.any(tag))  # type: ignore[arg-type]
    if before is not None:
        anchor = await _anchor(session, current_user.id, before)
        stmt = stmt.where(tuple_(Item.created_at, Item.id) < tuple_(*anchor))
    elif offset:
        stmt = stmt.offset(offset)
    stmt = stmt.order_by(Item.created_at.desc(), Item.id.desc()).limit(limit)
    result = await session.execute(stmt)
    unfiltered = not (status_filter or tag or source or kind or list_id) and (
        done is None and reminder is None
    )
    answer = cached_json(request, _Summaries.model_validate(result.scalars().all()))
    if before is None and not offset and unfiltered:
        answer.headers["X-Item-Count"] = str(current_user.item_count)
    return answer


async def _anchor(
    session: AsyncSession, user_id: uuid.UUID, item_id: uuid.UUID
) -> tuple[datetime, uuid.UUID]:
    created = await session.scalar(
        select(Item.created_at).where(Item.id == item_id, Item.user_id == user_id)
    ) or await session.scalar(
        select(ItemTombstone.created_at).where(
            ItemTombstone.item_id == item_id, ItemTombstone.user_id == user_id
        )
    )
    if created is None:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Unknown cursor")
    return created, item_id


@router.get("/tags", tags=["items"], response_model=dict[str, list[dict[str, int | str]]])
async def list_tags(
    request: Request,
    session: Annotated[AsyncSession, Depends(get_session)],
    current_user: Annotated[User, Depends(get_current_user)],
) -> Response:
    key = kv.tags_key(current_user.id)
    try:
        cached = await kv.redis().get(key)
    except RedisError:
        cached = None
    if cached:
        return cached_json(request, _Tags.model_validate({"tags": json.loads(cached)}))
    stmt = (
        select(func.unnest(Item.tags).label("tag"), func.count().label("n"))
        .where(Item.user_id == current_user.id)
        .where(Item.status == "ready")
        .where(Item.tags.is_not(None))
        .group_by("tag")
        .order_by(func.count().desc())
        .limit(200)
    )
    rows = (await session.execute(stmt)).all()
    tags: list[dict[str, int | str]] = [{"tag": r.tag, "count": r.n} for r in rows]
    with contextlib.suppress(RedisError):
        await kv.redis().set(key, json.dumps(tags), ex=TAGS_TTL_S)
    return cached_json(request, _Tags.model_validate({"tags": tags}))


PLACES_ITEMS = 500


@router.get("/places", response_model=list[PlaceOut])
async def list_places(
    request: Request,
    session: Annotated[AsyncSession, Depends(get_session)],
    current_user: Annotated[User, Depends(get_current_user)],
) -> Response:
    rows = await session.execute(
        select(Item.id, Item.title, Item.details, Item.done_at, Item.created_at, Item.source)
        .where(Item.user_id == current_user.id, Item.status == "ready", Item.kind == "place")
        .order_by(Item.created_at.desc(), Item.id.desc())
        .limit(PLACES_ITEMS)
    )
    places = [
        PlaceOut(
            item=row.id,
            title=row.title,
            name=place["name"],
            address=place.get("address") or "",
            done=row.done_at is not None,
            saved=row.created_at,
            source=row.source,
        )
        for row in rows
        for place in (row.details or {}).get("places") or []
    ]
    return cached_json(request, _Places(places))


@router.get("/progress", response_model=ItemProgress)
async def kind_progress(
    session: Annotated[AsyncSession, Depends(get_session)],
    current_user: Annotated[User, Depends(get_current_user)],
    kind: str = Query(pattern=f"^({'|'.join(KINDS)})$", description="One of the kinds"),
) -> ItemProgress:
    row = (
        await session.execute(
            select(func.count(), func.count(Item.done_at)).where(
                Item.user_id == current_user.id, Item.status == "ready", Item.kind == kind
            )
        )
    ).one()
    return ItemProgress(total=row[0], done=row[1])


@router.get("/busy", response_model=BusyCount)
async def busy_count(
    session: Annotated[AsyncSession, Depends(get_session)],
    current_user: Annotated[User, Depends(get_current_user)],
) -> BusyCount:
    count = await session.scalar(
        select(func.count()).where(Item.user_id == current_user.id, Item.status.in_(BUSY_STATUSES))
    )
    return BusyCount(count=count or 0)


@router.get("/changes", response_model=ItemChanges)
async def item_changes(
    session: Annotated[AsyncSession, Depends(get_session)],
    current_user: Annotated[User, Depends(get_current_user)],
    since: Annotated[datetime | None, Query(description="`until` from the previous call")] = None,
) -> ItemChanges:
    now = await session.scalar(select(func.now()))
    assert now is not None
    until = now.astimezone(UTC).isoformat().replace("+00:00", "Z")
    if since is not None and since.tzinfo is None:
        since = since.replace(tzinfo=UTC)
    if since is None or since < now - timedelta(days=TOMBSTONE_DAYS) + CHANGES_OVERLAP:
        return ItemChanges(full=True, changed=[], deleted=[], until=until)
    after = since - CHANGES_OVERLAP
    changed = await session.execute(
        select(Item.id).where(Item.user_id == current_user.id, Item.updated_at > after)
    )
    deleted = await session.execute(
        select(ItemTombstone.item_id).where(
            ItemTombstone.user_id == current_user.id, ItemTombstone.deleted_at > after
        )
    )
    return ItemChanges(
        full=False,
        changed=list(changed.scalars()),
        deleted=list(deleted.scalars()),
        until=until,
    )


@router.get("/{item_id}", response_model=ItemDetail)
async def get_item(
    item_id: uuid.UUID,
    request: Request,
    session: Annotated[AsyncSession, Depends(get_session)],
    current_user: Annotated[User, Depends(get_current_user)],
) -> Response:
    item = await _get_owned_item(session, item_id, current_user)
    return cached_json(request, ItemDetail.model_validate(item))


@router.patch("/{item_id}", response_model=ItemDetail, dependencies=[Depends(_ingest_rate_limit)])
async def patch_item(
    item_id: uuid.UUID,
    body: ItemPatch,
    session: Annotated[AsyncSession, Depends(get_session)],
    current_user: Annotated[User, Depends(get_current_user)],
) -> Item:
    item = await _get_owned_item(session, item_id, current_user)
    values: dict[str, object] = {}
    if body.share_text is not None:
        values["share_text"] = body.share_text or None
    rerun = not (item.url.startswith("file://") and item.upload_key is None)
    if rerun and current_user.ai_consent_at is None:
        raise ConsentRequired()
    if rerun:
        values.update(status="pending", error=None, ingest_generation=Item.ingest_generation + 1)
    if not values:
        return item
    await session.execute(update(Item).where(Item.id == item.id).values(**values))
    await session.commit()
    await session.refresh(item)
    if rerun:
        await enqueue_ingest(item.id, item.ingest_generation, upload=item.upload_key is not None)
    return item


@router.put("/{item_id}/done", response_model=ItemDetail)
async def set_done(
    item_id: uuid.UUID,
    body: ItemDone,
    session: Annotated[AsyncSession, Depends(get_session)],
    current_user: Annotated[User, Depends(get_current_user)],
) -> Item:
    item = await _get_owned_item(session, item_id, current_user)
    if body.done != (item.done_at is not None):
        item.done_at = datetime.now(UTC) if body.done else None
        await session.commit()
        await session.refresh(item)
    return item


@router.put("/{item_id}/reminder", response_model=ItemDetail)
async def set_reminder(
    item_id: uuid.UUID,
    body: ItemReminder,
    session: Annotated[AsyncSession, Depends(get_session)],
    current_user: Annotated[User, Depends(get_current_user)],
) -> Item:
    item = await _get_owned_item(session, item_id, current_user)
    if body.at != item.remind_at:
        item.remind_at = body.at
        await session.commit()
        await session.refresh(item)
    return item


@router.post(
    "/{item_id}/retry", response_model=ItemDetail, dependencies=[Depends(_ingest_rate_limit)]
)
async def retry_item(
    item_id: uuid.UUID,
    session: Annotated[AsyncSession, Depends(get_session)],
    current_user: Annotated[User, Depends(get_current_user)],
) -> Item:
    item = await _get_owned_item(session, item_id, current_user)
    if item.url.startswith("file://"):
        raise HTTPException(
            status_code=status.HTTP_409_CONFLICT,
            detail="Uploaded files can't be retried. Share the file again.",
        )
    await routing.resolve()
    await routing.voyage()
    await session.execute(
        update(Item)
        .where(Item.id == item.id)
        .values(status="pending", error=None, ingest_generation=Item.ingest_generation + 1)
    )
    await session.commit()
    await session.refresh(item)
    await enqueue_ingest(item.id, item.ingest_generation)
    return item


@router.get(
    "/{item_id}/thumbnail",
    response_class=Response,
    responses={200: {"content": {"image/jpeg": {}}}},
)
async def item_thumbnail(
    item_id: uuid.UUID,
    session: Annotated[AsyncSession, Depends(get_session)],
    current_user: Annotated[User, Depends(get_current_user)],
) -> Response:
    item = await _get_owned_item(session, item_id, current_user)
    missing = HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="No thumbnail")
    if item.thumbnail_url != thumbnails.path(item.id):
        raise missing
    await session.commit()
    try:
        jpeg = await get_storage().read(thumbnails.key(item_id))
    except FileNotFoundError:
        raise missing from None
    return Response(
        jpeg,
        media_type="image/jpeg",
        headers={"Cache-Control": "private, max-age=31536000, immutable"},
    )


@router.get("/{item_id}/related", response_model=RelatedResponse)
async def related_items(
    item_id: uuid.UUID,
    request: Request,
    session: Annotated[AsyncSession, Depends(get_session)],
    current_user: Annotated[User, Depends(get_current_user)],
    limit: int = Query(6, ge=1, le=20),
) -> Response:
    item = await _get_owned_item(session, item_id, current_user)

    wiki_stmt = (
        select(TopicPage)
        .where(TopicPage.user_id == current_user.id)
        .where(TopicPage.source_item_ids.any(item.id))  # type: ignore[arg-type]
        .order_by(TopicPage.updated_at.desc())
    )
    wiki_rows = (await session.execute(wiki_stmt)).scalars().all()

    centroid_subq = (
        select(func.avg(ItemChunk.embedding))
        .where(ItemChunk.item_id == item_id)
        .where(ItemChunk.embedding.is_not(None))
        .scalar_subquery()
    )
    RELATED_MAX_DISTANCE = 0.45
    neighbor_stmt = (
        select(
            Item,
            func.min(ItemChunk.embedding.cosine_distance(centroid_subq)).label("d"),
        )
        .join(ItemChunk, ItemChunk.item_id == Item.id)
        .where(Item.user_id == current_user.id)
        .where(Item.id != item_id)
        .where(Item.status == "ready")
        .where(ItemChunk.embedding.is_not(None))
        .group_by(Item.id)
        .having(func.min(ItemChunk.embedding.cosine_distance(centroid_subq)) < RELATED_MAX_DISTANCE)
        .order_by("d")
        .limit(limit)
    )
    rows = (await session.execute(neighbor_stmt)).all()
    related_items = [row[0] for row in rows if row[1] is not None]

    related = RelatedResponse(
        in_wiki=[TopicPageSummary.model_validate(tp) for tp in wiki_rows],
        related=[ItemSummary.model_validate(it) for it in related_items],
    )
    return cached_json(request, related)


@router.delete("/{item_id}", status_code=status.HTTP_204_NO_CONTENT)
async def delete_item(
    item_id: uuid.UUID,
    session: Annotated[AsyncSession, Depends(get_session)],
    current_user: Annotated[User, Depends(get_current_user)],
) -> None:
    item = await _get_owned_item(session, item_id, current_user)
    await enqueue("forget_item", str(current_user.id), str(item_id), _job_id=forget_job_id(item_id))
    files = [key for key in (item.upload_key, item.file_key) if key]
    if item.thumbnail_url == thumbnails.path(item.id):
        files.append(thumbnails.key(item.id))
    await session.execute(
        pg_insert(ItemTombstone)
        .values(item_id=item.id, user_id=item.user_id, created_at=item.created_at)
        .on_conflict_do_nothing(index_elements=[ItemTombstone.item_id])
    )
    await session.execute(delete(Item).where(Item.id == item.id))
    await session.commit()
    await kv.drop(kv.tags_key(current_user.id))
    for key in files:
        try:
            await get_storage().delete(key)
        except Exception:
            log.warning("couldn't delete %s; the storage sweep will", key, exc_info=True)
