from fastapi import APIRouter, Depends, Query

from app.core.auth import require
from app.schemas.quiz import MAX_QUESTIONS, QuizSubmission
from app.services import quiz_service

# Not behind the "read" permission: this is all a user account may do.
router = APIRouter(prefix="/quiz", tags=["Test"], dependencies=[Depends(require("take_test"))])


@router.get("")
def start_quiz_endpoint(count: int = Query(default=10, ge=1, le=MAX_QUESTIONS)):
    """Random checked questions, without subject, topic or answer."""
    return quiz_service.start_quiz(count)


@router.post("")
def mark_quiz_endpoint(submission: QuizSubmission):
    """The score, the answers and the explanations. Nothing is stored."""
    return quiz_service.mark_quiz(submission.answers)
