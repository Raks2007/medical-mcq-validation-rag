import json
import uuid

import pytest

from app.core.errors import DependencyUnavailableError

MCQ = {
    "question": "A patient on a diuretic that inhibits NKCC2 develops hypokalaemia. Which drug?",
    "options": {"A": "Furosemide", "B": "Spironolactone", "C": "Mannitol", "D": "Acetazolamide"},
    "correct_option": "A",
    "detailed_explanation": "Furosemide blocks NKCC2; the others act elsewhere.",
}


def mcq(text="Which drug inhibits NKCC2 and causes hypokalaemia?"):
    """A valid answer whose text no earlier test has stored."""
    return MCQ | {"question": f"{text} Case {uuid.uuid4().hex}"}


@pytest.fixture
def generate(client, topic):
    def run(**extra):
        return client.post("/api/v1/generation", json={
            "subject_id": topic[0], "topic_id": topic[1], **extra})
    return run


def requests(db, topic):
    return db.execute("SELECT status, error_message FROM generation_requests "
                      "WHERE subject_id = %s", (topic[0],)).fetchall()


def test_generation_uses_only_verified_sources(
        client, generate, make_question, verify, fake_llm, drain, db, topic):
    verified = [make_question(f"Verified question {n} about loop diuretics?") for n in range(6)]
    unverified = make_question("Unverified question about loop diuretics?")
    for question_id in verified:
        verify(question_id)
    drain()

    fake_llm.answer = mcq()
    response = generate(keyword="loop diuretic")
    assert response.status_code == 200, response.text
    body = response.json()
    sources = [s["question_id"] for s in body["sources"]]
    assert len(sources) == 5 and set(sources) <= set(verified) and unverified not in sources
    assert len(json.loads(fake_llm.prompts[-1])["verified_examples"]) == 5
    assert "Unverified" not in fake_llm.prompts[-1]
    assert body["is_human_verified"] is False

    stored = client.get(f"/api/v1/questions/{body['question_id']}").json()
    assert (stored["source_type"], stored["status"]) == ("generated", "pending_validation")
    assert [s["question_id"] for s in stored["sources"]] == sources
    assert requests(db, topic) == [("completed", None)]

    # Verifying a generated question must not turn it into a source.
    verify(body["question_id"])
    fake_llm.answer = mcq("Something entirely different, regarding potassium?")
    assert body["question_id"] not in [s["question_id"] for s in generate().json()["sources"]]


def test_retrieval_ranks_by_keyword(generate, make_question, verify, fake_llm, drain):
    podocyte = make_question("Which protein forms the podocyte slit diaphragm?")
    renin = make_question("Which cells secrete renin?")
    verify(podocyte), verify(renin)
    drain()
    fake_llm.answer = mcq()
    assert generate(keyword="podocyte slit").json()["sources"][0]["question_id"] == podocyte
    fake_llm.answer = mcq("Where is angiotensin converting enzyme found mostly?")
    assert generate(keyword="renin secretion").json()["sources"][0]["question_id"] == renin


def test_no_verified_sources(generate, make_question, fake_llm):
    make_question()
    response = generate()
    assert response.status_code == 409
    assert response.json()["error"]["code"] == "NO_VERIFIED_SOURCES"
    assert fake_llm.prompts == []


SOURCE = "Which part of the nephron does furosemide act on?"


@pytest.mark.parametrize("answer,status,code", [
    (MCQ | {"question": SOURCE.replace("does", "would")}, 502, "GENERATION_DUPLICATE"),
    (MCQ | {"options": MCQ["options"] | {"B": "furosemide"}}, 502, "INVALID_PROVIDER_RESPONSE"),
    (MCQ | {"detailed_explanation": " "}, 502, "INVALID_PROVIDER_RESPONSE"),
    (DependencyUnavailableError("down"), 503, "DEPENDENCY_UNAVAILABLE"),
])
def test_bad_model_output_is_not_stored(
        generate, make_question, verify, fake_llm, drain, db, topic, answer, status, code):
    verify(make_question(SOURCE))
    drain()
    fake_llm.answer = answer
    response = generate()
    assert (response.status_code, response.json()["error"]["code"]) == (status, code)
    assert requests(db, topic)[0][0] == "failed"
    assert db.execute("SELECT count(*) FROM questions WHERE source_type = 'generated' "
                      "AND subject_id = %s", (topic[0],)).fetchone()[0] == 0


def test_without_provider_generation_is_unavailable(generate):
    response = generate()
    assert response.status_code == 503
    assert response.json()["error"]["code"] == "AI_PROVIDER_NOT_CONFIGURED"
