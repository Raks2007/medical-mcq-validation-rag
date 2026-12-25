import psycopg
import pytest


def propose(client, question_id, **changes):
    return client.post(f"/api/v1/questions/{question_id}/corrections", json={
        "reviewer": "Dr A", "content_version": 1, **changes})


def decide(client, correction_id, decision):
    return client.post(f"/api/v1/corrections/{correction_id}/decision", json={
        "decision": decision, "reviewer": "Dr B"})


def apply(client, correction_id):
    return client.post(f"/api/v1/corrections/{correction_id}/apply", json={"reviewer": "Dr B"})


def test_human_verification_is_recorded_and_indexed(client, make_question, verify, drain):
    question_id = make_question()
    verify(question_id)
    question = client.get(f"/api/v1/questions/{question_id}").json()
    assert question["status"] == "validated" and question["is_human_verified"]
    record = client.get(f"/api/v1/questions/{question_id}/validation").json()["results"][0]
    assert record["model_name"] == "human-review"
    assert record["validation_details"]["reviewer"] == "Dr Test"
    assert [r["outcome"] for r in drain()] == ["indexed"]


@pytest.mark.parametrize("decision,status", [("flag", "flagged"), ("reject", "rejected")])
def test_flag_and_reject(client, make_question, decision, status):
    question_id = make_question()
    response = client.post(f"/api/v1/questions/{question_id}/review", json={
        "decision": decision, "reviewer": "Dr A", "content_version": 1})
    assert response.json()["status"] == status


def test_correction_changes_content_only_when_applied(client, make_question, drain):
    question_id = make_question()
    correction_id = propose(client, question_id, correct_option="C",
                            options={"D": "Papillary duct"}).json()["correction_id"]

    def content():
        q = client.get(f"/api/v1/questions/{question_id}").json()
        return ([o["option_label"] for o in q["options"] if o["is_correct"]],
                q["options"][3]["option_text"], q["content_version"])

    assert apply(client, correction_id).status_code == 409  # not approved yet
    assert decide(client, correction_id, "approved").json()["status"] == "approved"
    assert content() == (["B"], "Collecting duct", 1)
    assert apply(client, correction_id).json()["outcome"] == "applied"
    assert content() == (["C"], "Papillary duct", 2)

    question = client.get(f"/api/v1/questions/{question_id}").json()
    assert question["status"] == "corrected"
    original = question["revisions"][0]
    assert [o["label"] for o in original["previous_options"] if o["is_correct"]] == ["B"]
    assert original["changed_by"] == "Dr B"
    assert [r["outcome"] for r in drain()] == ["indexed"]


def test_rejected_correction_is_final(client, make_question):
    correction_id = propose(client, make_question(), correct_option="A").json()["correction_id"]
    assert decide(client, correction_id, "rejected").status_code == 200
    response = decide(client, correction_id, "approved")
    assert response.status_code == 409
    assert response.json()["error"]["code"] == "INVALID_STATE"


def test_second_correction_against_old_content_is_superseded(client, make_question):
    question_id = make_question()
    first = propose(client, question_id, correct_option="A").json()["correction_id"]
    second = propose(client, question_id, correct_option="D").json()["correction_id"]
    decide(client, first, "approved")
    apply(client, first)
    items = client.get(f"/api/v1/questions/{question_id}/corrections").json()["items"]
    assert {c["correction_id"]: c["status"] for c in items} == {
        first: "applied", second: "superseded"}


def test_review_guards(client, make_question):
    question_id = make_question()
    review = {"decision": "verify", "reviewer": "Dr A", "content_version": 1}
    url = f"/api/v1/questions/{question_id}/review"
    assert client.post(url, json=review | {"content_version": 9}).json()["error"]["code"] \
        == "STALE_CONTENT"
    assert client.post(url, json=review | {"reviewer": "  "}).status_code == 422
    assert propose(client, question_id, correct_option="B").status_code == 422  # no change
    propose(client, question_id, correct_option="A")
    assert client.post(url, json=review).json()["error"]["code"] == "OPEN_CORRECTIONS"


def test_app_role_cannot_bypass_the_workflow(db, make_question):
    question_id = make_question()
    with pytest.raises(psycopg.errors.InsufficientPrivilege):
        db.execute("UPDATE question_corrections SET status = 'approved'")
    with pytest.raises(psycopg.Error) as error:
        db.execute("UPDATE questions SET question_text = 'x' WHERE question_id = %s",
                   (question_id,))
    assert error.value.sqlstate == "MQ004"
