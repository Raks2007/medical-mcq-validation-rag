import json
import uuid

import pytest

from app.core.errors import DependencyUnavailableError
from app.integrations.embeddings import get_embedder
from app.main import app
from app.services.generation_service import GeneratedMCQ, _explanation, _uses_keyword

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
    assert len(json.JSONDecoder().raw_decode(fake_llm.prompts[-1])[0]["examples"]) == 5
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


def test_whole_subject_includes_questions_without_a_topic(
        client, make_question, verify, fake_llm, drain, db, topic):
    with_topic, without = make_question("Has a topic?"), make_question("Has no topic?")
    unverified = make_question("Not verified?")
    db.execute("UPDATE questions SET topic_id = NULL WHERE question_id = %s", (without,))
    version = client.get(f"/api/v1/questions/{without}").json()["content_version"]
    verify(with_topic)
    verify(without, version)
    drain()

    def sources(**extra):
        fake_llm.answer = mcq()
        response = client.post("/api/v1/generation", json={"subject_id": topic[0], **extra})
        assert response.status_code == 200, response.text
        stored = client.get(f"/api/v1/questions/{response.json()['question_id']}").json()
        assert stored["topic_id"] == extra.get("topic_id")
        return {s["question_id"] for s in stored["sources"]}

    assert sources() == {with_topic, without} and unverified not in sources()
    assert sources(topic_id=topic[1]) == {with_topic}


def test_ai_checked_questions_are_sources_but_not_verified(
        client, generate, make_question, verify, fake_llm, drain, db, topic):
    checked, disagreed, unsure, reviewed = (
        make_question(f"{name}?") for name in ("Checked", "Disagreed", "Unsure", "Reviewed"))
    untouched = make_question("Untouched?")
    verify(reviewed)
    drain()
    for question_id, answer in [(checked, "B. Loop of Henle"), (disagreed, "C. Distal tubule"),
                                (unsure, "Not sure")]:
        fake_llm.answer = {"reasoning": "r", "answer": answer, "confidence": 0.9,
                           "subject_matches": True, "topic_matches": True}
        client.post(f"/questions/{question_id}/validate")
        drain()

    def sources():
        fake_llm.answer = mcq()
        response = generate()
        assert response.status_code == 200, response.text
        return {s["question_id"]: s["is_human_verified"] for s in response.json()["sources"]}

    assert sources() == {checked: False, reviewed: True}
    detail = client.get(f"/api/v1/questions/{checked}").json()
    assert (detail["status"], detail["is_ai_checked"], detail["is_human_verified"]) == (
        "pending_validation", True, False)
    listed = client.get("/api/v1/questions/",
                        params={"subject_id": topic[0], "ai_checked": True}).json()
    assert [q["question_id"] for q in listed["items"]] == [checked]
    subject = next(s for s in client.get("/api/v1/subjects").json()["items"]
                   if s["subject_id"] == topic[0])
    assert (subject["verified_count"], subject["ai_checked_count"]) == (1, 1)
    assert untouched not in sources()

    # A person's doubt ends the AI-checked state.
    client.post(f"/api/v1/questions/{checked}/corrections", json={
        "explanation": "Different.", "content_version": 1}).raise_for_status()
    assert sources() == {reviewed: True}


def test_changed_content_ends_the_ai_checked_state(client, make_question, fake_llm, drain, db):
    question_id = make_question()
    fake_llm.answer = {"reasoning": "r", "answer": "B. Loop of Henle", "confidence": 0.9,
                       "subject_matches": True, "topic_matches": True}
    client.post(f"/questions/{question_id}/validate")
    drain()
    url = f"/api/v1/questions/{question_id}"
    assert client.get(url).json()["is_ai_checked"] is True
    correction = client.post(f"{url}/corrections", json={
        "explanation": "Different.", "content_version": 1}).json()["correction_id"]
    client.post(f"/api/v1/corrections/{correction}/decision",
                json={"decision": "approved"}).raise_for_status()
    client.post(f"/api/v1/corrections/{correction}/apply").raise_for_status()
    # Back to unreviewed, so only the version tells that the check is outdated.
    db.execute("UPDATE questions SET status = 'pending_validation' WHERE question_id = %s",
               (question_id,))
    db.execute("INSERT INTO validation_results (question_id, validated_content_version, "
               "validated_content_hash, model_name, prompt_version, validation_status) "
               "SELECT question_id, validated_content_version, validated_content_hash, "
               "model_name, prompt_version, validation_status FROM validation_results "
               "WHERE question_id = %s AND validation_status = 'valid'", (question_id,))
    question = client.get(url).json()
    assert (question["content_version"], question["is_ai_checked"]) == (2, False)


