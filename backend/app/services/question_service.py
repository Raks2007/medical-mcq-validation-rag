from app.core.database import get_db_connection
from app.core.errors import NotFoundError
from app.repositories import (
    catalog_repository,
    correction_repository,
    generation_repository,
    question_repository,
)
from app.schemas.question import QuestionCreate


def create_question_service(question: QuestionCreate) -> int:
    with get_db_connection() as conn:
        return question_repository.create_question(conn, question)


def list_questions(**filters) -> dict:
    with get_db_connection() as conn:
        total, items = question_repository.list_questions(conn, **filters)
    return {"total": total, "items": items}


def get_question_detail(question_id: int) -> dict:
    with get_db_connection() as conn:
        question = question_repository.get_question(conn, question_id)
        if question is None:
            raise NotFoundError("Question not found.")
        question["sources"] = generation_repository.list_references(conn, question_id)
        question["revisions"] = correction_repository.list_revisions(conn, question_id)
    question.pop("content_hash")
    question["is_human_verified"] = question["status"] in catalog_repository.VERIFIED_STATUSES
    return question


def get_overview() -> dict:
    with get_db_connection() as conn:
        return question_repository.counts(conn)


def list_subjects() -> list[dict]:
    with get_db_connection() as conn:
        return catalog_repository.list_subjects(conn)


def list_topics(subject_id: int) -> list[dict]:
    with get_db_connection() as conn:
        if catalog_repository.get_subject_name(conn, subject_id) is None:
            raise NotFoundError("Subject not found.")
        return catalog_repository.list_topics(conn, subject_id)
