import json

import httpx
import pytest

from app.core import auth, config
from app.core.errors import UpstreamResponseError
from app.integrations.embeddings import OllamaEmbedder
from app.integrations.ollama import OllamaClient
from app.main import app

PASSWORD = "correct horse battery"


@pytest.fixture(autouse=True)
def no_failed_sign_ins():
    auth._failures.clear()


def sign_in(anonymous, name, password=PASSWORD):
    return anonymous.post("/api/v1/auth/sign-in", json={"name": name, "password": password})


def test_every_data_route_needs_sign_in(anonymous):
    open_paths = {"/", "/health", "/db-health", "/api/v1/auth/sign-in"}
    paths = app.openapi()["paths"]
    assert len(paths) > 15
    for path, methods in paths.items():
        for method in methods:
            for prefix in ("", "/api/v1") if path.startswith("/api/v1/questions") else ("/api/v1",):
                url = path if prefix else path.removeprefix("/api/v1")
                for name in ("generation_request_id", "question_id", "subject_id", "correction_id", "job_id"):
                    url = url.replace(f"{{{name}}}", "1")
                if path not in open_paths:
                    response = anonymous.request(method, url, json={})
                    assert response.status_code == 401, f"{method} {url}"
                    assert response.json()["error"]["code"] == "NOT_SIGNED_IN"


def test_sign_in_and_tampered_tokens(anonymous):
    auth.save_user("Dr Token", "user", PASSWORD)
    body = sign_in(anonymous, " dr token ").json()
    assert (body["name"], body["role"]) == ("Dr Token", "user")

    def me(token):
        return anonymous.get("/api/v1/auth/me", headers={"Authorization": f"Bearer {token}"})

    assert me(body["token"]).json()["name"] == "Dr Token"
    payload, signature = body["token"].split(".")
    for bad in ("", "x", "x.y", f"{payload}.{'0' * 64}", f"{payload[:-4]}AAAA.{signature}", "é.é"):
        assert auth_fails(bad)

    auth.save_user("Dr Token", "user", PASSWORD + "2")  # a new password ends sessions
    assert me(body["token"]).status_code == 401
    new = sign_in(anonymous, "Dr Token", PASSWORD + "2").json()["token"]
    assert auth.remove_user("dr token")
    assert me(new).status_code == 401


def auth_fails(token):
    with pytest.raises(auth.UnauthorizedError):
        auth._user_from_token(token)
    return True


def test_expired_session(anonymous, monkeypatch):
    auth.save_user("Dr Old", "user", PASSWORD)
    monkeypatch.setattr(auth, "SESSION_SECONDS", -1)
    assert auth_fails(sign_in(anonymous, "Dr Old").json()["token"])


def test_wrong_password_unknown_name_and_lockout(anonymous):
    auth.save_user("Dr Lock", "user", PASSWORD)
    wrong = [sign_in(anonymous, "Dr Lock", "nope") for _ in range(auth.MAX_FAILURES)]
    unknown = sign_in(anonymous, "Nobody", "nope")
    assert {r.status_code for r in wrong} == {401}
    assert unknown.json() == wrong[0].json()  # does not reveal which names exist
    assert sign_in(anonymous, "Dr Lock").status_code == 429


def test_roles(anonymous, make_question):
    question_id = make_question()
    review = {"decision": "flag", "content_version": 1}

    def as_role(role):
        auth.save_user(f"R {role}", role, PASSWORD)
        token = sign_in(anonymous, f"R {role}").json()["token"]
        headers = {"Authorization": f"Bearer {token}"}
        return [anonymous.request(m, u, json=b, headers=headers).status_code for m, u, b in (
            ("GET", f"/api/v1/questions/{question_id}", None),
            ("POST", f"/questions/{question_id}/review", review),
            ("POST", f"/questions/{question_id}/validate", None),
            ("POST", "/questions/worker/run-one", None))]

    assert as_role("user") == [403, 403, 403, 403]
    assert as_role("reviewer") == [200, 200, 200, 403]
    assert as_role("admin") == [200, 200, 200, 200]


def test_account_rules_and_storage():
    for name, role, password in (("", "user", PASSWORD), ("x", "boss", PASSWORD),
                                 ("x", "user", "short")):
        with pytest.raises(ValueError):
            auth.save_user(name, role, password)
    auth.save_user("Dr Stored", "user", PASSWORD)
    text = config.users_file().read_text(encoding="utf-8")
    assert PASSWORD not in text and "Dr Stored" in text


def test_no_accounts_yet(anonymous, monkeypatch, tmp_path):
    monkeypatch.setenv("USERS_FILE", str(tmp_path / "none.json"))
    assert sign_in(anonymous, "x").json()["error"]["code"] == "NO_ACCOUNTS"


def test_ollama_embedder():
    seen = []

    def embedder(size):
        def handler(request):
            seen.append(json.loads(request.content))
            return httpx.Response(200, json={"embeddings": [[0.1] * size]})
        return OllamaEmbedder(OllamaClient("http://test.invalid", True,
                                           httpx.MockTransport(handler)))

    assert len(embedder(768).embed("MI", query=True)) == 768
    embedder(768).embed("MI")
    assert [s["input"] for s in seen] == ["search_query: MI", "search_document: MI"]
    assert seen[0]["options"] == {"num_gpu": 0}
    with pytest.raises(UpstreamResponseError):
        embedder(3).embed("MI")
