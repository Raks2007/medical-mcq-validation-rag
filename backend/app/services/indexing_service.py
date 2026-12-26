from app.core.database import get_db_connection
from app.core.errors import NotFoundError
from app.integrations.embeddings import Embedder
from app.repositories import embedding_repository, job_repository, question_repository
from app.repositories.catalog_repository import VERIFIED_STATUSES

EMBED_JOB = "embed_question"


def embedding_text(question: dict) -> str:
    options = " ".join(o["option_text"] for o in question["options"])
    return f"{question['topic_name'] or ''} {question['question_text']} {options}"


def process_embedding_job(job: dict, embedder: Embedder) -> dict:
    """Index one human-verified or AI-checked question. Anything else is skipped."""
    with get_db_connection() as conn:
        question = question_repository.get_question(conn, job["question_id"])
        if question is None:
            raise NotFoundError("Question not found.")
        eligible = question["is_ai_checked"] or (
            question["status"] in VERIFIED_STATUSES and question["source_type"] != "generated")
        current = embedding_repository.is_current(conn, question, embedder.model_name)

    summary = {"question_id": question["question_id"], "model_name": embedder.model_name}
    vector = None
    if not eligible:
        summary["outcome"] = "skipped_not_eligible"
    elif current:
        summary["outcome"] = "already_indexed"
    else:
        vector = embedder.embed(embedding_text(question))
        summary["outcome"] = "indexed"

    with get_db_connection() as conn:
        if vector is not None:
            embedding_repository.save(conn, question, embedder.model_name, vector)
        job_repository.complete(conn, job, summary)
    return summary
