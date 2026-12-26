"""What a visitor from the internet can and cannot do."""

from pathlib import Path

import pytest
from fastapi.testclient import TestClient

from app import main
from app.core import auth, security
from app.main import app

PASSWORD = "correct horse battery"
SIGN_IN = "/api/v1/auth/sign-in"


@pytest.fixture(autouse=True)
def no_failed_sign_ins():
    auth._failures.clear()


@pytest.fixture
def visitor():
    """As forwarded by the Cloudflare tunnel, which connects from this computer."""
    return TestClient(app, base_url="https://demo.trycloudflare.com", client=("127.0.0.1", 50000),
                      headers={"X-Forwarded-Proto": "https", "CF-Connecting-IP": "203.0.113.9"})


def sign_in(visitor, name, password, address="203.0.113.9"):
    return visitor.post(SIGN_IN, json={"name": name, "password": password},
                        headers={"CF-Connecting-IP": address}).status_code


@pytest.mark.parametrize("path", ["/docs", "/redoc", "/openapi.json", "/db-health"])
def test_internal_pages_are_local_only(anonymous, visitor, path):
    assert anonymous.get(path).status_code == 200
    assert visitor.get(path).status_code == 404
    # A forwarded request cannot claim to be local.
    assert visitor.get(path, headers={"Host": "localhost"}).status_code == 404


def test_plain_http_is_redirected(visitor):
    response = visitor.post(SIGN_IN, json={}, headers={"X-Forwarded-Proto": "http"},
                            follow_redirects=False)
    assert response.status_code == 308
    assert response.headers["location"] == f"https://demo.trycloudflare.com{SIGN_IN}"


def test_security_headers(anonymous, visitor):
    headers = visitor.get("/api/v1/auth/me").headers
    assert "frame-ancestors 'none'" in headers["content-security-policy"]
    assert (headers["x-content-type-options"], headers["x-frame-options"]) == ("nosniff", "DENY")
    assert headers["cache-control"] == "no-store"
    assert "strict-transport-security" in headers
    assert "strict-transport-security" not in anonymous.get("/health").headers


def test_large_requests_are_refused(visitor):
    large = b"x" * (security.MAX_BODY_BYTES + 1)
    assert visitor.post(SIGN_IN, content=large).status_code == 413
    # Without a declared length
    assert visitor.post(SIGN_IN, content=iter([large[:300_000]] * 2)).status_code == 413
    parts = iter([b'{"name":"x",', b'"password":"y"}'])
    small = visitor.post(SIGN_IN, content=parts, headers={"Content-Type": "application/json"})
    assert small.status_code == 401


def test_a_stranger_cannot_lock_the_owner_out(visitor):
    auth.save_user("Dr Owner", "user", PASSWORD)
    guesses = [sign_in(visitor, "Dr Owner", "guess") for _ in range(auth.MAX_FAILURES + 1)]
    assert guesses == [401] * auth.MAX_FAILURES + [429]
    assert sign_in(visitor, "Dr Owner", PASSWORD, "198.51.100.7") == 200


def test_guesses_are_limited_per_address_and_per_account(visitor, monkeypatch):
    monkeypatch.setattr(auth, "_scrypt", lambda *_: b"wrong")
    names = [sign_in(visitor, f"nobody {n}", "guess") for n in range(21)]
    assert names == [401] * 20 + [429]
    auth._failures.clear()
    addresses = [sign_in(visitor, "nobody", "guess", f"198.51.100.{n}") for n in range(51)]
    assert addresses == [401] * 50 + [429]


def test_successful_sign_ins_are_not_counted(visitor):
    auth.save_user("Dr Often", "user", PASSWORD)
    assert {sign_in(visitor, "Dr Often", PASSWORD) for _ in range(22)} == {200}
    assert auth._failures == {}


def test_password_checks_at_the_same_time_are_limited(visitor, monkeypatch):
    class Busy:
        def acquire(self, timeout):
            return False
    monkeypatch.setattr(auth, "_password_checks", Busy())
    assert sign_in(visitor, "anyone", "x") == 429
    assert auth._failures == {}


@pytest.mark.parametrize("direct,header,expected", [
    ("127.0.0.1", "203.0.113.9", "203.0.113.9"),
    ("127.0.0.1", "2001:db8:1:2:3::4", "2001:db8:1:2::/64"),
    ("127.0.0.1", "nonsense", "127.0.0.1"),
    ("192.0.2.5", "203.0.113.9", "192.0.2.5"),  # not from the tunnel, so not believed
])
def test_client_address(direct, header, expected):
    request = security.Request({"type": "http", "client": (direct, 1),
                                "headers": [(b"cf-connecting-ip", header.encode())]})
    assert security.client_address(request) == expected


def test_only_built_files_are_served(visitor, monkeypatch, tmp_path):
    (tmp_path / "dist" / "assets").mkdir(parents=True)
    (tmp_path / "secret.txt").write_text("secret")
    (tmp_path / "dist" / "index.html").write_text("site")
    (tmp_path / "dist" / "assets" / "app.js").write_text("script")
    monkeypatch.setattr(main, "FRONTEND_DIR", tmp_path / "dist")
    touched = []
    original = Path.is_file
    monkeypatch.setattr(Path, "is_file", lambda self, **k: touched.append(str(self)) or original(self))
    assert visitor.get("/assets/app.js").text == "script"
    for path in ("/%5C%5Cfiles.example%5Cshare%5Cx", "/..%2Fsecret.txt", "/..%5Csecret.txt",
                 "/assets%5Capp.js", "/%00", f"/{str(tmp_path / 'secret.txt').replace(':', '%3A')}"):
        response = visitor.get(path)
        assert response.status_code == 404 and "secret" not in response.text, path
    # Nothing outside the website folder was even looked at, such as another computer.
    assert touched and all(name.startswith(str(tmp_path / "dist")) for name in touched)


def test_impossible_values_are_refused_without_a_server_error(client):
    huge = 10**30
    for path in (f"/questions/?subject_id={huge}", f"/questions/?offset={huge}",
                 "/questions/?search=%00"):
        assert client.get(f"/api/v1{path}").status_code == 422, path
