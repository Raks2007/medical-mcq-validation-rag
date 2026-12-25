"""Measure how often the validating model picks the marked answer.

    python scripts/evaluate_validator.py --count 50

Reads a fixed random sample of dataset questions and writes nothing to the
database. Disagreement is not proof of an error on either side: the dataset
has wrong keys too.
"""

import argparse
import json
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from app.core.database import get_db_connection  # noqa: E402
from app.core.errors import AppError  # noqa: E402
from app.integrations.llm import get_llm  # noqa: E402
from app.integrations.llm_validator import validate_with_llm  # noqa: E402
from app.repositories import question_repository  # noqa: E402


def main() -> None:
    parser = argparse.ArgumentParser(description="Measure the validating model.")
    parser.add_argument("--count", type=int, default=50)
    parser.add_argument("--seed", default="1")
    parser.add_argument("--out", type=Path, help="write one JSON line per question here")
    args = parser.parse_args()
    llm = get_llm()
    if llm is None:
        raise SystemExit("Set LLM_PROVIDER to ollama or anthropic first.")

    with get_db_connection() as conn:
        ids = [row[0] for row in conn.execute(
            "SELECT question_id FROM questions WHERE source_type = 'medmcqa' "
            "AND external_id NOT LIKE 'DEV_TEST%%' "
            "ORDER BY md5(question_id::text || %s) LIMIT %s",
            (args.seed, args.count)).fetchall()]
        questions = [question_repository.get_question(conn, i) for i in ids]

    counts = {"valid": 0, "invalid": 0, "needs_review": 0, "error": 0}
    started = time.monotonic()
    out = args.out.open("w", encoding="utf-8") if args.out else None
    for question in questions:
        try:
            result = validate_with_llm(llm, question)
        except AppError as exc:
            result = {"validation_status": "error", "message": exc.message}
        counts[result["validation_status"]] += 1
        if out:
            out.write(json.dumps({"question_id": question["question_id"], **result},
                                 ensure_ascii=False) + "\n")
            out.flush()
    total, seconds = len(questions), time.monotonic() - started
    print(f"{llm.model_name}: {total} questions, {seconds / max(total, 1):.1f} s each")
    for name, label in (("valid", "same as marked answer"), ("invalid", "different answer"),
                        ("needs_review", "no usable answer"), ("error", "failed")):
        print(f"  {label:22} {counts[name]:4}  {counts[name] / max(total, 1):.0%}")


if __name__ == "__main__":
    main()
