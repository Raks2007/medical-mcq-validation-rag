from psycopg.rows import dict_row

from app.repositories.catalog_repository import AI_CHECKED
from app.schemas.question import QuestionCreate


def _insert_options(cursor, question_id: int, options: list[tuple[str, str, bool]]) -> None:
    cursor.executemany(
        """
        INSERT INTO question_options (question_id, option_label, option_text, is_correct)
        VALUES (%s, %s, %s, %s)
        """,
        [(question_id, *option) for option in options],
    )


def create_question(conn, question: QuestionCreate) -> int:
    with conn.cursor() as cursor:
        cursor.execute(
            """
            INSERT INTO questions (
                source_type, external_id, dataset_split, question_text, explanation,
                choice_type, subject_id, topic_id, difficulty, status
            )
            VALUES ('medmcqa', %s, %s, %s, %s, 'single', %s, %s, %s, 'pending_validation')
            RETURNING question_id
            """,
            (
                question.external_id,
                question.dataset_split,
                question.question_text,
                question.explanation,
                question.subject_id,
                question.topic_id,
                question.difficulty,
            ),
        )
        question_id = cursor.fetchone()[0]
        _insert_options(cursor, question_id, [
            (o.option_label, o.option_text, o.is_correct) for o in question.options
        ])
    return question_id


def create_generated_question(conn, *, request_id: int, subject_id: int, topic_id: int,
                              question_text: str, explanation: str,
                              options: dict[str, str], correct_option: str) -> int:
    with conn.cursor() as cursor:
        cursor.execute(
            """
            INSERT INTO questions (
                source_type, generation_request_id, question_text, explanation,
                choice_type, subject_id, topic_id, status
            )
            VALUES ('generated', %s, %s, %s, 'single', %s, %s, 'pending_validation')
            RETURNING question_id
            """,
            (request_id, question_text, explanation, subject_id, topic_id),
        )
        question_id = cursor.fetchone()[0]
        _insert_options(cursor, question_id, [
            (label, options[label], label == correct_option) for label in "ABCD"
        ])
    return question_id


def get_question(conn, question_id: int, *, lock: bool = False) -> dict | None:
    """The question with its options. `lock` holds the row until commit."""
    with conn.cursor(row_factory=dict_row) as cursor:
        cursor.execute(
            f"""
            SELECT q.question_id, q.source_type, q.external_id, q.dataset_split,
                   q.generation_request_id, q.question_text, q.explanation, q.choice_type,
                   q.subject_id, s.name AS subject_name, q.topic_id, t.name AS topic_name,
                   q.difficulty, q.status, q.content_version, q.content_hash,
                   q.created_at, q.updated_at, {AI_CHECKED} AS is_ai_checked
            FROM questions q
            JOIN subjects s ON s.subject_id = q.subject_id
            LEFT JOIN topics t ON t.topic_id = q.topic_id
            WHERE q.question_id = %s
            {"FOR NO KEY UPDATE OF q" if lock else ""}
            """,
            (question_id,),
        )
        question = cursor.fetchone()
        if question is None:
            return None
        cursor.execute(
            """
            SELECT option_label, option_text, is_correct
            FROM question_options WHERE question_id = %s ORDER BY option_label
            """,
            (question_id,),
        )
        question["options"] = cursor.fetchall()
    return question


def list_questions(conn, *, status: str | None, subject_id: int | None,
                   topic_id: int | None, source_type: str | None, search: str | None,
                   ai_checked: bool | None, limit: int, offset: int) -> tuple[int, list[dict]]:
    pattern = None
    if search:
        escaped = search.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")
        pattern = f"%{escaped}%"
    where = f"""
        WHERE (%(status)s::text IS NULL OR q.status = %(status)s)
          AND (%(subject_id)s::bigint IS NULL OR q.subject_id = %(subject_id)s)
          AND (%(topic_id)s::bigint IS NULL OR q.topic_id = %(topic_id)s)
          AND (%(source_type)s::text IS NULL OR q.source_type = %(source_type)s)
          AND (%(ai_checked)s::boolean IS NULL OR {AI_CHECKED} = %(ai_checked)s)
          AND (%(pattern)s::text IS NULL OR q.question_text ILIKE %(pattern)s)
    """
    params = {
        "status": status, "subject_id": subject_id, "topic_id": topic_id,
        "source_type": source_type, "ai_checked": ai_checked, "pattern": pattern, "limit": limit, "offset": offset,
    }
    with conn.cursor(row_factory=dict_row) as cursor:
        cursor.execute(f"SELECT count(*) AS total FROM questions q {where}", params)
        total = cursor.fetchone()["total"]
        cursor.execute(
            f"""
            SELECT q.question_id, q.question_text, q.source_type, q.status,
                   {AI_CHECKED} AS is_ai_checked,
                   s.name AS subject_name, t.name AS topic_name,
                   v.validation_status AS latest_validation_status,
                   v.model_name AS latest_validation_model
            FROM questions q
            JOIN subjects s ON s.subject_id = q.subject_id
            LEFT JOIN topics t ON t.topic_id = q.topic_id
            LEFT JOIN LATERAL (
                SELECT validation_status, model_name FROM validation_results
                WHERE question_id = q.question_id
                ORDER BY validation_id DESC LIMIT 1
            ) v ON true
            {where}
            ORDER BY q.question_id
            LIMIT %(limit)s OFFSET %(offset)s
            """,
            params,
        )
        return total, cursor.fetchall()


