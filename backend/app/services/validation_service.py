from app.core import config
from app.core.database import get_db_connection
from app.core.errors import NotFoundError
from app.integrations import llm_validator, mock_validator
from app.integrations.llm import LLMClient
from app.integrations.llm_validator import validate_with_llm
from app.integrations.mock_validator import validate_question
from app.repositories import job_repository, question_repository, validation_repository
from app.services.indexing_service import EMBED_JOB

VALIDATE_JOB = "validate_question"


def enqueue_validation(question_id: int) -> tuple[int, bool]:
    with get_db_connection() as conn:
        if question_repository.get_question(conn, question_id) is None:
            raise NotFoundError("Question not found.")
        return job_repository.enqueue(conn, VALIDATE_JOB, question_id, priority=5)


def enqueue_validation_batch(subject_id: int | None, limit: int) -> list[int]:
    validator = mock_validator if config.llm_provider() == "mock" else llm_validator
    with get_db_connection() as conn:
        question_ids = question_repository.select_unvalidated_ids(
            conn, subject_id=subject_id, prompt_version=validator.PROMPT_VERSION, limit=limit)
        return [job_repository.enqueue(conn, VALIDATE_JOB, qid)[0] for qid in question_ids]


def cancel_queued_validation(user_name: str) -> int:
    with get_db_connection() as conn:
        return job_repository.cancel_queued(conn, VALIDATE_JOB, f"stopped by {user_name}")


def get_job(job_id: int) -> dict:
    with get_db_connection() as conn:
        job = job_repository.get(conn, job_id)
    if job is None:
        raise NotFoundError("Job not found.")
    return job


def get_validation_history(question_id: int) -> dict:
    with get_db_connection() as conn:
        question = question_repository.get_question(conn, question_id)
        if question is None:
            raise NotFoundError("Question not found.")
        results = validation_repository.list_for_question(conn, question_id)
    for result in results:
        result["is_current"] = result["validated_content_version"] == question["content_version"]
    return {
        "question_id": question_id,
        "question_status": question["status"],
        "content_version": question["content_version"],
        "results": results,
    }


def process_validation_job(job: dict, llm: LLMClient | None) -> dict:
    """Validate one question and complete its job.

    The model call happens between two short transactions, so no lock is held
    while waiting for it. Results and job completion commit together.
    """
    with get_db_connection() as conn:
        question = question_repository.get_question(conn, job["question_id"])
    if question is None:
        raise NotFoundError("Question not found.")

    result = validate_with_llm(llm, question) if llm else validate_question(question)

    with get_db_connection() as conn:
        validation_id = validation_repository.save(conn, question, result)
        # An automated "valid" leaves the status alone: only a human reviewer
        # can mark a question verified (see review_service). It does make the
        # question AI-checked, so generation may use it once it is indexed.
        if result["validation_status"] == "invalid":
            question_repository.flag_if_pending(
                conn, question["question_id"], question["content_version"])
        elif question_repository.get_question(conn, question["question_id"])["is_ai_checked"]:
            # Ahead of queued batch checks, so sources appear as the batch runs.
            job_repository.enqueue(conn, EMBED_JOB, question["question_id"], priority=1)
        summary = {
            "question_id": question["question_id"],
            "validation_id": validation_id,
            "validation_status": result["validation_status"],
            "mode": "llm" if llm else "mock",
        }
        job_repository.complete(conn, job, summary)
    return summary
