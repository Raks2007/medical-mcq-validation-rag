"""Questions for a test: human verified (also generated ones) or AI-checked."""

from psycopg.rows import dict_row

from app.repositories.catalog_repository import AI_CHECKED, VERIFIED_STATUSES

_AVAILABLE = f"(q.status = ANY(%(statuses)s) OR {AI_CHECKED})"
_OPTIONS = """
    (SELECT jsonb_object_agg(o.option_label, o.option_text)
     FROM question_options o WHERE o.question_id = q.question_id) AS options"""


def pick_questions(conn, count: int) -> list[dict]:
    """Random questions, without subject, topic, answer or explanation."""
    with conn.cursor(row_factory=dict_row) as cursor:
        return cursor.execute(
            f"""
            SELECT q.question_id, q.content_version, q.question_text, {_OPTIONS}
            FROM questions q WHERE {_AVAILABLE} ORDER BY random() LIMIT %(count)s
            """,
            {"statuses": VERIFIED_STATUSES, "count": count},
        ).fetchall()


def get_answers(conn, question_ids: list[int]) -> dict[int, dict]:
    """The questions that may still be used in a test, with their answers."""
    with conn.cursor(row_factory=dict_row) as cursor:
        rows = cursor.execute(
            f"""
            SELECT q.question_id, q.content_version, q.question_text, q.explanation, {_OPTIONS},
                   (SELECT o.option_label FROM question_options o
                    WHERE o.question_id = q.question_id AND o.is_correct) AS correct_option,
                   q.status = ANY(%(statuses)s) AS is_human_verified
            FROM questions q WHERE q.question_id = ANY(%(ids)s) AND {_AVAILABLE}
            """,
            {"statuses": VERIFIED_STATUSES, "ids": question_ids},
        ).fetchall()
    return {row["question_id"]: row for row in rows}
