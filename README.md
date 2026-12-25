# medical-mcq-validation-rag
Medical MCQ validation and RAG-based question generation system.

## Setup (once)

PostgreSQL 14+ with pgvector, set up with `db/roles_v3.sql` and `db/schema_v3.sql`
(instructions are at the top of each file). Copy `backend/.env.example` to `backend/.env` and
fill it in. Then, from `backend/`:

```powershell
python -m venv .venv
.venv\Scripts\python -m pip install -r requirements.txt
.venv\Scripts\python scripts\manage_users.py add "Your Name" --role admin   # asks for a password
```

## Running it

```powershell
powershell -ExecutionPolicy Bypass -File scripts\start.ps1            # add -Rebuild after frontend changes
```

This starts the API, the worker and the website at http://127.0.0.1:8000. For frontend
development, run `npm run dev` in `frontend/` as well and open http://localhost:5173.
API reference: http://127.0.0.1:8000/docs.

### Accounts

| Role | Can do |
|---|---|
| `user` | read, generate |
| `reviewer` | also validate, review, propose and approve corrections, create questions |
| `admin` | also import data and run the worker from the API |

This is the proposal of the user control specification and still needs confirmation (AR-01,
AR-02). It is defined in one place, `PERMISSIONS` in `backend/app/core/auth.py`. Accounts live in
`backend/users.json` (not in git) and are managed with `scripts/manage_users.py`. Sessions last 8
hours. The app listens on this computer only. To offer it to others, put it behind an HTTPS
reverse proxy: passwords must not travel over plain HTTP.

### Backup

`powershell -ExecutionPolicy Bypass -File scripts\backup.ps1` saves the database to `backups/`.
The restore commands are at the top of that file. Back up `backend/users.json` separately.

### AI provider

With `LLM_PROVIDER=mock` (the default) nothing is checked by AI: validation only records
"needs human review", and generation is unavailable.

**Free, local:** install [Ollama](https://ollama.com), run `ollama pull medgemma:4b` (3.3 GB), and
set `LLM_PROVIDER=ollama`. Question text stays on your computer. Small models make more medical
mistakes than large ones, so treat their verdicts as hints. If Ollama crashes with a
"CUDA error", also set `OLLAMA_CPU_ONLY=true`: slower, but it avoids the graphics card.

**Claude, billed per call:** set `LLM_PROVIDER=anthropic` and `ANTHROPIC_API_KEY` in
`backend/.env`. Question text is then sent to Anthropic.

Restart the API and the worker after changing the provider. To see how often a model picks the
marked answer, run `scripts/evaluate_validator.py --count 50` in `backend/`; it changes no data.

### Search

`EMBEDDING_PROVIDER=ollama` (run `ollama pull nomic-embed-text`, 274 MB) finds related questions by
meaning. `lexical`, the default, only matches shared words. After switching, run
`scripts/reindex.py` in `backend/`.

### Importing questions

`POST /api/v1/ingestion` (admin) imports the next questions of `data/medmcqa/train.parquet` in the
background. Stored questions are never changed.

### Rules the code enforces

- The validating AI answers each question without seeing the marked answer or the explanation;
  code then compares the two.
- Only a human review makes a question verified. An AI "valid" verdict changes nothing; an AI
  "invalid" verdict can only flag a question that nobody has reviewed.
- Content changes only when a person approves a correction and then applies it. The previous
  version is kept in `question_revisions`.
- Generation uses only human-verified questions of the chosen topic, or of the whole subject, and stores its result as
  unverified. Generated questions are never sources.

### Tests

The tests write data, so they need their own database, named `*_test`, with the same roles and
schema. They refuse any other name.

```powershell
$env:TEST_DB_PORT = "5432"; $env:TEST_DB_PASSWORD = "..."   # see backend/tests/conftest.py
.venv\Scripts\python -m pytest
```

Progress and open decisions: [docs/STATUS.md](docs/STATUS.md).
