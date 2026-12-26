from psycopg.rows import dict_row
from psycopg.types.json import Jsonb


def create_request(conn, *, subject_id: int, topic_id: int | None, keyword: str | None,
                   model_name: str, embedding_model_name: str, requested_by: str) -> int:
    return conn.execute(
        """
        INSERT INTO generation_requests (subject_id, topic_id, query_text, model_name,
                                         embedding_model_name, requested_by)
        VALUES (%s, %s, %s, %s, %s, %s) RETURNING generation_request_id
        """,
        (subject_id, topic_id, keyword, model_name, embedding_model_name, requested_by),
    ).fetchone()[0]


def start_request(conn, request_id: int, retrieval_params: dict) -> None:
    conn.execute(
        "UPDATE generation_requests SET status = 'running', retrieval_params = %s "
        "WHERE generation_request_id = %s", (Jsonb(retrieval_params), request_id))


def get_request(conn, request_id: int) -> dict | None:
    with conn.cursor(row_factory=dict_row) as cursor:
        return cursor.execute(
            """
            SELECT g.generation_request_id, g.subject_id, g.topic_id, g.query_text AS keyword,
                   g.error_message, j.status, j.result
            FROM generation_requests g
            JOIN background_jobs j USING (generation_request_id)
            WHERE g.generation_request_id = %s
            """, (request_id,)).fetchone()


def finish_request(conn, request_id: int, error: str | None = None) -> None:
    conn.execute(
        """
        UPDATE generation_requests
        SET status = %s, error_message = %s, completed_at = now()
        WHERE generation_request_id = %s
        """,
        ("failed" if error else "completed", error, request_id),
    )


def add_references(conn, generated_question_id: int, sources: list[dict]) -> None:
    with conn.cursor() as cursor:
        cursor.executemany(
            """
            INSERT INTO generated_question_references
                (generated_question_id, source_question_id, source_content_version,
                 source_content_hash, similarity_score, retrieval_rank)
            VALUES (%s, %s, %s, %s, %s, %s)
            """,
            [
                (generated_question_id, s["question_id"], s["content_version"],
                 s["content_hash"], s["similarity"], rank)
                for rank, s in enumerate(sources, start=1)
            ],
        )


def list_references(conn, question_id: int) -> list[dict]:
    with conn.cursor(row_factory=dict_row) as cursor:
        return cursor.execute(
            """
            SELECT r.source_question_id AS question_id, r.source_content_version,
                   r.similarity_score::float8 AS similarity, r.retrieval_rank, q.question_text,
                   q.status IN ('validated', 'corrected') AS is_human_verified
            FROM generated_question_references r
            JOIN questions q ON q.question_id = r.source_question_id
            WHERE r.generated_question_id = %s ORDER BY r.retrieval_rank
            """,
            (question_id,)).fetchall()
