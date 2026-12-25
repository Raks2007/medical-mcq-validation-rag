from typing import Literal

from fastapi import APIRouter, Depends, Query

from app.core.auth import Reviewer, require
from app.schemas.question import QuestionCreate
from app.schemas.review import CorrectionProposal, QuestionReview
from app.services import question_service, review_service, validation_service
from app.workers.validation_worker import run_one_validation_job

# Mounted twice in main.py: at /api/v1 and, for existing callers, at the root.
router = APIRouter(prefix="/questions", tags=["Questions"])


@router.post("/", dependencies=[Depends(require("create"))])
def create_question_endpoint(question: QuestionCreate):
    question_id = question_service.create_question_service(question)
    return {"message": "Question created successfully", "question_id": question_id}


@router.post("/worker/run-one", tags=["Jobs"], dependencies=[Depends(require("run_worker"))])
def run_validation_worker_endpoint():
    """Process one queued job in this request (development helper)."""
    return run_one_validation_job()


@router.post("/{question_id}/validate", tags=["Validation"],
             dependencies=[Depends(require("validate"))])
def enqueue_validation_endpoint(question_id: int):
    job_id, created = validation_service.enqueue_validation(question_id)
    return {
        "message": "Validation job queued" if created else "Validation is already queued",
        "job_id": job_id,
        "question_id": question_id,
    }


@router.get("/")
def list_questions_endpoint(
    status: Literal["pending_validation", "validated", "flagged", "corrected",
                    "rejected", "archived"] | None = None,
    subject_id: int | None = Query(default=None, gt=0),
    topic_id: int | None = Query(default=None, gt=0),
    source_type: Literal["medmcqa", "generated", "manual"] | None = None,
    ai_checked: bool | None = None,
    search: str | None = Query(default=None, max_length=200),
    limit: int = Query(default=20, ge=1, le=100),
    offset: int = Query(default=0, ge=0),
):
    return question_service.list_questions(
        status=status, subject_id=subject_id, topic_id=topic_id, source_type=source_type,
        ai_checked=ai_checked, search=search, limit=limit, offset=offset)


@router.get("/{question_id}")
def get_question_endpoint(question_id: int):
    return question_service.get_question_detail(question_id)


@router.get("/{question_id}/validation", tags=["Validation"])
def get_question_validation_endpoint(question_id: int):
    return validation_service.get_validation_history(question_id)


@router.post("/{question_id}/review", tags=["Review"])
def review_question_endpoint(question_id: int, review: QuestionReview, user: Reviewer):
    return review_service.review_question(
        question_id, reviewer=user.name, **review.model_dump())


@router.get("/{question_id}/corrections", tags=["Corrections"])
def get_question_corrections_endpoint(question_id: int):
    return {"items": review_service.list_question_corrections(question_id)}


@router.post("/{question_id}/corrections", tags=["Corrections"], status_code=201)
def propose_correction_endpoint(question_id: int, proposal: CorrectionProposal, user: Reviewer):
    changes = proposal.model_dump(
        include={"question_text", "explanation", "correct_option", "options"}, exclude_none=True)
    return review_service.propose_correction(
        question_id, reviewer=user.name, note=proposal.note,
        content_version=proposal.content_version, changes=changes)
