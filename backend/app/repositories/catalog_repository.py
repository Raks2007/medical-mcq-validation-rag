from psycopg.rows import dict_row

# Statuses only a human decision can produce. Only these feed retrieval.
VERIFIED_STATUSES = ["validated", "corrected"]


def list_subjects(conn) -> list[dict]:
    with conn.cursor(row_factory=dict_row) as cursor:
        return cursor.execute(
            """
            SELECT s.subject_id, s.name, count(q.question_id) AS question_count,
                   count(q.question_id) FILTER (WHERE q.status = ANY(%s)
                       AND q.source_type <> 'generated') AS verified_count
            FROM subjects s LEFT JOIN questions q ON q.subject_id = s.subject_id
            GROUP BY s.subject_id ORDER BY s.name
            """,
            (VERIFIED_STATUSES,),
        ).fetchall()


def list_topics(conn, subject_id: int) -> list[dict]:
    with conn.cursor(row_factory=dict_row) as cursor:
        return cursor.execute(
            """
            SELECT t.topic_id, t.name, count(q.question_id) AS question_count,
                   count(q.question_id) FILTER (WHERE q.status = ANY(%s)
                       AND q.source_type <> 'generated') AS verified_count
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
