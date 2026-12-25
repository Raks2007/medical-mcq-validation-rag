"""Queue every human-verified question for indexing with the current embedder.
Run it after changing EMBEDDING_PROVIDER, then run the worker. Questions that
are already indexed are skipped by the worker."""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from app.core.database import get_db_connection  # noqa: E402
from app.repositories import job_repository  # noqa: E402
from app.repositories.catalog_repository import VERIFIED_STATUSES  # noqa: E402
from app.services.indexing_service import EMBED_JOB  # noqa: E402

if __name__ == "__main__":
    with get_db_connection() as conn:
        ids = [row[0] for row in conn.execute(
            "SELECT question_id FROM questions WHERE status = ANY(%s) "
            "AND source_type <> 'generated' ORDER BY question_id",
            (VERIFIED_STATUSES,)).fetchall()]
        for question_id in ids:
            job_repository.enqueue(conn, EMBED_JOB, question_id)
    print(f"Queued {len(ids)} verified questions.")
