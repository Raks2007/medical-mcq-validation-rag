from psycopg.rows import dict_row
from psycopg.types.json import Jsonb


def save(conn, question: dict, result: dict) -> int:
    """Append an immutable validation result about the given content version."""
    corrections = result["suggested_corrections"]
    return conn.execute(
        """
        INSERT INTO validation_results (
            question_id, validated_content_version, validated_content_hash,
            model_name, prompt_version, validation_status, is_answer_correct,
            suggested_correct_option, confidence, suggested_corrections, validation_details
        )
        VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
        RETURNING validation_id
        """,
        (
            question["question_id"],
            question["content_version"],
            question["content_hash"],
            result["model_name"],
            result["prompt_version"],
            result["validation_status"],
            result["is_answer_correct"],
            result["suggested_correct_option"],
            result["confidence"],
            Jsonb(corrections) if corrections is not None else None,
            Jsonb(result["validation_details"]),
        ),
    ).fetchone()[0]


def list_for_question(conn, question_id: int) -> list[dict]:
    with conn.cursor(row_factory=dict_row) as cursor:
        return cursor.execute(
            """
            SELECT validation_id, validated_content_version, model_name, prompt_version,
                   validation_status, is_answer_correct, suggested_correct_option,
                   confidence::float8 AS confidence, suggested_corrections,
                   validation_details, created_at
            FROM validation_results WHERE question_id = %s
            ORDER BY validation_id DESC
            """,
            (question_id,),
        ).fetchall()
