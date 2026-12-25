import uuid
from typing import Annotated

import structlog
from fastapi import Depends, HTTPException, status
from sqlalchemy.ext.asyncio import AsyncSession
from supertokens_python.recipe.session import SessionContainer
from supertokens_python.recipe.session.exceptions import UnauthorisedError
from supertokens_python.recipe.session.framework.fastapi import verify_session

from app.auth.supertokens import session_ended
from app.db.models import User
from app.db.session import get_session


async def get_current_user(
    session: Annotated[AsyncSession, Depends(get_session)],
    auth: Annotated[SessionContainer, Depends(verify_session())],
) -> User:
    if session_ended(auth.get_handle()):
        raise UnauthorisedError("Session has ended")
    try:
        user_id = uuid.UUID(auth.get_user_id())
    except ValueError:
        user_id = None
    user = await session.get(User, user_id) if user_id else None
    await session.commit()
    if user is None:
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="User no longer exists",
            headers={"WWW-Authenticate": "Bearer"},
        )
    structlog.contextvars.bind_contextvars(user_id=str(user.id))
    return user