def test_flagging_removes_an_ai_checked_source(client, generate, make_question, fake_llm, drain):
    question_id = make_question()
    fake_llm.answer = {"reasoning": "r", "answer": "B. Loop of Henle", "confidence": 0.9,
                       "subject_matches": True, "topic_matches": True}
    client.post(f"/questions/{question_id}/validate")
    drain()
    response = client.post(f"/api/v1/questions/{question_id}/review", json={
        "decision": "flag", "content_version": 1})
    assert response.status_code == 200
    assert generate().json()["error"]["code"] == "NO_VERIFIED_SOURCES"


def test_ai_checked_generated_question_is_never_a_source(
        client, generate, make_question, verify, fake_llm, drain):
    verify(make_question())
    drain()
    fake_llm.answer = mcq()
    generated = generate().json()["question_id"]
    fake_llm.answer = {"reasoning": "r", "answer": "A. Furosemide", "confidence": 0.9,
                       "subject_matches": True, "topic_matches": True}
    assert drain()[0]["validation_status"] == "valid"
    assert client.get(f"/api/v1/questions/{generated}").json()["is_ai_checked"] is False
    fake_llm.answer = mcq("Something else about potassium?")
    assert generated not in [s["question_id"] for s in generate().json()["sources"]]


def test_ai_check_does_not_overrule_an_open_human_suggestion(
        client, generate, make_question, fake_llm, drain):
    question_id = make_question()
    url = f"/api/v1/questions/{question_id}"
    correction = client.post(f"{url}/corrections", json={
        "correct_option": "A", "content_version": 1}).json()["correction_id"]
    fake_llm.answer = {"reasoning": "r", "answer": "B. Loop of Henle", "confidence": 0.9,
                       "subject_matches": True, "topic_matches": True}
    client.post(f"/questions/{question_id}/validate")
    drain()
    assert client.get(url).json()["is_ai_checked"] is False
    assert generate().json()["error"]["code"] == "NO_VERIFIED_SOURCES"
    client.post(f"/api/v1/corrections/{correction}/decision",
                json={"decision": "rejected"}).raise_for_status()
    assert client.get(url).json()["is_ai_checked"] is True
    drain()
    fake_llm.answer = mcq()
    assert [s["question_id"] for s in generate().json()["sources"]] == [question_id]


def test_unusable_answer_is_tried_once_more(
        client, generate, make_question, verify, fake_llm, drain, db, topic):
    verify(make_question(SOURCE))
    drain()
    good = mcq() | {"detailed_explanation": "A. Furosemide blocks NKCC2."}
    answers = [MCQ | {"question": SOURCE}, good]
    fake_llm.complete = lambda system, prompt, schema: schema.model_validate(answers.pop(0))
    response = generate()
    assert response.status_code == 200 and answers == []
    # The letter in front of the explanation is dropped, in the answer and in the database.
    assert response.json()["detailed_explanation"] == "Furosemide blocks NKCC2."
    stored = client.get(f"/api/v1/questions/{response.json()['question_id']}").json()
    assert stored["explanation"] == "Furosemide blocks NKCC2."
    assert requests(db, topic) == [("completed", None)]


class TopicEmbedder:
    """Two directions: texts about renin, and everything else."""

    model_name = "lexical-hash-768-v1"
    min_related = 0.6

    def embed(self, text, *, query=False):
        return [1.0, 0.0] + [0.0] * 766 if "renin" in text else [0.0, 1.0] + [0.0] * 766


def test_question_about_something_else_is_tried_once_more(
        generate, make_question, verify, fake_llm, drain):
    verify(make_question(SOURCE))
    drain()
    other, wanted = mcq("What is measured by spirometry?"), mcq("Where is renin made?")
    answers = [other, wanted]
    fake_llm.complete = lambda system, prompt, schema: schema.model_validate(answers.pop(0))
    assert generate(keyword="renin").json()["question"] == wanted["question"]
    # A synonym may be fine, so the last try is kept, with a warning.
    answers += [mcq("Unrelated one?"), last := mcq("Unrelated two?")]
    body = generate(keyword="renin").json()
    assert (body["question"], body["keyword_used"]) == (last["question"], False)


