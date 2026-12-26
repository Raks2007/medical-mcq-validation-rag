import pytest
from fastapi.testclient import TestClient

from app.core import auth
from app.main import app
from tests.test_worker import VALID


@pytest.fixture
def taker():
    """Signed in with the role `user`."""
    auth.save_user("Test Taker", "user", "a test password")
    token = auth.sign_in("Test Taker", "a test password")["token"]
    return TestClient(app, headers={"Authorization": f"Bearer {token}"})


@pytest.fixture
def only(monkeypatch):
    """Limits the test to the given questions; the database holds others too."""
    from app.repositories import quiz_repository
    available = quiz_repository._AVAILABLE

    def run(*ids):
        listed = ",".join(map(str, ids)) or "0"
        monkeypatch.setattr(quiz_repository, "_AVAILABLE",
                            f"({available} AND q.question_id IN ({listed}))")
    return run


def mark(taker, *answers):
    return taker.post("/api/v1/quiz", json={"answers": [
        {"question_id": i, "content_version": v, "chosen": c} for i, v, c in answers]})


def test_a_test_hides_answer_explanation_subject_and_topic(taker, make_question, verify, only):
    question_id = make_question()
    verify(question_id)
    only(question_id)
    response = taker.get("/api/v1/quiz")
    [question] = response.json()["questions"]
    assert set(question) == {"question_id", "content_version", "question_text", "options"}
    assert question["options"]["B"] == "Loop of Henle"
    assert "NKCC2" not in response.text and "Renal" not in response.text


def test_only_checked_questions_are_used(taker, make_question, verify, only, client, db):
    verified, unchecked, flagged = make_question(), make_question(), make_question()
    verify(verified)
    client.post(f"/questions/{flagged}/review", json={"decision": "flag", "content_version": 1})
    only(verified, unchecked, flagged)
    assert [q["question_id"] for q in taker.get("/api/v1/quiz").json()["questions"]] == [verified]
    # Nor can their answers be fetched by sending their numbers.
    body = mark(taker, (unchecked, 1, "A"), (flagged, 1, "A")).json()
    assert (body["total"], body["withdrawn"], body["results"]) == (0, 2, [])


def test_ai_checked_questions_are_used_and_labelled(
        taker, make_question, only, client, fake_llm, drain):
    question_id = make_question(correct="B")
    fake_llm.answer = VALID
    client.post(f"/questions/{question_id}/validate")
    drain()
    only(question_id)
    assert len(taker.get("/api/v1/quiz").json()["questions"]) == 1
    assert mark(taker, (question_id, 1, "B")).json()["results"][0]["is_human_verified"] is False


def test_marking(taker, make_question, verify, only):
    ids = [make_question(correct=c) for c in "BBC"]
    for question_id in ids:
        verify(question_id)
    only(*ids)
    body = mark(taker, (ids[0], 1, "B"), (ids[1], 1, "A"), (ids[2], 1, None)).json()
    assert (body["score"], body["total"], body["withdrawn"]) == (1, 3, 0)
    assert [r["is_correct"] for r in body["results"]] == [True, False, False]
    assert [r["correct_option"] for r in body["results"]] == ["B", "B", "C"]
    assert body["results"][0]["explanation"] == "It blocks NKCC2."
    assert body["results"][0]["is_human_verified"] is True


def test_a_question_changed_during_the_test_is_not_marked(taker, make_question, verify, only):
    question_id = make_question()
    verify(question_id)
    only(question_id)
    body = mark(taker, (question_id, 2, "B")).json()
    assert (body["score"], body["total"], body["withdrawn"]) == (0, 0, 1)


def test_length_and_empty_bank(taker, make_question, verify, only):
    ids = [make_question() for _ in range(3)]
    for question_id in ids:
        verify(question_id)
    only(*ids)
    assert len(taker.get("/api/v1/quiz?count=2").json()["questions"]) == 2
    assert len(taker.get("/api/v1/quiz?count=50").json()["questions"]) == 3
    only()
    response = taker.get("/api/v1/quiz")
    assert (response.status_code, response.json()["error"]["code"]) == (409, "NO_QUIZ_QUESTIONS")


@pytest.mark.parametrize("answers", [
    [], [(1, 1, "E")], [(1, 1, "A"), (1, 1, "B")], [(i, 1, "A") for i in range(1, 52)]])
def test_invalid_submissions_are_refused(taker, answers):
    assert mark(taker, *answers).status_code == 422


def test_a_user_can_only_take_tests(taker):
    for method, path in (
            ("GET", "/overview"), ("GET", "/subjects"), ("GET", "/subjects/1/topics"),
            ("GET", "/questions/"), ("GET", "/questions/1"), ("GET", "/corrections"),
            ("GET", "/questions/1/validation"), ("GET", "/questions/1/corrections"),
            ("POST", "/generation"), ("GET", "/generation/1"), ("POST", "/validation"), ("GET", "/jobs/1")):
        assert taker.request(method, f"/api/v1{path}", json={}).status_code == 403, path
        if path.startswith("/questions"):
            assert taker.request(method, path, json={}).status_code == 403, path
