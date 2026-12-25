"""The MCQ test. Nothing is stored: scores exist only in the response."""

from app.core.database import get_db_connection
from app.core.errors import ConflictError
from app.repositories import quiz_repository
from app.schemas.quiz import QuizAnswer


def start_quiz(count: int) -> dict:
    with get_db_connection() as conn:
        questions = quiz_repository.pick_questions(conn, count)
    if not questions:
        raise ConflictError("No questions are ready for a test yet.", "NO_QUIZ_QUESTIONS")
    return {"questions": questions}


def mark_quiz(answers: list[QuizAnswer]) -> dict:
    with get_db_connection() as conn:
        known = quiz_repository.get_answers(conn, [a.question_id for a in answers])
    results = []
    for answer in answers:
        question = known.get(answer.question_id)
        # Flagged or corrected during the test: it cannot be marked fairly.
        if question is None or question["content_version"] != answer.content_version:
            continue
        results.append(question | {
            "chosen": answer.chosen,
            "is_correct": answer.chosen == question["correct_option"]})
    return {
        "score": sum(r["is_correct"] for r in results),
        "total": len(results),
        "withdrawn": len(answers) - len(results),
        "results": results,
    }
