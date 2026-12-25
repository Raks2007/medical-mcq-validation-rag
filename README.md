# medical-mcq-validation-rag
Medical MCQ validation and RAG-based question generation system.

## Running it

PostgreSQL 14+ with pgvector, set up once with `db/roles_v3.sql` and `db/schema_v3.sql`
(instructions are at the top of each file). Copy `backend/.env.example` to `backend/.env`.

```powershell
# API, from backend/
.venv\Scripts\python -m pip install -r requirements.txt
.venv\Scripts\python -m uvicorn app.main:app --reload

# Background worker, from backend/ in a second terminal
.venv\Scripts\python -m app.workers.validation_worker

# Frontend, from frontend/ in a third terminal
npm install
npm run dev
```

Open http://localhost:5173. API reference: http://127.0.0.1:8000/docs.

### AI provider

With `LLM_PROVIDER=mock` (the default) nothing is checked by AI: validation only records
"needs human review", and generation is unavailable.

**Free, local:** install [Ollama](https://ollama.com), run `ollama pull medgemma:4b` (3.3 GB), and
set `LLM_PROVIDER=ollama`. Question text stays on your computer. Small models make more medical
mistakes than large ones, so treat their verdicts as hints. If Ollama crashes with a
"CUDA error", also set `OLLAMA_CPU_ONLY=true`: slower, but it avoids the graphics card.

**Claude, billed per call:** set `LLM_PROVIDER=anthropic` and `ANTHROPIC_API_KEY` in
`backend/.env`. Question text is then sent to Anthropic.

Restart the API and the worker after changing the provider.

### Rules the code enforces

- The validating AI answers each question without seeing the marked answer or the explanation;
  code then compares the two.
- Only a human review makes a question verified. An AI "valid" verdict changes nothing; an AI
  "invalid" verdict can only flag a question that nobody has reviewed.
- Content changes only when a person approves a correction and then applies it. The previous
  version is kept in `question_revisions`.
- Generation uses only human-verified questions of the chosen topic, and stores its result as
  unverified. Generated questions are never sources.

### Tests

The tests write data, so they need their own database, named `*_test`, with the same roles and
schema. They refuse any other name.

```powershell
$env:TEST_DB_PORT = "5432"; $env:TEST_DB_PASSWORD = "..."   # see backend/tests/conftest.py
.venv\Scripts\python -m pytest
```

Progress and open decisions: [docs/STATUS.md](docs/STATUS.md).
