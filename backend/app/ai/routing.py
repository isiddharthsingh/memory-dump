from __future__ import annotations

import uuid
from dataclasses import dataclass
from datetime import UTC, date, datetime
from decimal import Decimal
from typing import Any

import structlog
from sqlalchemy import ScalarSelect, and_, func, or_, select
from sqlalchemy.orm import aliased

from app import secretbox
from app.ai import catalog
from app.ai.catalog import Role
from app.ai.wire import ProviderError
from app.config import get_settings
from app.db.models import LlmUsage, ProviderKey, User
from app.db.session import get_sessionmaker
from app.errors import ConsentRequired, SpendLimitReached

EXEMPT_JOBS = frozenset({"reembed", "classify", "forget_item", "keeps"})


@dataclass(frozen=True)
class Route:
    provider: str = "anthropic"
    own: bool = False
    key: str | None = None
    region: str | None = None
    models: dict[Role, str] | None = None
    user_id: uuid.UUID | None = None


PLATFORM = Route()
PLATFORM_VOYAGE = Route(provider=catalog.VOYAGE.id)


@dataclass(frozen=True)
class Account:
    is_admin: bool
    provider: str | None
    secret: str | None
    region: str | None
    models: dict[str, dict[str, str]] | None
    own_limit: Decimal | None
    platform_spent: Decimal
    own_spent: Decimal
    voyage_secret: str | None
    voyage_spent: Decimal
    consented: bool = True

    @property
    def on_own_key(self) -> bool:
        return bool(self.provider and self.secret and secretbox.available())

    @property
    def on_own_voyage(self) -> bool:
        return bool(self.voyage_secret and secretbox.available())

    @property
    def voyage_limit(self) -> Decimal | None:
        if self.is_admin or self.on_own_voyage or not self.on_own_key:
            return None
        limit = Decimal(str(get_settings().voyage_free_monthly_usd))
        return limit if limit > 0 else None


def free_limit() -> Decimal | None:
    limit = Decimal(str(get_settings().free_monthly_usd))
    return limit if limit > 0 else None


def resets(today: date | None = None) -> date:
    today = today or datetime.now(UTC).date()
    return date(today.year + today.month // 12, today.month % 12 + 1, 1)


def _spent(billed_to: str, *, voyage: bool = False) -> ScalarSelect[Decimal]:
    spent = select(func.coalesce(func.sum(LlmUsage.cost_usd), 0)).where(
        LlmUsage.user_id == User.id,
        LlmUsage.billed_to == billed_to,
        LlmUsage.day >= func.date_trunc("month", func.current_date()),
    )
    if voyage:
        spent = spent.where(or_(LlmUsage.model.like("voyage-%"), LlmUsage.model.like("rerank-%")))
    return spent.correlate(User).scalar_subquery()


async def account(user_id: uuid.UUID) -> Account | None:
    voyage_key = aliased(ProviderKey)
    stmt = (
        select(
            User.is_admin,
            User.ai_provider,
            ProviderKey.secret,
            ProviderKey.region,
            User.ai_models,
            User.own_spend_limit_usd,
            _spent("platform"),
            _spent("own"),
            voyage_key.secret,
            _spent("platform", voyage=True),
            User.ai_consent_at.is_not(None),
        )
        .outerjoin(
            ProviderKey,
            and_(ProviderKey.user_id == User.id, ProviderKey.provider == User.ai_provider),
        )
        .outerjoin(
            voyage_key,
            and_(voyage_key.user_id == User.id, voyage_key.provider == catalog.VOYAGE.id),
        )
        .where(User.id == user_id)
    )
    async with get_sessionmaker()() as session:
        # More columns than SQLAlchemy types a row for.
        row: Any = (await session.execute(stmt)).one_or_none()
    return Account(*row) if row else None


def exempt() -> bool:
    return structlog.contextvars.get_contextvars().get("job") in EXEMPT_JOBS


async def _caller() -> Account | None:
    user_id = structlog.contextvars.get_contextvars().get("user_id")
    if user_id is None or exempt():
        return None
    acct = await account(uuid.UUID(user_id))
    if acct is not None and not acct.consented:
        raise ConsentRequired()
    return acct


async def on_any_own_key() -> bool:
    acct = await _caller()
    return acct is not None and (acct.on_own_key or acct.on_own_voyage)


def _check_free(acct: Account) -> None:
    limit = free_limit()
    if limit is not None and not acct.is_admin and acct.platform_spent >= limit:
        raise SpendLimitReached(own=False, limit=limit, resets=resets())


async def resolve() -> Route:
    acct = await _caller()
    if acct is None:
        return PLATFORM
    if not acct.on_own_key:
        _check_free(acct)
        return PLATFORM
    assert acct.provider and acct.secret
    return Route(
        provider=acct.provider,
        own=True,
        key=_own_key(acct, acct.provider, acct.secret),
        region=acct.region,
        models=catalog.chosen(acct.provider, acct.models),
        user_id=_user_id(),
    )


def _user_id() -> uuid.UUID:
    return uuid.UUID(structlog.contextvars.get_contextvars()["user_id"])


def _own_key(acct: Account, provider: str, secret: str) -> str:
    if acct.own_limit is not None and acct.own_spent >= acct.own_limit:
        raise SpendLimitReached(own=True, limit=acct.own_limit, resets=resets())
    try:
        return secretbox.unseal(secret)
    except secretbox.Unreadable as exc:
        raise ProviderError(provider, 401, str(exc)) from exc


async def voyage() -> Route:
    acct = await _caller()
    if acct is None:
        return PLATFORM_VOYAGE
    if acct.on_own_voyage:
        assert acct.voyage_secret
        key = _own_key(acct, catalog.VOYAGE.id, acct.voyage_secret)
        return Route(provider=catalog.VOYAGE.id, own=True, key=key, user_id=_user_id())
    if not acct.on_own_key:
        _check_free(acct)
    elif (limit := acct.voyage_limit) is not None and acct.voyage_spent >= limit:
        raise SpendLimitReached(own=False, voyage=True, limit=limit, resets=resets())
    return PLATFORM_VOYAGE