def set_status(conn, question_id: int, status: str) -> None:
    conn.execute("UPDATE questions SET status = %s WHERE question_id = %s", (status, question_id))


def flag_if_pending(conn, question_id: int, content_version: int) -> bool:
    """Flag a question nobody has reviewed yet, if its content is still the
    version that was checked. Never overrides a human decision."""
    return conn.execute(
        """
        UPDATE questions SET status = 'flagged'
        WHERE question_id = %s AND content_version = %s AND status = 'pending_validation'
        """,
        (question_id, content_version),
    ).rowcount == 1


def select_unvalidated_ids(conn, *, subject_id: int | None, prompt_version: str,
                           limit: int) -> list[int]:
    """Pending questions whose current content was not yet checked with this
    prompt, without an open suggestion or validation job."""
    rows = conn.execute(
        """
        SELECT q.question_id FROM questions q
        WHERE q.status = 'pending_validation'
          AND (%(subject_id)s::bigint IS NULL OR q.subject_id = %(subject_id)s)
          AND NOT EXISTS (SELECT 1 FROM validation_results v
                          WHERE v.question_id = q.question_id
                            AND v.validated_content_version = q.content_version
                            AND v.prompt_version = %(prompt_version)s)
          AND NOT EXISTS (SELECT 1 FROM question_corrections c
                          WHERE c.question_id = q.question_id
                            AND c.status IN ('pending', 'approved'))
          AND NOT EXISTS (SELECT 1 FROM background_jobs j
                          WHERE j.question_id = q.question_id
                            AND j.job_type = 'validate_question'
                            AND j.status IN ('queued', 'running'))
        ORDER BY q.question_id LIMIT %(limit)s
        """,
        {"subject_id": subject_id, "prompt_version": prompt_version, "limit": limit},
    ).fetchall()
    return [row[0] for row in rows]


def generated_texts(conn, subject_id: int) -> list[str]:
    return [row[0] for row in conn.execute(
        "SELECT question_text FROM questions WHERE source_type = 'generated' AND subject_id = %s",
        (subject_id,)).fetchall()]


def text_exists(conn, question_text: str) -> bool:
    """Whether a question with the same words is already stored."""
    normalize = r"btrim(regexp_replace(lower({}), '[^[:alnum:]]+', ' ', 'g'))"
    return conn.execute(
        f"SELECT EXISTS (SELECT 1 FROM questions WHERE {normalize.format('question_text')}"
        f" = {normalize.format('%s::text')})",
        (question_text,),
    ).fetchone()[0]


def counts(conn) -> dict:
    with conn.cursor(row_factory=dict_row) as cursor:
        by_status = cursor.execute(
            "SELECT status, count(*) AS n FROM questions GROUP BY status").fetchall()
        generated = cursor.execute(
            "SELECT count(*) AS n FROM questions WHERE source_type = 'generated'").fetchone()
        ai_checked = cursor.execute(
            f"SELECT count(*) AS n FROM questions q WHERE {AI_CHECKED}").fetchone()
        corrections = cursor.execute(
            "SELECT count(*) AS n FROM question_corrections WHERE status IN ('pending', 'approved')"
        ).fetchone()
        jobs = cursor.execute(
            "SELECT count(*) AS n, count(*) FILTER (WHERE job_type = 'validate_question') "
            "AS checks FROM background_jobs WHERE status IN ('queued', 'running')"
        ).fetchone()
        indexed = cursor.execute(
            "SELECT count(DISTINCT question_id) AS n FROM question_embeddings WHERE is_active"
        ).fetchone()
    return {
        "questions_by_status": {r["status"]: r["n"] for r in by_status},
        "ai_checked_questions": ai_checked["n"],
        "generated_questions": generated["n"],
        "open_corrections": corrections["n"],
        "open_jobs": jobs["n"],
        "open_checks": jobs["checks"],
        "indexed_questions": indexed["n"],
    }
