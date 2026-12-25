"""Import questions from the MedMCQA training file. Existing questions are
never changed: a dataset id that is already stored is skipped."""

from pathlib import Path

import pandas as pd
from psycopg.types.json import Jsonb

from app.core.database import get_db_connection
from app.core.errors import NotFoundError
from app.repositories import job_repository

INGEST_JOB = "ingest_dataset"
DATASET_PATH = Path(__file__).resolve().parents[3] / "data" / "medmcqa" / "train.parquet"
LABELS = "ABCD"
_COLUMNS = ["id", "question", "exp", "cop", "opa", "opb", "opc", "opd",
            "subject_name", "topic_name", "choice_type"]


def _clean(value) -> str | None:
    if pd.isna(value):
        return None
    return str(value).strip() or None


def _parse(row: dict) -> dict | None:
    """The question to store, or None if the row is incomplete."""
    item = {
        "external_id": _clean(row["id"]), "text": _clean(row["question"]),
        "explanation": _clean(row["exp"]), "subject": _clean(row["subject_name"]),
        "topic": _clean(row["topic_name"]), "choice_type": _clean(row["choice_type"]),
        "options": [_clean(row[c]) for c in ("opa", "opb", "opc", "opd")],
    }
    try:
        item["correct"] = int(row["cop"])
    except (ValueError, TypeError):
        return None
    if (not all((item["external_id"], item["text"], item["subject"], *item["options"]))
            or item["choice_type"] not in ("single", "multi") or item["correct"] not in range(4)):
        return None
    return item


def _get_or_create(conn, table: str, id_column: str, columns: dict, cache: dict) -> int:
    key = (table, *columns.values())
    if key not in cache:
        names = ", ".join(columns)
        marks = ", ".join(["%s"] * len(columns))
        values = tuple(columns.values())
        conn.execute(f"INSERT INTO {table} ({names}) VALUES ({marks}) ON CONFLICT DO NOTHING",
                     values)
        where = " AND ".join(f"{c} = %s" for c in columns)
        cache[key] = conn.execute(f"SELECT {id_column} FROM {table} WHERE {where}",
                                  values).fetchone()[0]
    return cache[key]


def import_rows(conn, rows) -> dict:
    """Store the rows in the caller's transaction."""
    counts = {"imported": 0, "skipped": 0, "invalid": 0}
    cache: dict = {}
    for row in rows:
        item = _parse(row)
        if item is None:
            counts["invalid"] += 1
            continue
        subject_id = _get_or_create(conn, "subjects", "subject_id",
                                    {"name": item["subject"]}, cache)
        topic_id = item["topic"] and _get_or_create(
            conn, "topics", "topic_id", {"subject_id": subject_id, "name": item["topic"]}, cache)
        stored = conn.execute(
            """
            INSERT INTO questions (source_type, external_id, dataset_split, question_text,
                                   explanation, choice_type, subject_id, topic_id, status)
            VALUES ('medmcqa', %s, 'train', %s, %s, %s, %s, %s, 'pending_validation')
            ON CONFLICT (source_type, external_id) WHERE external_id IS NOT NULL DO NOTHING
            RETURNING question_id
            """,
            (item["external_id"], item["text"], item["explanation"], item["choice_type"],
             subject_id, topic_id)).fetchone()
        if stored is None:
            counts["skipped"] += 1
            continue
        with conn.cursor() as cursor:
            cursor.executemany(
                "INSERT INTO question_options (question_id, option_label, option_text, is_correct) "
                "VALUES (%s, %s, %s, %s)",
                [(stored[0], label, text, n == item["correct"])
                 for n, (label, text) in enumerate(zip(LABELS, item["options"]))])
        counts["imported"] += 1
    return counts


def read_dataset() -> pd.DataFrame:
    if not DATASET_PATH.exists():
        raise NotFoundError("The dataset file data/medmcqa/train.parquet is missing.")
    return pd.read_parquet(DATASET_PATH, columns=_COLUMNS)


def enqueue_ingestion(limit: int) -> int:
    """Queue one import. While one is open, return that one."""
    if not DATASET_PATH.exists():
        raise NotFoundError("The dataset file data/medmcqa/train.parquet is missing.")
    with get_db_connection() as conn:
        conn.execute("SELECT pg_advisory_xact_lock(hashtext('ingest_dataset'))")
        row = conn.execute("SELECT job_id FROM background_jobs WHERE job_type = %s "
                           "AND status IN ('queued', 'running')", (INGEST_JOB,)).fetchone()
        return row[0] if row else conn.execute(
            "INSERT INTO background_jobs (job_type, payload) VALUES (%s, %s) RETURNING job_id",
            (INGEST_JOB, Jsonb({"limit": limit}))).fetchone()[0]


def process_ingestion_job(job: dict) -> dict:
    """Import the next rows of the file that are not stored yet."""
    dataset = read_dataset()
    with get_db_connection() as conn:
        known = {row[0] for row in conn.execute(
            "SELECT external_id FROM questions WHERE source_type = 'medmcqa'").fetchall()}
        rows = dataset[~dataset["id"].isin(known)].head(job["payload"]["limit"])
        summary = import_rows(conn, rows.to_dict("records"))
        job_repository.complete(conn, job, summary)
    return summary
