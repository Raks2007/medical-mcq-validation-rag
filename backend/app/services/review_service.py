"""Human review: the only code that marks a question verified or changes its
content.

Schema V3 has no table for reviews of a question as a whole, so each one is
stored as an immutable validation_results row with model_name 'human-review'
and the reviewer in validation_details. Corrections use question_corrections.

The reviewer's name comes from the signed-in account.
"""

from app.core.database import get_db_connection
from app.core.errors import ConflictError, InvalidRequestError, NotFoundError
from app.repositories import (
    correction_repository,
    job_repository,
    question_repository,
    validation_repository,
)
from app.services.indexing_service import EMBED_JOB

HUMAN_MODEL = "human-review"
HUMAN_PROMPT = "human-review-v1"

# decision -> (question status, validation_status, is_answer_correct)
_DECISIONS = {
    "verify": ("validated", "valid", True),
    "flag": ("flagged", "needs_review", None),
    "reject": ("rejected", "invalid", None),
}


def _lock_question(conn, question_id: int, content_version: int) -> dict:
    question = question_repository.get_question(conn, question_id, lock=True)
    if question is None:
        raise NotFoundError("Question not found.")
    if question["content_version"] != content_version:
        raise ConflictError(
            "The question changed since you opened it. Reload it and review again.",
            "STALE_CONTENT")
    return question


def _human_result(status: str, *, reviewer: str, note: str | None, action: str,
                  is_answer_correct: bool | None = None, correct_option: str | None = None,
                  corrections: dict | None = None) -> dict:
    return {
        "model_name": HUMAN_MODEL,
        "prompt_version": HUMAN_PROMPT,
        "validation_status": status,
        "is_answer_correct": is_answer_correct,
        "suggested_correct_option": correct_option,
        "confidence": None,
        "suggested_corrections": corrections,
        "validation_details": {
            "validator_type": "human", "reviewer": reviewer, "action": action, "message": note,
        },
    }


def review_question(question_id: int, *, decision: str, reviewer: str, note: str | None,
                    content_version: int) -> dict:
    question_status, validation_status, answer_correct = _DECISIONS[decision]
    with get_db_connection() as conn:
        question = _lock_question(conn, question_id, content_version)
        if decision == "verify" and correction_repository.has_open(conn, question_id):
            raise ConflictError(
                "Decide the open correction suggestions before verifying this question.",
                "OPEN_CORRECTIONS")
        validation_id = validation_repository.save(conn, question, _human_result(
            validation_status, reviewer=reviewer, note=note, action=decision,
            is_answer_correct=answer_correct))
        question_repository.set_status(conn, question_id, question_status)
        if decision == "verify" and question["source_type"] != "generated":
            job_repository.enqueue(conn, EMBED_JOB, question_id)
    return {"question_id": question_id, "status": question_status, "validation_id": validation_id}


def propose_correction(question_id: int, *, reviewer: str, note: str | None,
                       content_version: int, changes: dict) -> dict:
    """Open a correction suggested by a human. It still has to be approved and
    applied; the question itself does not change here."""
    with get_db_connection() as conn:
        question = _lock_question(conn, question_id, content_version)

        options = {o["option_label"]: o["option_text"] for o in question["options"]}
        marked = {o["option_label"] for o in question["options"] if o["is_correct"]}
        correct_option = changes.get("correct_option")
        if correct_option and marked == {correct_option}:
            correct_option = None
        content = {}
        for field in ("question_text", "explanation"):
            if changes.get(field) and changes[field] != question[field]:
                content[field] = changes[field]
        changed_options = {k: v for k, v in (changes.get("options") or {}).items()
                           if v != options[k]}
        if changed_options:
            content["options"] = changed_options
        if not content and not correct_option:
            raise InvalidRequestError("The proposal does not change the question.")

        validation_id = validation_repository.save(conn, question, _human_result(
            "needs_review", reviewer=reviewer, note=note, action="propose_correction",
            is_answer_correct=False if correct_option else None,
            correct_option=correct_option, corrections=content or None))
        # The database opened the correction (validation_results_open_correction).
        correction_id = correction_repository.id_for_validation(conn, validation_id)
    return {"question_id": question_id, "correction_id": correction_id, "status": "pending"}


def list_corrections(**filters) -> dict:
    with get_db_connection() as conn:
        total, items = correction_repository.list_all(conn, **filters)
    return {"total": total, "items": items}


def list_question_corrections(question_id: int) -> list[dict]:
    with get_db_connection() as conn:
        if question_repository.get_question(conn, question_id) is None:
            raise NotFoundError("Question not found.")
        return correction_repository.list_for_question(conn, question_id)


def _require_correction(conn, correction_id: int) -> dict:
    correction = correction_repository.get(conn, correction_id)
    if correction is None:
        raise NotFoundError("Correction not found.")
    return correction


def decide_correction(correction_id: int, *, decision: str, reviewer: str,
                      note: str | None) -> dict:
    with get_db_connection() as conn:
        question_id = _require_correction(conn, correction_id)["question_id"]
        status = correction_repository.decide(conn, correction_id, decision, reviewer, note)
        # The open suggestion may have been all that kept it from being a source.
        if question_repository.get_question(conn, question_id)["is_ai_checked"]:
            job_repository.enqueue(conn, EMBED_JOB, question_id, priority=1)
    return {"correction_id": correction_id, "status": status}


def apply_correction(correction_id: int, *, reviewer: str) -> dict:
    """Write an approved correction to the question. The database keeps the
    previous content in question_revisions in the same transaction."""
    with get_db_connection() as conn:
        correction = _require_correction(conn, correction_id)
        outcome = correction_repository.apply(conn, correction_id, reviewer)
        question = question_repository.get_question(conn, correction["question_id"])
        if outcome == "applied" and question["source_type"] != "generated":
            job_repository.enqueue(conn, EMBED_JOB, question["question_id"])
    return {
        "correction_id": correction_id,
        "question_id": question["question_id"],
        "outcome": outcome,
        "content_version": question["content_version"],
    }
