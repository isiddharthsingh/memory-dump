from __future__ import annotations

import base64
import hashlib

from cryptography.fernet import Fernet, InvalidToken

from app.config import get_settings

MIN_SECRET_CHARS = 32


class Unreadable(Exception):
    pass


def available() -> bool:
    return len(get_settings().keys_secret) >= MIN_SECRET_CHARS


def _box() -> Fernet:
    if not available():
        raise RuntimeError(f"KEYS_SECRET must be at least {MIN_SECRET_CHARS} characters")
    # Fernet wants 32 bytes in base64; any long random secret gives them.
    digest = hashlib.sha256(get_settings().keys_secret.encode()).digest()
    return Fernet(base64.urlsafe_b64encode(digest))


def seal(text: str) -> str:
    return _box().encrypt(text.encode()).decode()


def unseal(sealed: str) -> str:
    try:
        return _box().decrypt(sealed.encode()).decode()
    except InvalidToken as exc:
        raise Unreadable("a stored key can't be read with this KEYS_SECRET") from exc
