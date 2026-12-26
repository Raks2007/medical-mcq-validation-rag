"""Tests run against a throwaway PostgreSQL database holding db/roles_v3.sql
and db/schema_v3.sql, connected as a member of mcq_app like the real service.
They write data, so they refuse any database not named *_test.

    TEST_DB_PORT=55432 python -m pytest
"""

import os
import tempfile

os.environ.update(
    DB_HOST=os.getenv("TEST_DB_HOST", "127.0.0.1"),
    DB_PORT=os.getenv("TEST_DB_PORT", "55432"),
    DB_NAME=os.getenv("TEST_DB_NAME", "mcq_test"),
    DB_USER=os.getenv("TEST_DB_USER", "mcq_api"),
    DB_PASSWORD=os.getenv("TEST_DB_PASSWORD", ""),
    LLM_PROVIDER="mock",
    EMBEDDING_PROVIDER="lexical",
    USERS_FILE=os.path.join(tempfile.mkdtemp(prefix="mcq-test-"), "users.json"),
)

import uuid  # noqa: E402

import pytest  # noqa: E402
from fastapi.testclient import TestClient  # noqa: E402

from app.core import auth  # noqa: E402
from app.core.database import get_db_connection  # noqa: E402
from app.integrations import llm as llm_module  # noqa: E402
from app.main import app  # noqa: E402
from app.workers import validation_worker  # noqa: E402

if not os.environ["DB_NAME"].endswith("_test"):
    raise RuntimeError("Refusing to run tests on a database not named *_test")


class FakeLLM:
    """Returns the queued answer (a dict, or an exception to raise)."""

    model_name = "fake-llm"

    def __init__(self):
        self.answer = None
        self.prompts = []

    def complete(self, system, prompt, schema):
        self.prompts.append(prompt)
        if isinstance(self.answer, Exception):
            raise self.answer
        return schema.model_validate(self.answer)


@pytest.fixture
def anonymous():
    return TestClient(app, base_url="http://127.0.0.1")


@pytest.fixture(scope="session")
def admin_token():
    auth.save_user("Dr Test", "admin", "a test password")
    return auth.sign_in("Dr Test", "a test password")["token"]


@pytest.fixture
def client(admin_token):
    """Signed in as the administrator "Dr Test"."""
    return TestClient(app, base_url="http://127.0.0.1", headers={"Authorization": f"Bearer {admin_token}"})


@pytest.fixture
def db():
    with get_db_connection() as conn:
        conn.autocommit = True
        yield conn


@pytest.fixture(autouse=True)
def empty_queue(db):
    db.execute("SELECT cancel_background_job(job_id, 'test cleanup') "
               "FROM background_jobs WHERE status = 'queued'")


@pytest.fixture
def fake_llm(monkeypatch):
    fake = FakeLLM()
    monkeypatch.setattr(validation_worker, "get_llm", lambda: fake)
    app.dependency_overrides[llm_module.get_llm] = lambda: fake
    yield fake
    app.dependency_overrides.clear()


@pytest.fixture
def topic(db):
    """A fresh (subject_id, topic_id)."""
    name = uuid.uuid4().hex
    subject_id = db.execute(
        "INSERT INTO subjects (name) VALUES (%s) RETURNING subject_id", (name,)).fetchone()[0]
    topic_id = db.execute(
        "INSERT INTO topics (subject_id, name) VALUES (%s, 'Renal') RETURNING topic_id",
        (subject_id,)).fetchone()[0]
    return subject_id, topic_id


@pytest.fixture
def make_question(client, topic):
    def make(text="Which part of the nephron does furosemide act on?", correct="B"):
        options = {"A": "Proximal tubule", "B": "Loop of Henle",
                   "C": "Distal tubule", "D": "Collecting duct"}
        response = client.post("/questions/", json={
            "external_id": uuid.uuid4().hex, "dataset_split": "train",
            "question_text": text, "explanation": "It blocks NKCC2.",
            "subject_id": topic[0], "topic_id": topic[1],
            "options": [{"option_label": k, "option_text": v, "is_correct": k == correct}
                        for k, v in options.items()],
        })
        assert response.status_code == 200, response.text
        return response.json()["question_id"]
    return make


@pytest.fixture
def verify(client):
    def run(question_id, version=1):
        response = client.post(f"/api/v1/questions/{question_id}/review", json={
            "decision": "verify", "content_version": version})
        assert response.status_code == 200, response.text
    return run


@pytest.fixture
def drain():
    def run():
        results = []
        while (result := validation_worker.run_one_validation_job())["status"] != "idle":
            results.append(result)
        return results
    return run
