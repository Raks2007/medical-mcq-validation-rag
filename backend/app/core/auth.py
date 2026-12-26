"""Accounts, sign-in and permissions.

Accounts live in a JSON file (config.users_file) managed only with
scripts/manage_users.py, so the database schema is unchanged. Sign-in returns a
signed token; its signature covers the password hash, so changing a password or
removing an account ends its sessions.

The role matrix was confirmed on 25 December 2026 (AR-01, AR-02; see
docs/project-status.md); on the same day users were limited to taking tests. Change it
only here.
"""

import base64
import hashlib
import hmac
import json
import os
import secrets
import tempfile
import threading
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Annotated

from fastapi import Depends
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer

from app.core import config
from app.core.errors import ForbiddenError, TooManyRequestsError, UnauthorizedError

PERMISSIONS = {
    "user": ("take_test",),
    "reviewer": ("take_test", "read", "generate", "create", "validate", "review"),
    "admin": ("take_test", "read", "generate", "create", "validate", "review", "run_worker",
              "ingest"),
}
SESSION_SECONDS = 8 * 3600
MIN_PASSWORD_LENGTH = 10
MAX_FAILURES = 5
LOCK_SECONDS = 60


@dataclass(frozen=True)
class User:
    name: str
    role: str

    @property
    def permissions(self) -> tuple[str, ...]:
        return PERMISSIONS[self.role]


def _scrypt(password: str, salt: bytes) -> bytes:
    return hashlib.scrypt(password.encode(), salt=salt, n=2**15, r=8, p=1, maxmem=2**26)


_NO_ACCOUNT_HASH = f"{'00' * 16}${'00' * 64}"


def _load() -> dict:
    try:
        return json.loads(config.users_file().read_text(encoding="utf-8"))
    except FileNotFoundError:
        return {"secret": "", "users": {}}


def save_user(name: str, role: str, password: str) -> None:
    name = name.strip()
    if not name or len(name) > 200:
        raise ValueError("The name must have 1 to 200 characters.")
    if role not in PERMISSIONS:
        raise ValueError(f"The role must be one of: {', '.join(PERMISSIONS)}.")
    if len(password) < MIN_PASSWORD_LENGTH:
        raise ValueError(f"The password must have at least {MIN_PASSWORD_LENGTH} characters.")
    data = _load()
    data["secret"] = data["secret"] or secrets.token_hex(32)
    salt = secrets.token_bytes(16)
    data["users"][name.casefold()] = {
        "name": name, "role": role,
        "password": f"{salt.hex()}${_scrypt(password, salt).hex()}"}
    _write(data)


def remove_user(name: str) -> bool:
    data = _load()
    removed = data["users"].pop(name.strip().casefold(), None)
    if removed:
        _write(data)
    return removed is not None


def list_users() -> list[User]:
    return [User(u["name"], u["role"]) for u in _load()["users"].values()]


def _write(data: dict) -> None:
    path: Path = config.users_file()
    handle, temporary = tempfile.mkstemp(dir=path.parent, prefix=path.name, suffix=".tmp")
    try:
        with os.fdopen(handle, "w", encoding="utf-8") as file:
            json.dump(data, file, indent=1, ensure_ascii=False)
        os.replace(temporary, path)
    except BaseException:
        os.unlink(temporary)
        raise


# Counted per minute. An account is locked per address, so a stranger who guesses
# cannot lock its owner out; guesses from many addresses still reach a limit.
_LIMITS = {"account and address": MAX_FAILURES, "address": 20, "account": 50}
_failures: dict[tuple, tuple[int, float]] = {}  # key -> (count, time of the last one)
_failures_lock = threading.Lock()
# One password check needs 32 MB of memory.
_password_checks = threading.BoundedSemaphore(2)


def _keys(name: str, address: str) -> dict[tuple, int]:
    parts = {"account and address": (name, address), "address": (address,), "account": (name,)}
    return {(kind, *part): _LIMITS[kind] for kind, part in parts.items()}


def _count_attempt(keys: dict[tuple, int]) -> None:
    """Count the attempt as failed before the check, so that parallel guesses
    cannot slip past. Raises when a limit is reached."""
    now = time.monotonic()
    with _failures_lock:
        for key in [k for k, (_, at) in _failures.items() if now - at > LOCK_SECONDS]:
            del _failures[key]
        if any(_failures.get(key, (0, 0))[0] >= limit for key, limit in keys.items()):
            raise TooManyRequestsError("Too many failed sign-ins. Wait a minute and try again.")
        for key in keys:
            _failures[key] = (_failures.get(key, (0, 0))[0] + 1, now)


def _uncount_attempt(keys: dict[tuple, int]) -> None:
    with _failures_lock:
        for key in keys:
            count, at = _failures.get(key, (0, 0))
            if count > 1:
                _failures[key] = (count - 1, at)
            else:
                _failures.pop(key, None)


def sign_in(name: str, password: str, address: str = "") -> dict:
    data = _load()
    if not data["users"]:
        raise UnauthorizedError(
            "No accounts exist yet. Create one with scripts/manage_users.py.", "NO_ACCOUNTS")
    key = name.strip().casefold()
    limits = _keys(key, address)
    _count_attempt(limits)
    account = data["users"].get(key)
    # An unknown name costs the same time as a wrong password.
    salt, expected = (account["password"] if account else _NO_ACCOUNT_HASH).split("$")
    if not _password_checks.acquire(timeout=5):
        _uncount_attempt(limits)
        raise TooManyRequestsError("Too many people are signing in. Try again in a moment.")
    try:
        actual = _scrypt(password, bytes.fromhex(salt))
    finally:
        _password_checks.release()
    matches = hmac.compare_digest(actual, bytes.fromhex(expected))
    if not account or not matches:
        raise UnauthorizedError("The name or password is wrong.", "SIGN_IN_FAILED")
    _uncount_attempt(limits)

    expires_at = int(time.time()) + SESSION_SECONDS
    payload = base64.urlsafe_b64encode(json.dumps([key, expires_at]).encode()).decode()
    user = User(account["name"], account["role"])
    return {
        "token": f"{payload}.{_signature(data, account, payload)}",
        "expires_at": expires_at,
        "name": user.name, "role": user.role, "permissions": list(user.permissions),
    }


def _signature(data: dict, account: dict, payload: str) -> str:
    message = f"{payload}.{account['password']}".encode()
    return hmac.new(bytes.fromhex(data["secret"]), message, hashlib.sha256).hexdigest()


def _user_from_token(token: str) -> User:
    error = UnauthorizedError("Your session has ended. Sign in again.")
    try:
        payload, signature = token.split(".")
        key, expires_at = json.loads(base64.urlsafe_b64decode(payload))
        data = _load()
        account = data["users"][key]
        valid = hmac.compare_digest(signature.encode(),
                                    _signature(data, account, payload).encode())
    except (ValueError, KeyError, TypeError):
        raise error from None
    if not valid or expires_at < time.time():
        raise error
    return User(account["name"], account["role"])


_bearer = HTTPBearer(auto_error=False)


def current_user(
    credentials: Annotated[HTTPAuthorizationCredentials | None, Depends(_bearer)],
) -> User:
    if credentials is None:
        raise UnauthorizedError("Sign in first.")
    return _user_from_token(credentials.credentials)


def require(permission: str):
    """A dependency that returns the signed-in user if their role allows this."""
    def check(user: Annotated[User, Depends(current_user)]) -> User:
        if permission not in user.permissions:
            raise ForbiddenError("Your role does not allow this.")
        return user
    return check


Reviewer = Annotated[User, Depends(require("review"))]
