"""Background worker for validation, generation, indexing and import jobs.

    python -m app.workers.validation_worker            # run until Ctrl+C
    python -m app.workers.validation_worker --drain    # stop when the queue is empty

Several workers can run at once; the database hands each job to one of them.
"""

import argparse
import logging
import os
import socket
import time

import psycopg

from app.core.database import get_db_connection
from app.core.errors import DependencyUnavailableError, NotFoundError
from app.integrations.embeddings import get_embedder
from app.integrations.llm import LLMClient, get_llm
from app.repositories import job_repository
from app.services.generation_service import GENERATE_JOB, process_generation_job
from app.services.indexing_service import EMBED_JOB, process_embedding_job
from app.services.ingestion_service import INGEST_JOB, process_ingestion_job
from app.services.validation_service import VALIDATE_JOB, process_validation_job

logger = logging.getLogger("worker")

WORKER_ID = f"validation-worker-{socket.gethostname()}-{os.getpid()}"
LEASE = "00:10:00"  # longer than the slowest model call (AnthropicLLM, OllamaLLM)
POLL_SECONDS = 3


def _process(job: dict, llm: LLMClient | None) -> dict:
    if job["job_type"] == VALIDATE_JOB:
        return process_validation_job(job, llm)
    if job["job_type"] == INGEST_JOB:
        return process_ingestion_job(job)
    if job["job_type"] == GENERATE_JOB:
        return process_generation_job(job, llm, get_embedder())
    return process_embedding_job(job, get_embedder())


def run_one_validation_job() -> dict:
    """Claim and process one job. Raises if processing failed."""
    llm = get_llm()  # a missing key fails here, before a job loses an attempt
    with get_db_connection() as conn:
        job_repository.recover_expired(conn)
    with get_db_connection() as conn:
        job = job_repository.claim(
            conn, WORKER_ID, LEASE, [GENERATE_JOB, VALIDATE_JOB, EMBED_JOB, INGEST_JOB])
    if job is None:
        return {"status": "idle", "message": "No queued jobs"}

    try:
        summary = _process(job, llm)
    except Exception as exc:
        _record_failure(job, exc)
        raise
    return {"status": "completed", "job_id": job["job_id"], "job_type": job["job_type"], **summary}


def _record_failure(job: dict, exc: Exception) -> None:
    try:
        with get_db_connection() as conn:
            status = job_repository.fail(
                conn, job, str(exc), retryable=not isinstance(exc, NotFoundError))
        logger.warning("job %s failed, now %s: %s", job["job_id"], status, exc)
    except psycopg.Error as fail_exc:
        # Lease lost or database down. The lease expires and the job is
        # recovered, so keep the original error as the one reported.
        logger.error("job %s: could not record failure: %s", job["job_id"], fail_exc)


def run_worker(drain: bool = False) -> None:
    llm = get_llm()
    logger.info("%s started, AI provider: %s", WORKER_ID, llm.model_name if llm else "none (mock)")
    while True:
        try:
            result = run_one_validation_job()
        except (psycopg.OperationalError, DependencyUnavailableError) as exc:
            logger.error("database or AI provider unavailable: %s", exc)
            if drain:
                raise
            time.sleep(POLL_SECONDS)
            continue
        except Exception as exc:
            logger.error("job failed: %s", exc)
            continue
        if result["status"] == "completed":
            logger.info("%s", result)
        elif drain:
            return
        else:
            time.sleep(POLL_SECONDS)


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(name)s %(levelname)s %(message)s")
    logging.getLogger("httpx").setLevel(logging.WARNING)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--drain", action="store_true", help="stop when no job is ready")
    try:
        run_worker(parser.parse_args().drain)
    except KeyboardInterrupt:
        logger.info("stopped")
    except DependencyUnavailableError as exc:
        raise SystemExit(f"Worker not started: {exc}") from exc
