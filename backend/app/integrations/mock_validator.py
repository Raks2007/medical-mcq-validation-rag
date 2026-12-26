
PROMPT_VERSION = "mock-v1"


def validate_question(question: dict) -> dict:
    """
    Demo validator.

    This deliberately does not make medical correctness claims.
    It marks questions for human review until a real LLM validator
    is connected.
    """

    return {
        "model_name": "mock-validator-v1",
        "prompt_version": PROMPT_VERSION,
        "validation_status": "needs_review",
        "is_answer_correct": None,
        "suggested_correct_option": None,
        "confidence": 0.0,
        "suggested_corrections": None,
        "validation_details": {
            "validator_type": "mock",
            "message": (
                "Automated medical validation is not enabled. "
                "Human review is required."
            ),
            "question_received": bool(question.get("question_text")),
            "options_received": len(question.get("options", []))
        }
    }
