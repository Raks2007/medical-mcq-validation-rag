import uuid

import psycopg
import pytest

from app.core.errors import UpstreamResponseError
from app.repositories import job_repository
from app.services import validation_service
from app.workers.validation_worker import run_one_validation_job

# make_question marks B as correct.
VALID = {"reasoning": "ok", "answer": "B. Loop of Henle", "confidence": 0.97,
         "subject_matches": True, "topic_matches": True}
INVALID = VALID | {"answer": "C. Distal tubule", "reasoning": "C is right"}


def question_state(db, question_id):
    return db.execute("SELECT status, content_version FROM questions WHERE question_id = %s",
                      (question_id,)).fetchone()


def test_app_role_cannot_call_the_internal_lock_helper(db):
    """The original bug: this helper runs with the caller's rights."""
    with pytest.raises(psycopg.errors.InsufficientPrivilege):
        db.execute("SELECT lock_leased_job(1, %s)", (uuid.uuid4(),))


def test_mock_validation_end_to_end(client, make_question, db):
    question_id = make_question()
    job_id = client.post(f"/questions/{question_id}/validate").json()["job_id"]
    result = client.post("/questions/worker/run-one").json()

    assert result["status"] == "completed" and result["job_id"] == job_id
    job = client.get(f"/api/v1/jobs/{job_id}").json()
    assert job["status"] == "succeeded" and "lease_token" not in job
    history = client.get(f"/api/v1/questions/{question_id}/validation").json()
    assert [r["validation_status"] for r in history["results"]] == ["needs_review"]
    assert question_state(db, question_id) == ("pending_validation", 1)
    assert run_one_validation_job()["status"] == "idle"


def test_ai_valid_verdict_never_verifies_a_question(client, make_question, fake_llm, drain, db):
    fake_llm.answer = VALID
    question_id = make_question()
    client.post(f"/questions/{question_id}/validate")
    assert drain()[0]["validation_status"] == "valid"
    assert question_state(db, question_id)[0] == "pending_validation"
    assert client.get(f"/api/v1/questions/{question_id}").json()["is_human_verified"] is False


def test_ai_invalid_verdict_flags_and_suggests_without_editing(
        client, make_question, fake_llm, drain, db):
    fake_llm.answer = INVALID
    question_id = make_question()
    client.post(f"/questions/{question_id}/validate")
    drain()
    assert question_state(db, question_id) == ("flagged", 1)
    corrections = client.get(f"/api/v1/questions/{question_id}/corrections").json()["items"]
    assert corrections[0]["status"] == "pending"
    assert corrections[0]["proposed_changes"] == {"correct_option": "C"}
    options = client.get(f"/api/v1/questions/{question_id}").json()["options"]
    assert [o["option_label"] for o in options if o["is_correct"]] == ["B"]


def test_ai_invalid_verdict_does_not_override_a_human(
        client, make_question, verify, fake_llm, drain, db):
    fake_llm.answer = INVALID
    question_id = make_question()
    verify(question_id)
    client.post(f"/questions/{question_id}/validate")
    drain()
    assert question_state(db, question_id)[0] == "validated"


def test_model_never_sees_the_marked_answer(client, make_question, fake_llm, drain):
    fake_llm.answer = VALID
    prompts = []
    for correct in "BC":  # same question, different key: the prompt must not change
        question_id = make_question(correct=correct)
        client.post(f"/questions/{question_id}/validate")
        drain()
        prompts.append(fake_llm.prompts[-1])
    assert prompts[0] == prompts[1]
    assert "Loop of Henle" in prompts[0] and "NKCC2" not in prompts[0]  # explanation


@pytest.mark.parametrize("change", [
    {"answer": "Not sure"}, {"confidence": 0.3}])
def test_unsure_ai_answer_needs_review(client, make_question, fake_llm, drain, db, change):
    fake_llm.answer = VALID | change
    question_id = make_question()
    client.post(f"/questions/{question_id}/validate")
    assert drain()[0]["validation_status"] == "needs_review"
    assert question_state(db, question_id)[0] == "pending_validation"
    assert client.get(f"/api/v1/questions/{question_id}/corrections").json()["items"] == []


def test_failed_job_is_requeued_and_error_text_stays_private(
        client, make_question, fake_llm, db):
    fake_llm.answer = UpstreamResponseError("provider said something odd")
    question_id = make_question()
    job_id = client.post(f"/questions/{question_id}/validate").json()["job_id"]
    with pytest.raises(UpstreamResponseError):
        run_one_validation_job()
    job = client.get(f"/api/v1/jobs/{job_id}").json()
    assert (job["status"], job["attempts"], job["has_error"]) == ("queued", 1, True)
    assert "last_error" not in job
    assert db.execute("SELECT count(*) FROM validation_results WHERE question_id = %s",
                      (question_id,)).fetchone()[0] == 0


