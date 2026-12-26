# Medical MCQ Validation and RAG Generation

A web app for medical multiple-choice tests. A local AI checks each question, people review the doubtful
ones, and new questions are generated from the checked ones.

![Python](https://img.shields.io/badge/Python-FastAPI-3776AB?logo=python&logoColor=white)
![React](https://img.shields.io/badge/React_19-Vite-149ECA?logo=react&logoColor=white)
![PostgreSQL](https://img.shields.io/badge/PostgreSQL-pgvector-4169E1?logo=postgresql&logoColor=white)
![Ollama](https://img.shields.io/badge/Ollama-local_AI-222222?logo=ollama&logoColor=white)
![Tests](https://img.shields.io/badge/automated_tests-302-2E7D32)

![Home page with the four steps and the state of the question bank](docs/images/home.png)

## Features

- **Blind AI validation.** The model answers a question without seeing the marked answer. The program then
  compares the two and flags disagreements.
- **Human review.** Corrections are suggested, approved and applied in separate steps. Every earlier version
  is kept.
- **RAG question generation.** Similar checked questions are found with vector search and given to the model
  as examples. Incomplete answers and near-copies are refused.
- **Practice tests.** Users get random checked questions. Answers stay on the server until they submit.
- **Roles.** Users take tests, reviewers check and generate questions, and admins also import data.
- **Free and private AI.** The models run on your own computer with Ollama.

| Taking a test | Reviewing an AI suggestion |
|---|---|
| ![A test question with four options](docs/images/test.png) | ![A suggested correction waiting for a decision](docs/images/review.png) |

## How it works

```mermaid
flowchart LR
    UI["Website<br/>React"] -->|REST API| API["Backend<br/>FastAPI"]
    API <--> DB[("PostgreSQL<br/>+ pgvector")]
    DB <-->|job queue| W["Background<br/>worker"]
    W --> AI["Ollama<br/>MedGemma, Nomic Embed"]
```

| Module | What happens |
|---|---|
| **1. Data ingestion and validation** | Questions are imported from MedMCQA. The AI checks them, and people decide on the flagged ones. |
| **2. RAG indexing** | Each checked question becomes a 768-number vector, stored in PostgreSQL. |
| **3. MCQ generation** | Up to five similar questions are retrieved, and the model writes a new one for review. |

Slow AI work runs asynchronously: the API stores a job in PostgreSQL and answers at once, and a separate
worker processes the queue. If a worker crashes, its check, import and indexing jobs are picked up again.

## Tech stack

| Part | Technology |
|---|---|
| Frontend | React 19, React Router, Vite |
| Backend | Python, FastAPI, Pydantic, psycopg 3 |
| Database | PostgreSQL with pgvector, with rules enforced by constraints and triggers |
| AI | Ollama with `medgemma:4b` and `nomic-embed-text`; Claude as an optional provider |
| Tests | pytest, Vitest, PGlite |

## Quick start

You need Python, Node.js, PostgreSQL 14+ with pgvector, and Ollama. Set up the database and the settings
file as described in the [setup guide](docs/setup.md). Then, on Windows:

```powershell
powershell -ExecutionPolicy Bypass -File scripts\start.ps1
```

Open http://127.0.0.1:8000 and sign in.

## Project structure

```text
backend/
  app/
    api/routes/      HTTP endpoints
    core/            sign-in, permissions, security, settings
    services/        business rules
    repositories/    database access
    integrations/    AI models
    workers/         background jobs
  scripts/           accounts, import, re-indexing, model evaluation
  tests/
frontend/
  src/features/      one folder per page
  src/components/    shared interface parts
  tests/
db/                  current schema and roles, earlier versions, tests
docs/                setup, test cases, database and design documents
scripts/             start, public link, backup
```

## Testing

| Part | Cases |
|---|---|
| Backend | 114 |
| Website | 35 |
| Database rules | 153 |

They cover the rules, permissions, failures and common attacks. See the [list of test cases](docs/test-cases.md)
and [how to run them](docs/setup.md#tests).

## Results and limits

- On a random sample of 50 questions, `medgemma:4b` chose the marked answer in 60% of cases. That is why
  its disagreements only flag a question and never change it.
- "AI-checked" means that the AI and the dataset agree. Both can be wrong. Only a person can mark a question
  as verified.
- Some source questions contain spelling damage from the dataset.
- The app is for learning and practice. It is not medical advice.

More in the [project status](docs/project-status.md).

## Documentation

Everything is listed in [docs/](docs/README.md).

## Acknowledgements

- Questions: [MedMCQA](https://medmcqa.github.io/) (Pal, Umapathi and Sankarasubbu, 2022). The dataset is
  not included in this repository.
- Developed with the help of AI coding assistants.
