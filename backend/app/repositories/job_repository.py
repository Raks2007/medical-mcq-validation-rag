"""background_jobs access.

mcq_app may only SELECT and INSERT here. Every state change goes through the
SECURITY DEFINER functions of schema V3. Do not call lock_leased_job(): it is
their internal helper, runs with the caller's rights, and fails with
"permission denied for table background_jobs". complete/fail/heartbeat already
verify the lease through it.
"""

import psycopg
from psycopg.rows import dict_row
from psycopg.types.json import Jsonb


def enqueue(conn, job_type: str, question_id: int, priority: int = 0) -> tuple[int, bool]:
    """Queue a job for the question, or return the one already open.
    The question row lock makes concurrent calls agree on one job."""
    conn.execute(
        "SELECT 1 FROM questions WHERE question_id = %s FOR NO KEY UPDATE", (question_id,))
    row = conn.execute(
        """
        SELECT job_id FROM background_jobs
        WHERE question_id = %s AND job_type = %s
          AND (status = 'queued' OR (status = 'running' AND job_type = 'validate_question'))
        ORDER BY job_id LIMIT 1
        """,
        (question_id, job_type),
    ).fetchone()
    if row:
        return row[0], False
    row = conn.execute(
        """
        INSERT INTO background_jobs (job_type, question_id, payload, priority)
        VALUES (%s, %s, %s, %s) RETURNING job_id
        """,
        (job_type, question_id, Jsonb({"question_id": question_id}), priority),
    ).fetchone()
    return row[0], True


def enqueue_generation(conn, job_type: str, request_id: int) -> int:
    """Ahead of all other jobs, because a person is waiting. Tried once: after
    a failure that person decides."""
    return conn.execute(
        """
        INSERT INTO background_jobs (job_type, generation_request_id, priority, max_attempts)
        VALUES (%s, %s, 10, 1) RETURNING job_id
        """, (job_type, request_id)).fetchone()[0]


def count_open(conn, job_type: str) -> int:
    return conn.execute(
        "SELECT count(*) FROM background_jobs WHERE job_type = %s "
        "AND status IN ('queued', 'running')", (job_type,)).fetchone()[0]


def get(conn, job_id: int) -> dict | None:
    """Public view of a job: no lease token, worker or raw error text."""
    with conn.cursor(row_factory=dict_row) as cursor:
        return cursor.execute(
            """
            SELECT job_id, job_type, status, question_id, attempts, max_attempts, result,
                   last_error IS NOT NULL AS has_error, run_after, created_at, finished_at
            FROM background_jobs WHERE job_id = %s
            """,
            (job_id,),
        ).fetchone()


def claim(conn, worker_id: str, lease: str, job_types: list[str]) -> dict | None:
    with conn.cursor(row_factory=dict_row) as cursor:
        return cursor.execute(
            "SELECT * FROM claim_background_job(%s, %s::interval, %s::text[])",
            (worker_id, lease, job_types),
        ).fetchone()


def complete(conn, job: dict, result: dict) -> None:
    """Verifies the lease. Call it in the transaction that writes the results:
    if the lease was lost it raises and those writes roll back."""
    conn.execute(
        "SELECT complete_background_job(%s, %s, %s)",
        (job["job_id"], job["lease_token"], Jsonb(result)),
    )


def fail(conn, job: dict, error: str, retryable: bool) -> str:
    return conn.execute(
        "SELECT fail_background_job(%s, %s, %s, %s)",
        (job["job_id"], job["lease_token"], error[:2000], retryable),
    ).fetchone()[0]


def cancel_queued(conn, job_type: str, reason: str) -> int:
    """Cancel the jobs of this type that no worker has started."""
    cancelled = 0
    for (job_id,) in conn.execute(
            "SELECT job_id FROM background_jobs WHERE job_type = %s AND status = 'queued' "
            "ORDER BY job_id", (job_type,)).fetchall():
        try:
            with conn.transaction():
                conn.execute("SELECT cancel_background_job(%s, %s)", (job_id, reason))
            cancelled += 1
        except psycopg.Error as exc:
            if exc.sqlstate not in ("MQ002", "MQ004"):  # a worker was faster
                raise
    return cancelled


def recover_expired(conn) -> list[tuple[int, str]]:
    return conn.execute("SELECT * FROM recover_expired_background_jobs()").fetchall()
