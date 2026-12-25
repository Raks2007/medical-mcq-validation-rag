from psycopg.rows import dict_row

_SELECT = """
    SELECT c.correction_id, c.question_id, c.validation_id, c.base_content_version,
           c.proposed_changes, c.status, c.decided_by, c.decided_at, c.decision_note,
           c.applied_by, c.applied_at, c.applied_content_version, c.superseded_reason,
           c.created_at, v.model_name, v.prompt_version, v.confidence::float8 AS confidence,
           v.validation_details, q.question_text, q.content_version
    FROM question_corrections c
    JOIN validation_results v ON v.validation_id = c.validation_id
    JOIN questions q ON q.question_id = c.question_id
"""


def list_all(conn, *, status: str | None, proposed_by: str | None,
             limit: int, offset: int) -> tuple[int, list[dict]]:
    where = """WHERE (%(status)s::text IS NULL OR c.status = %(status)s)
          AND (%(proposed_by)s::text IS NULL
               OR (v.model_name = 'human-review') = (%(proposed_by)s = 'human'))"""
    params = {"status": status, "proposed_by": proposed_by, "limit": limit, "offset": offset}
    with conn.cursor(row_factory=dict_row) as cursor:
        total = cursor.execute(
            f"SELECT count(*) AS n FROM question_corrections c "
            f"JOIN validation_results v ON v.validation_id = c.validation_id {where}", params).fetchone()["n"]
        rows = cursor.execute(
            f"{_SELECT} {where} ORDER BY c.correction_id LIMIT %(limit)s OFFSET %(offset)s",
            params).fetchall()
    return total, rows


def list_for_question(conn, question_id: int) -> list[dict]:
    with conn.cursor(row_factory=dict_row) as cursor:
        return cursor.execute(
            f"{_SELECT} WHERE c.question_id = %s ORDER BY c.correction_id DESC",
            (question_id,)).fetchall()


def get(conn, correction_id: int) -> dict | None:
    with conn.cursor(row_factory=dict_row) as cursor:
        return cursor.execute(
            f"{_SELECT} WHERE c.correction_id = %s", (correction_id,)).fetchone()


def id_for_validation(conn, validation_id: int) -> int | None:
    row = conn.execute(
        "SELECT correction_id FROM question_corrections WHERE validation_id = %s",
        (validation_id,)).fetchone()
    return row[0] if row else None


def has_open(conn, question_id: int) -> bool:
    return conn.execute(
        """
        SELECT EXISTS (SELECT 1 FROM question_corrections
                       WHERE question_id = %s AND status IN ('pending', 'approved'))
        """,
        (question_id,)).fetchone()[0]


def decide(conn, correction_id: int, decision: str, reviewer: str, note: str | None) -> str:
    return conn.execute(
        "SELECT decide_question_correction(%s, %s, %s, %s)",
        (correction_id, decision, reviewer, note)).fetchone()[0]


def apply(conn, correction_id: int, reviewer: str) -> str:
    return conn.execute(
        "SELECT apply_question_correction(%s, %s)", (correction_id, reviewer)).fetchone()[0]


def list_revisions(conn, question_id: int) -> list[dict]:
    with conn.cursor(row_factory=dict_row) as cursor:
        return cursor.execute(
            """
            SELECT revision_id, revision_number, correction_id, previous_content_version,
                   previous_question_text, previous_explanation, previous_options,
                   change_reason, changed_by, created_at
            FROM question_revisions WHERE question_id = %s ORDER BY revision_number DESC
            """,
            (question_id,)).fetchall()
