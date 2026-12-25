"""Import the first IMPORT_LIMIT questions of the MedMCQA training file.
Questions that are already stored are skipped."""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from app.core.database import get_db_connection  # noqa: E402
from app.services.ingestion_service import import_rows, read_dataset  # noqa: E402

IMPORT_LIMIT = 5000


def import_dataset():
    print("Reading MedMCQA dataset...")
    rows = read_dataset().head(IMPORT_LIMIT).to_dict("records")
    with get_db_connection() as conn:  # one transaction
        counts = import_rows(conn, rows)
    print(f"Selected {len(rows)}: " + ", ".join(f"{n} {name}" for name, n in counts.items()))


if __name__ == "__main__":
    import_dataset()
