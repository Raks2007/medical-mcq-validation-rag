"""/api/v1 endpoints other than /questions."""

from typing import Annotated, Literal

from fastapi import APIRouter, Depends, Query

from app.core.auth import Reviewer, User, require
from app.integrations.embeddings import Embedder, get_embedder
from app.integrations.llm import LLMClient, get_llm
from app.schemas.review import (
    CorrectionDecision,
    GenerationRequest,
    IngestionRequest,
    ValidationBatch,
)
from app.services import (
    generation_service,
    ingestion_service,
    question_service,
    review_service,
    validation_service,
)

router = APIRouter()


@router.get("/overview", tags=["Questions"])
def overview_endpoint():
    return question_service.get_overview()


@router.get("/subjects", tags=["Subjects"])
def list_subjects_endpoint():
    return {"items": question_service.list_subjects()}


@router.get("/subjects/{subject_id}/topics", tags=["Subjects"])
def list_topics_endpoint(subject_id: int):
    return {"items": question_service.list_topics(subject_id)}


@router.get("/jobs/{job_id}", tags=["Jobs"])
def get_job_endpoint(job_id: int):
    return validation_service.get_job(job_id)


@router.post("/ingestion", tags=["Ingestion"], status_code=202,
             dependencies=[Depends(require("ingest"))])
def submit_ingestion_endpoint(request: IngestionRequest):
    """Import the next questions of the MedMCQA file on the server."""
    return {"status": "queued", "job_id": ingestion_service.enqueue_ingestion(request.limit),
            "message": "Dataset import queued"}


@router.post("/validation", tags=["Validation"], status_code=202,
             dependencies=[Depends(require("validate"))])
def start_validation_endpoint(batch: ValidationBatch):
    job_ids = validation_service.enqueue_validation_batch(batch.subject_id, batch.limit)
    return {"status": "queued", "queued": len(job_ids), "job_ids": job_ids}


@router.post("/validation/cancel", tags=["Validation"])
def cancel_validation_endpoint(user: Annotated[User, Depends(require("validate"))]):
    """Cancel the checks no worker has started. A running one finishes."""
    return {"cancelled": validation_service.cancel_queued_validation(user.name)}


@router.get("/corrections", tags=["Corrections"])
def list_corrections_endpoint(
    status: Literal["pending", "approved", "rejected", "applied", "superseded"] | None = None,
    proposed_by: Literal["human", "ai"] | None = None,
    limit: int = Query(default=20, ge=1, le=100),
    offset: int = Query(default=0, ge=0),
):
    return review_service.list_corrections(
        status=status, proposed_by=proposed_by, limit=limit, offset=offset)


@router.post("/corrections/{correction_id}/decision", tags=["Corrections"])
def decide_correction_endpoint(correction_id: int, decision: CorrectionDecision, user: Reviewer):
    return review_service.decide_correction(
        correction_id, reviewer=user.name, **decision.model_dump())


@router.post("/corrections/{correction_id}/apply", tags=["Corrections"])
def apply_correction_endpoint(correction_id: int, user: Reviewer):
    return review_service.apply_correction(correction_id, reviewer=user.name)


@router.post("/generation", tags=["Generation"], status_code=202)
def request_generation_endpoint(
    request: GenerationRequest,
    user: Annotated[User, Depends(require("generate"))],
    llm: Annotated[LLMClient | None, Depends(get_llm)],
    embedder: Annotated[Embedder, Depends(get_embedder)],
):
    """Queue one question. The background worker writes it; ask for it below."""
    request_id = generation_service.request_generation(
        subject_id=request.subject_id, topic_id=request.topic_id,
        keyword=request.keyword or None, requested_by=user.name, llm=llm, embedder=embedder)
    return {"status": "queued", "generation_request_id": request_id}


@router.get("/generation/{generation_request_id}", tags=["Generation"],
            dependencies=[Depends(require("generate"))])
def get_generation_endpoint(generation_request_id: int):
    """queued, running, succeeded (with the question) or failed (with the reason)."""
    return generation_service.get_generation(generation_request_id)
