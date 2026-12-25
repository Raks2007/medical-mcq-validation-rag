import uuid

import pandas as pd
import pytest

from app.services import ingestion_service


@pytest.fixture
def dataset(monkeypatch, tmp_path):
    prefix = uuid.uuid4().hex

    def row(n, **changes):
        return {"id": f"{prefix}-{n}", "question": f"Q{n}?", "exp": None, "cop": 2,
                "opa": "a", "opb": "b", "opc": "c", "opd": "d", "subject_name": prefix,
                "topic_name": "T" if n % 2 else None, "choice_type": "single", **changes}

    path = tmp_path / "train.parquet"
    pd.DataFrame([row(0), row(1), row(2, opb=" "), row(3), row(4)]).to_parquet(path)
    monkeypatch.setattr(ingestion_service, "DATASET_PATH", path)
    return prefix


def test_ingestion_continues_and_never_overwrites(client, db, dataset, drain):
    def ingest(limit):
        response = client.post("/api/v1/ingestion", json={"limit": limit})
        assert response.status_code == 202
        again = client.post("/api/v1/ingestion", json={"limit": limit})
        assert again.json()["job_id"] == response.json()["job_id"]
        return [(r["imported"], r["skipped"], r["invalid"]) for r in drain()]

    assert ingest(2) == [(2, 0, 0)]
    db.execute("UPDATE questions SET difficulty = 'hard' WHERE external_id = %s", (f"{dataset}-0",))
    assert ingest(10) == [(2, 0, 1)]
    assert ingest(10) == [(0, 0, 1)]
    rows = db.execute(
        "SELECT q.question_text, t.name, q.difficulty, q.status, "
        "(SELECT string_agg(option_label, '') FROM question_options o "
        " WHERE o.question_id = q.question_id AND is_correct) FROM questions q "
        "LEFT JOIN topics t USING (topic_id) WHERE external_id LIKE %s ORDER BY external_id",
        (f"{dataset}-%",)).fetchall()
    assert rows == [("Q0?", None, "hard", "pending_validation", "C"),
                    ("Q1?", "T", None, "pending_validation", "C"),
                    ("Q3?", "T", None, "pending_validation", "C"),
                    ("Q4?", None, None, "pending_validation", "C")]


def test_missing_dataset(client, monkeypatch, tmp_path):
    monkeypatch.setattr(ingestion_service, "DATASET_PATH", tmp_path / "none")
    assert client.post("/api/v1/ingestion", json={}).status_code == 404


def test_built_frontend_is_served(anonymous, monkeypatch, tmp_path):
    from app import main
    (tmp_path / "assets").mkdir()
    (tmp_path / "index.html").write_text("site-marker")
    (tmp_path / "assets" / "a.js").write_text("1")
    monkeypatch.setattr(main, "FRONTEND_DIR", tmp_path)
    page = {"Accept": "text/html,*/*"}
    for path in ("/", "/questions", "/questions/5"):  # reload of a page, not an API call
        response = anonymous.get(path, headers=page)
        assert "site-marker" in response.text and response.headers["cache-control"] == "no-cache"
    assert anonymous.get("/assets/a.js").text == "1"
    assert "site-marker" not in anonymous.get("/docs", headers=page).text
    assert "site-marker" not in anonymous.get("/api/v1/nope", headers=page).text
    assert anonymous.get("/questions/5").status_code == 401  # original API path
    for path in ("/assets/../../secret.txt", "/assets/%2e%2e/%2e%2e/secret.txt", "/assets/none.js"):
        assert anonymous.get(path).status_code == 404
