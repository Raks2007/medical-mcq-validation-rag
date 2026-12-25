import json

from psycopg.rows import dict_row

from app.repositories.catalog_repository import AI_CHECKED, VERIFIED_STATUSES

CONTENT_TYPE = "question_with_options"


def _to_vector(values: list[float]) -> str:
    return "[" + ",".join(f"{v:.8g}" for v in values) + "]"


def is_current(conn, question: dict, model_name: str) -> bool:
    return conn.execute(
        """
        SELECT EXISTS (SELECT 1 FROM question_embeddings
                       WHERE question_id = %s AND model_name = %s AND content_type = %s
                         AND content_version = %s AND is_active)
        """,
        (question["question_id"], model_name, CONTENT_TYPE, question["content_version"]),
    ).fetchone()[0]


def save(conn, question: dict, model_name: str, vector: list[float]) -> int:
    """The database rejects a vector built from outdated content (MQ001) and
    retires the previous active one."""
    return conn.execute(
        """
        INSERT INTO question_embeddings
            (question_id, model_name, content_type, embedding, content_version, content_hash)
        VALUES (%s, %s, %s, %s::vector, %s, %s) RETURNING embedding_id
        """,
        (question["question_id"], model_name, CONTENT_TYPE, _to_vector(vector),
         question["content_version"], question["content_hash"]),
    ).fetchone()[0]


_CANDIDATES = f"""
    SELECT q.question_id, q.question_text, q.explanation,
           q.content_version, q.content_hash, e.embedding,
           q.status = ANY(%(statuses)s) AS is_human_verified
    FROM questions q
    JOIN question_embeddings e
      ON e.question_id = q.question_id AND e.is_active
     AND e.model_name = %(model)s AND e.content_type = %(content_type)s
     AND e.content_version = q.content_version
    WHERE q.subject_id = %(subject_id)s
      AND (%(topic_id)s::bigint IS NULL OR q.topic_id = %(topic_id)s)
      AND (q.status = ANY(%(statuses)s) OR {AI_CHECKED})
      AND q.source_type IN ('medmcqa', 'manual')
"""


def _candidate_params(model_name: str, subject_id: int, topic_id: int | None) -> dict:
    return {"model": model_name, "content_type": CONTENT_TYPE, "subject_id": subject_id,
            "topic_id": topic_id, "statuses": VERIFIED_STATUSES}


def random_source_vector(conn, *, model_name: str, subject_id: int,
                         topic_id: int | None) -> list[float] | None:
    """The vector of one source picked at random, or None if there is none."""
    row = conn.execute(
        f"SELECT c.embedding::text FROM ({_CANDIDATES}) c ORDER BY random() LIMIT 1",
        _candidate_params(model_name, subject_id, topic_id)).fetchone()
    return json.loads(row[0]) if row else None


def search_sources(conn, *, vector: list[float], model_name: str, subject_id: int,
                   topic_id: int | None, limit: int) -> list[dict]:
    """Nearest human-verified or AI-checked questions of one topic, or of the
    whole subject when topic_id is None. The filter runs first (MATERIALIZED),
    so the ranking is exact and cannot miss rows the way a filtered HNSW scan can."""
    with conn.cursor(row_factory=dict_row) as cursor:
        return cursor.execute(
            f"""
            WITH candidates AS MATERIALIZED ({_CANDIDATES})
            SELECT c.question_id, c.question_text, c.explanation,
                   c.content_version, c.content_hash, c.is_human_verified,
                   (1 - (c.embedding <=> %(vector)s::vector))::float8 AS similarity,
                   question_options_snapshot(c.question_id) AS options
            FROM candidates c
            ORDER BY c.embedding <=> %(vector)s::vector, c.question_id
            LIMIT %(limit)s
            """,
            _candidate_params(model_name, subject_id, topic_id) | {
                "vector": _to_vector(vector), "limit": limit},
        ).fetchall()
