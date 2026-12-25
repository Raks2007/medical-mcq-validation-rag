
import sys
from pathlib import Path

import pandas as pd

# Locate project and backend directories
PROJECT_ROOT = Path(__file__).resolve().parents[2]
BACKEND_ROOT = PROJECT_ROOT / "backend"

sys.path.insert(0, str(BACKEND_ROOT))

from app.core.database import get_db_connection


DATASET_PATH = PROJECT_ROOT / "data" / "medmcqa" / "train.parquet"
IMPORT_LIMIT = 5000

OPTION_LABELS = ["A", "B", "C", "D"]


def get_subject_id(cursor, subject_name, subject_cache):
    if subject_name in subject_cache:
        return subject_cache[subject_name]

    cursor.execute(
        """
        INSERT INTO subjects (name)
        VALUES (%s)
        ON CONFLICT (name) DO NOTHING
        """,
        (subject_name,),
    )

    cursor.execute(
        "SELECT subject_id FROM subjects WHERE name = %s",
        (subject_name,),
    )

    subject_id = cursor.fetchone()[0]
    subject_cache[subject_name] = subject_id

    return subject_id


def get_topic_id(cursor, subject_id, topic_name, topic_cache):
    if not topic_name:
        return None

    cache_key = (subject_id, topic_name)

    if cache_key in topic_cache:
        return topic_cache[cache_key]

    cursor.execute(
        """
        INSERT INTO topics (subject_id, name)
        VALUES (%s, %s)
        ON CONFLICT (subject_id, name) DO NOTHING
        """,
        (subject_id, topic_name),
    )

    cursor.execute(
        """
        SELECT topic_id
        FROM topics
        WHERE subject_id = %s AND name = %s
        """,
        (subject_id, topic_name),
    )

    topic_id = cursor.fetchone()[0]
    topic_cache[cache_key] = topic_id

    return topic_id


def clean_text(value):
    if pd.isna(value):
        return None

    value = str(value).strip()

    return value if value else None


def import_dataset():
    if not DATASET_PATH.exists():
        raise FileNotFoundError(
            f"Dataset not found: {DATASET_PATH}"
        )

    print("Reading MedMCQA dataset...")

    dataframe = pd.read_parquet(DATASET_PATH).head(IMPORT_LIMIT)

    print(f"Records selected: {len(dataframe)}")

    imported = 0
    skipped = 0
    invalid = 0

    subject_cache = {}
    topic_cache = {}

    with get_db_connection() as conn:

        with conn.cursor() as cursor:

            for index, row in dataframe.iterrows():

                external_id = clean_text(row["id"])
                question_text = clean_text(row["question"])
                subject_name = clean_text(row["subject_name"])
                explanation = clean_text(row["exp"])

                choice_type = clean_text(row["choice_type"])

                option_texts = [
                    clean_text(row["opa"]),
                    clean_text(row["opb"]),
                    clean_text(row["opc"]),
                    clean_text(row["opd"]),
                ]

                # Validate essential fields
                if (
                    not external_id
                    or not question_text
                    or not subject_name
                    or choice_type not in ("single", "multi")
                    or any(option is None for option in option_texts)
                ):
                    invalid += 1
                    continue

                try:
                    correct_index = int(row["cop"])
                except (ValueError, TypeError):
                    invalid += 1
                    continue

                if correct_index not in range(4):
                    invalid += 1
                    continue

                # Resolve subject and topic
                subject_id = get_subject_id(
                    cursor,
                    subject_name,
                    subject_cache,
                )

                topic_name = clean_text(row["topic_name"])

                topic_id = get_topic_id(
                    cursor,
                    subject_id,
                    topic_name,
                    topic_cache,
                )

                # Insert question, skipping existing MedMCQA IDs
                cursor.execute(
                    """
                    INSERT INTO questions (
                        source_type,
                        external_id,
                        dataset_split,
                        question_text,
                        explanation,
                        choice_type,
                        subject_id,
                        topic_id,
                        difficulty,
                        status
                    )
                    VALUES (
                        'medmcqa',
                        %s,
                        'train',
                        %s,
                        %s,
                        %s,
                        %s,
                        %s,
                        NULL,
                        'pending_validation'
                    )
                    ON CONFLICT (source_type, external_id)
                    WHERE external_id IS NOT NULL
                    DO NOTHING
                    RETURNING question_id
                    """,
                    (
                        external_id,
                        question_text,
                        explanation,
                        choice_type,
                        subject_id,
                        topic_id,
                    ),
                )

                result = cursor.fetchone()

                if result is None:
                    skipped += 1
                    continue

                question_id = result[0]

                # Insert all four options
                options = [
                    (
                        question_id,
                        OPTION_LABELS[i],
                        option_texts[i],
                        i == correct_index,
                    )
                    for i in range(4)
                ]

                cursor.executemany(
                    """
                    INSERT INTO question_options (
                        question_id,
                        option_label,
                        option_text,
                        is_correct
                    )
                    VALUES (%s, %s, %s, %s)
                    """,
                    options,
                )

                imported += 1

                if imported % 500 == 0:
                    print(f"Imported {imported} questions...")

            # Commit the complete import transaction
            conn.commit()

    print("\n========== IMPORT SUMMARY ==========")
    print(f"Selected:  {len(dataframe)}")
    print(f"Imported:  {imported}")
    print(f"Skipped:   {skipped}")
    print(f"Invalid:   {invalid}")
    print("====================================")
    print("Import completed.")


if __name__ == "__main__":
    try:
        import_dataset()

    except Exception as error:
        print("\nIMPORT FAILED:")
        print(repr(error))
        raise
