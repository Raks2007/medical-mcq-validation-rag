from psycopg.rows import dict_row

# Statuses only a human decision can produce.
VERIFIED_STATUSES = ["validated", "corrected"]

# SQL condition on `questions q`: nobody has reviewed it, but the latest check of
# its current content is an AI that did not see the marked answer and chose the
# same one, and no correction suggestion is open. That is evidence, not
# verification, so the status stays unchanged.
AI_CHECKED = """(
    q.status = 'pending_validation' AND q.source_type <> 'generated' AND (
        SELECT v.validation_status = 'valid' AND right(v.prompt_version, 6) = '-blind'
               AND v.validated_content_version = q.content_version
        FROM validation_results v WHERE v.question_id = q.question_id
        ORDER BY v.validation_id DESC LIMIT 1) IS TRUE
    AND NOT EXISTS (
        SELECT 1 FROM question_corrections c
        WHERE c.question_id = q.question_id AND c.status IN ('pending', 'approved')))"""


def list_subjects(conn) -> list[dict]:
    with conn.cursor(row_factory=dict_row) as cursor:
        return cursor.execute(
            f"""
            SELECT s.subject_id, s.name, count(q.question_id) AS question_count,
                   count(q.question_id) FILTER (WHERE q.status = ANY(%s)
                       AND q.source_type <> 'generated') AS verified_count,
                   count(q.question_id) FILTER (WHERE {AI_CHECKED}) AS ai_checked_count
            FROM subjects s LEFT JOIN questions q ON q.subject_id = s.subject_id
            GROUP BY s.subject_id ORDER BY s.name
            """,
            (VERIFIED_STATUSES,),
        ).fetchall()


def list_topics(conn, subject_id: int) -> list[dict]:
    with conn.cursor(row_factory=dict_row) as cursor:
        return cursor.execute(
            f"""
            SELECT t.topic_id, t.name, count(q.question_id) AS question_count,
                   count(q.question_id) FILTER (WHERE q.status = ANY(%s)
                       AND q.source_type <> 'generated') AS verified_count,
                   count(q.question_id) FILTER (WHERE {AI_CHECKED}) AS ai_checked_count
            FROM topics t LEFT JOIN questions q ON q.topic_id = t.topic_id
            WHERE t.subject_id = %s
            GROUP BY t.topic_id ORDER BY t.name
            """,
            (VERIFIED_STATUSES, subject_id),
        ).fetchall()


def get_subject_name(conn, subject_id: int) -> str | None:
    row = conn.execute("SELECT name FROM subjects WHERE subject_id = %s", (subject_id,)).fetchone()
    return row[0] if row else None


def get_topic_name(conn, subject_id: int, topic_id: int) -> str | None:
    row = conn.execute(
        "SELECT name FROM topics WHERE topic_id = %s AND subject_id = %s",
        (topic_id, subject_id),
    ).fetchone()
    return row[0] if row else None