@pytest.mark.parametrize("text", [
    "A. Because.", "A) Because.", "Ans. A: Because.", "Answer: A. Because.", "Ans. is 'A'. Because.",
    "Ans. is 'A' ie Because.", "(A). Because.",
    "Because."])
def test_letter_before_the_explanation_is_dropped(text):
    answer = GeneratedMCQ.model_validate(MCQ | {"detailed_explanation": text})
    assert _explanation(answer) == "Because."


def test_repeated_option_before_the_explanation_is_dropped():
    text = "Furosemide is a loop diuretic."
    for start in ("", "Furosemide ", "A. Furosemide\n"):
        answer = GeneratedMCQ.model_validate(MCQ | {"detailed_explanation": start + text})
        assert _explanation(answer) == text


def test_explanation_starting_with_the_word_a_is_kept():
    text = "A loop diuretic blocks NKCC2."
    assert _explanation(GeneratedMCQ.model_validate(MCQ | {"detailed_explanation": text})) == text


def test_keyword_without_related_source_is_reported(
        generate, make_question, verify, fake_llm, drain, monkeypatch, db, topic):
    monkeypatch.setattr("app.workers.validation_worker.get_embedder", TopicEmbedder)
    app.dependency_overrides[get_embedder] = TopicEmbedder
    verify(make_question("Which cells secrete renin?"))
    drain()
    covered = []
    for keyword in ("renin", "banana", None):
        fake_llm.answer = mcq()
        covered.append(generate(keyword=keyword).json()["keyword_covered"])
    assert covered == [True, False, None]
    assert [row[0] for row in db.execute(
        "SELECT retrieval_params->'keyword_covered' FROM generation_requests "
        "WHERE subject_id = %s ORDER BY 1", (topic[0],)).fetchall()].count(False) == 1


def test_without_keyword_the_sources_vary(generate, make_question, verify, fake_llm, drain):
    for n in range(8):
        verify(make_question(f"Question {n} about {uuid.uuid4().hex} {uuid.uuid4().hex}?"))
    drain()
    picks = set()
    for _ in range(8):
        fake_llm.answer = mcq()
        sources = [s["question_id"] for s in generate().json()["sources"]]
        assert len(set(sources)) == 5
        picks.add(tuple(sources))
    assert len(picks) > 1


@pytest.mark.parametrize("keyword", ["???", "the"])
def test_keyword_without_a_searchable_word(generate, fake_llm, keyword):
    response = generate(keyword=keyword)
    assert response.status_code == 422
    assert "no word to search for" in response.json()["error"]["message"]


@pytest.mark.parametrize("keyword,question,correct,used", [
    ("scabies", "Which drug treats scabies?", "Ivermectin", True),
    ("Gottron papules", "Where are Gottron's papules seen?", "Knuckles", True),
    ("scabies", "An itchy child. Diagnosis?", "Scabies", True),
    ("scabies", "An itchy child. Diagnosis?", "Eczema", False),
    ("MI", "What is the first test in MI?", "ECG", True),
    ("MI", "Which vitamin prevents scurvy?", "Vitamin C", False)])
def test_whether_a_question_uses_the_keyword(keyword, question, correct, used):
    answer = GeneratedMCQ.model_validate(MCQ | {
        "question": question, "options": MCQ["options"] | {"A": correct, "B": "Scabies mite"}})
    assert _uses_keyword(keyword, answer) is used


def test_near_copy_of_an_earlier_generated_question_is_refused(
        generate, make_question, verify, fake_llm, drain):
    verify(make_question(SOURCE))
    drain()
    first = mcq("A 65-year-old man has a painful, warm, red lesion with a raised border on his leg.")
    fake_llm.answer = first
    assert generate().status_code == 200
    fake_llm.answer = first | {"question": first["question"].replace("65-year", "56-year")}
    response = generate()
    assert (response.status_code, response.json()["error"]["code"]) == (502, "GENERATION_DUPLICATE")