def test_lost_lease_rolls_the_result_back(client, make_question, db):
    question_id = make_question()
    client.post(f"/questions/{question_id}/validate")
    job = job_repository.claim(db, "w1", "00:00:30", ["validate_question"])
    with pytest.raises(psycopg.Error) as error:
        validation_service.process_validation_job(job | {"lease_token": uuid.uuid4()}, None)
    assert error.value.sqlstate == "MQ002"
    assert db.execute("SELECT count(*) FROM validation_results WHERE question_id = %s",
                      (question_id,)).fetchone()[0] == 0
    validation_service.process_validation_job(job, None)  # the real holder still can


def test_expired_lease_is_recovered(client, make_question, db):
    question_id = make_question()
    client.post(f"/questions/{question_id}/validate")
    job = job_repository.claim(db, "crashed", "00:00:00.05", ["validate_question"])
    db.execute("SELECT pg_sleep(0.1)")
    result = run_one_validation_job()
    assert result["job_id"] == job["job_id"] and result["status"] == "completed"


def test_enqueue_is_idempotent_and_batch_skips_done_questions(client, make_question, topic, drain):
    first, second = make_question("One?"), make_question("Two?")
    a = client.post(f"/questions/{first}/validate").json()["job_id"]
    assert client.post(f"/questions/{first}/validate").json()["job_id"] == a
    batch = client.post("/api/v1/validation", json={"subject_id": topic[0], "limit": 10})
    assert batch.status_code == 202 and batch.json()["queued"] == 1
    assert {r["question_id"] for r in drain()} == {first, second}
    assert client.post("/api/v1/validation", json={"subject_id": topic[0]}).json()["queued"] == 0


@pytest.mark.parametrize("key", [None, ""])
def test_missing_claude_key_fails_before_a_job_is_claimed(
        client, make_question, monkeypatch, key):
    for name in ("ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN"):
        monkeypatch.delenv(name, raising=False)
    if key is not None:
        monkeypatch.setenv("ANTHROPIC_API_KEY", key)
    question_id = make_question()
    job_id = client.post(f"/questions/{question_id}/validate").json()["job_id"]
    monkeypatch.setenv("LLM_PROVIDER", "anthropic")
    response = client.post("/questions/worker/run-one")
    assert response.status_code == 503
    assert response.json()["error"]["code"] == "AI_PROVIDER_NOT_CONFIGURED"
    assert client.get(f"/api/v1/jobs/{job_id}").json()["attempts"] == 0


def test_batch_rechecks_outdated_results_but_not_open_suggestions(
        client, make_question, topic, drain, fake_llm, monkeypatch):
    checked_by_mock, doubted = make_question("Old check?"), make_question("Doubted?")
    client.post(f"/questions/{checked_by_mock}/validate")
    monkeypatch.setattr("app.workers.validation_worker.get_llm", lambda: None)
    drain()
    client.post(f"/api/v1/questions/{doubted}/corrections", json={
        "content_version": 1, "correct_option": "A"}).raise_for_status()

    def batch():
        return client.post("/api/v1/validation", json={"subject_id": topic[0]}).json()["queued"]

    assert batch() == 0  # the mock check is current while the mock is configured
    monkeypatch.setenv("LLM_PROVIDER", "ollama")
    assert batch() == 1  # a real AI has not checked it yet
    monkeypatch.setenv("LLM_PROVIDER", "mock")
    fake_llm.answer = VALID
    monkeypatch.setattr("app.workers.validation_worker.get_llm", lambda: fake_llm)
    assert drain()[0]["question_id"] == checked_by_mock
    monkeypatch.setenv("LLM_PROVIDER", "ollama")
    assert batch() == 0


def test_queued_checks_can_be_stopped(client, make_question, topic, db):
    first, second = make_question("One?"), make_question("Two?")
    for question_id in (first, second):
        client.post(f"/questions/{question_id}/validate")
    running = job_repository.claim(db, "w1", "00:01:00", ["validate_question"])
    assert client.get("/api/v1/overview").json()["open_checks"] == 2
    assert client.post("/api/v1/validation/cancel").json() == {"cancelled": 1}
    assert client.get("/api/v1/overview").json()["open_checks"] == 1
    validation_service.process_validation_job(running, None)  # the running one finishes
    assert run_one_validation_job()["status"] == "idle"
    assert client.post("/api/v1/validation", json={"subject_id": topic[0]}).json()["queued"] == 1
