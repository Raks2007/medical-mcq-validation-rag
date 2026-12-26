# Database Schema V1: Medical MCQ Validation and RAG Generation System

Executable SQL: [`db/archive/schema_v1.sql`](../../db/archive/schema_v1.sql)
Target: PostgreSQL 14+ with pgvector 0.5+ (HNSW). Tested on PostgreSQL 17.5 with pgvector (PGlite).

```powershell
psql -v ON_ERROR_STOP=1 -1 -d mcq -f db/archive/schema_v1.sql
```

> **Provenance.** This schema was written from Prompt 02 in the
> [prompt playbook](../design/prompt-playbook.md) and the V1 requirements brief. It is the
> baseline that the V2 hardening work (hash integrity, embedding concurrency, audit
> immutability, job leasing) will build on.

---

## 1. Architecture overview

The schema has 10 tables in four groups:

| Group | Tables | Purpose |
|---|---|---|
| Reference data | `subjects`, `topics` | Normalised MedMCQA subject/topic metadata for RAG filtering |
| Question content | `questions`, `question_options` | Every MCQ (ingested or generated) and its four options |
| Quality | `validation_results`, `question_revisions` | LLM validation verdicts, suggested corrections, change history |
| RAG | `question_embeddings`, `generation_requests`, `generated_question_references` | Vector search, generation runs, provenance |
| Processing | `background_jobs` | PostgreSQL-backed work queue for the FastAPI workers |

```mermaid
erDiagram
    subjects ||--o{ topics : has
    subjects ||--o{ questions : classifies
    topics ||--o{ questions : classifies
    generation_requests ||--o{ questions : produced
    questions ||--|{ question_options : "has 4"
    questions ||--o{ validation_results : "validated by"
    questions ||--o{ question_revisions : "history"
    validation_results |o--o{ question_revisions : "prompted"
    questions ||--o{ question_embeddings : "embedded as"
    questions ||--o{ generated_question_references : "generated_question_id"
    questions ||--o{ generated_question_references : "source_question_id"
    questions |o--o{ background_jobs : "subject of"
    generation_requests |o--o{ background_jobs : "subject of"
```

Main data flows:

1. **Ingestion.** An `ingest_dataset` job reads MedMCQA rows. Each row (`id`, `question`,
   `opa`–`opd`, `cop`, `choice_type`, `exp`, `subject_name`, `topic_name`) becomes one
   `questions` row and four `question_options` rows, written in one transaction.
2. **Validation.** A `validate_question` job calls the LLM and writes a `validation_results` row.
   An approved correction updates the question and writes a `question_revisions` row.
3. **Embedding.** An `embed_question` job writes `question_embeddings` together with the
   `content_hash` the vector was computed from.
4. **Generation.** A `generate_questions` job runs a `generation_requests` row. It retrieves
   similar questions by vector search, generates new `questions` (`source_type = 'generated'`)
   and records each retrieved source in `generated_question_references`.

## 2. Table definitions

All primary keys are `BIGINT GENERATED ALWAYS AS IDENTITY`. All timestamps are `TIMESTAMPTZ`.
Enumerations are `TEXT` with `CHECK` constraints rather than PostgreSQL `ENUM` types, because
adding a value to a `CHECK` is a simple migration.

### 2.1 `subjects`
| Column | Type | Notes |
|---|---|---|
| subject_id | BIGINT PK | |
| name | TEXT NOT NULL UNIQUE | MedMCQA `subject_name`; not blank |
| created_at | TIMESTAMPTZ | |

### 2.2 `topics`
| Column | Type | Notes |
|---|---|---|
| topic_id | BIGINT PK | |
| subject_id | BIGINT NOT NULL FK → subjects | `ON DELETE RESTRICT` |
| name | TEXT NOT NULL | unique per subject |
| created_at | TIMESTAMPTZ | |

`UNIQUE (topic_id, subject_id)` exists only as the target of composite FKs (see §4).

### 2.3 `generation_requests`
| Column | Type | Notes |
|---|---|---|
| generation_request_id | BIGINT PK | |
| subject_id, topic_id | BIGINT | optional scope; topic must belong to subject |
| difficulty | TEXT | `easy` / `medium` / `hard` |
| requested_count | INTEGER | 1–100 |
| query_text | TEXT | optional free-text retrieval query |
| model_name | TEXT NOT NULL | generation LLM |
| embedding_model_name | TEXT NOT NULL | which embedding set to search |
| retrieval_params | JSONB | e.g. `{"top_k": 5}` |
| status | TEXT | `pending` / `running` / `completed` / `failed` / `cancelled` |
| error_message, requested_by | TEXT | |
| created_at, updated_at, completed_at | TIMESTAMPTZ | `completed_at` set iff terminal status |

### 2.4 `questions`
| Column | Type | Notes |
|---|---|---|
| question_id | BIGINT PK | |
| source_type | TEXT | `medmcqa` / `generated` / `manual` |
| external_id | TEXT | MedMCQA `id`; required for `medmcqa` |
| dataset_split | TEXT | `train` / `validation` / `test` |
| generation_request_id | BIGINT FK → generation_requests | only for `generated`; `ON DELETE SET NULL` |
| question_text | TEXT NOT NULL | stem; not blank |
| explanation | TEXT | MedMCQA `exp` |
| choice_type | TEXT | `single` / `multi` |
| subject_id | BIGINT NOT NULL FK → subjects | |
| topic_id | BIGINT | composite FK with subject_id |
| difficulty | TEXT | `easy` / `medium` / `hard`, nullable (MedMCQA has none) |
| status | TEXT | `pending_validation` / `validated` / `flagged` / `corrected` / `rejected` |
| content_hash | CHAR(64) | SHA-256 hex of normalised content, set by the application |
| created_at, updated_at | TIMESTAMPTZ | `updated_at` maintained by trigger |

### 2.5 `question_options`
| Column | Type | Notes |
|---|---|---|
| option_id | BIGINT PK | |
| question_id | BIGINT FK → questions | `ON DELETE CASCADE` |
| option_label | CHAR(1) | `A`–`D`; unique per question |
| option_text | TEXT NOT NULL | not blank |
| is_correct | BOOLEAN | MedMCQA `cop` (0–3) maps to A–D |
| created_at, updated_at | TIMESTAMPTZ | |

### 2.6 `validation_results`
| Column | Type | Notes |
|---|---|---|
| validation_id | BIGINT PK | |
| question_id | BIGINT FK → questions | `ON DELETE CASCADE` |
| model_name, prompt_version | TEXT NOT NULL | reproducibility of the verdict |
| validation_status | TEXT | `valid` / `invalid` / `needs_review` / `error` |
| is_answer_correct | BOOLEAN | LLM's view of the stored key |
| suggested_correct_option | CHAR(1) | `A`–`D` |
| confidence | NUMERIC(4,3) | 0–1 |
| suggested_corrections | JSONB | proposed edits to stem / explanation / options |
| validation_details | JSONB | raw output, reasoning, tokens, latency |
| correction_status | TEXT | `none` / `pending` / `approved` / `rejected` / `applied` |
| reviewed_by, reviewed_at | TEXT, TIMESTAMPTZ | `reviewed_at` set iff a decision has been made |
| created_at | TIMESTAMPTZ | |

### 2.7 `question_revisions`
| Column | Type | Notes |
|---|---|---|
| revision_id | BIGINT PK | |
| question_id | BIGINT FK → questions | `ON DELETE CASCADE` |
| revision_number | INTEGER | ≥ 1, unique per question |
| validation_id | BIGINT FK → validation_results | correction source; `ON DELETE SET NULL` |
| previous_question_text, previous_explanation | TEXT | state before the change |
| previous_options | JSONB | `[{"label","text","is_correct"}, …]` |
| previous_content_hash | CHAR(64) | |
| change_reason, changed_by | TEXT NOT NULL | |
| created_at | TIMESTAMPTZ | |

### 2.8 `question_embeddings`
| Column | Type | Notes |
|---|---|---|
| embedding_id | BIGINT PK | |
| question_id | BIGINT FK → questions | `ON DELETE CASCADE` |
| model_name | TEXT NOT NULL | embedding model |
| content_type | TEXT | `question` / `question_with_options` / `explanation` |
| embedding | vector(768) | dimension is an assumption, see §7 |
| content_hash | CHAR(64) | question hash the vector was computed from |
| created_at | TIMESTAMPTZ | |

`UNIQUE (question_id, model_name, content_type)`: one vector per question per model and content type.

### 2.9 `generated_question_references`
| Column | Type | Notes |
|---|---|---|
| reference_id | BIGINT PK | |
| generated_question_id | BIGINT FK → questions | `ON DELETE CASCADE` |
| source_question_id | BIGINT FK → questions | `ON DELETE CASCADE` |
| similarity_score | REAL | retrieval score |
| retrieval_rank | INTEGER | ≥ 1 |
| created_at | TIMESTAMPTZ | |

### 2.10 `background_jobs`
| Column | Type | Notes |
|---|---|---|
| job_id | BIGINT PK | |
| job_type | TEXT | `ingest_dataset` / `validate_question` / `embed_question` / `generate_questions` |
| status | TEXT | `queued` / `running` / `succeeded` / `failed` / `cancelled` |
| priority | SMALLINT | higher runs first |
| payload, result | JSONB | job input / output |
| question_id, generation_request_id | BIGINT FK | optional subject of the job; `ON DELETE SET NULL` |
| attempts, max_attempts | INTEGER | `0 ≤ attempts ≤ max_attempts` |
| last_error | TEXT | |
| run_after | TIMESTAMPTZ | delayed start / retry backoff |
| locked_by, locked_at | TEXT, TIMESTAMPTZ | set iff `status = 'running'` |
| created_at, updated_at, finished_at | TIMESTAMPTZ | `finished_at` set iff terminal status |

## 3. Relationships

| From | To | Cardinality | On delete |
|---|---|---|---|
| topics.subject_id | subjects | many → 1 | RESTRICT |
| questions.subject_id | subjects | many → 1 | RESTRICT |
| questions.(topic_id, subject_id) | topics.(topic_id, subject_id) | many → 0..1 | RESTRICT |
| questions.generation_request_id | generation_requests | many → 0..1 | SET NULL |
| generation_requests.subject_id / (topic_id, subject_id) | subjects / topics | many → 0..1 | RESTRICT |
| question_options.question_id | questions | 4 → 1 | CASCADE |
| validation_results.question_id | questions | many → 1 | CASCADE |
| question_revisions.question_id | questions | many → 1 | CASCADE |
| question_revisions.validation_id | validation_results | many → 0..1 | SET NULL |
| question_embeddings.question_id | questions | many → 1 | CASCADE |
| generated_question_references.generated_question_id | questions | many → 1 | CASCADE |
| generated_question_references.source_question_id | questions | many → 1 | CASCADE |
| background_jobs.question_id / generation_request_id | questions / generation_requests | many → 0..1 | SET NULL |

`generated_question_references` is a self-referencing many-to-many between `questions`: a
generated question has many sources, and a source can inform many generated questions.

## 4. Keys and constraints

**Data validity**
- `CHECK` constraints on every enumerated column, on blank text (`btrim(x) <> ''`), on
  `confidence` (0–1), `requested_count` (1–100), `retrieval_rank` (≥ 1), `revision_number` (≥ 1)
  and the hash format (`^[0-9a-f]{64}$`).
- `questions_external_id_check`: a MedMCQA row must carry its dataset id.
- `questions_generation_request_check`: only generated questions may point at a generation request.

**Cross-table consistency**
- `questions_topic_fk` / `generation_requests_topic_fk`: composite FK `(topic_id, subject_id)`
  so that a question cannot be filed under Anatomy with a Pharmacology topic. When `topic_id`
  is NULL the FK is not checked (MATCH SIMPLE), so the topic stays optional.

**Option-set integrity (deferred constraint triggers)**
`check_question_option_set()` is called by two `DEFERRABLE INITIALLY DEFERRED` constraint
triggers, one on `question_options` and one on `questions` (insert / `choice_type` change). At
COMMIT it enforces:
- exactly four options;
- at least one correct option;
- exactly one correct option for `choice_type = 'single'`.

It is deferred because a question and its options are inserted in separate statements. The
check must run after all of them, not after each one. The trigger on `questions` means a
question with no options at all cannot be committed.

**State-machine consistency**
- `background_jobs_lock_check`: `running` ⇔ `locked_by` and `locked_at` are set.
- `background_jobs_finished_check`, `generation_requests_completed_at_check`: terminal status ⇔ finish timestamp set.
- `validation_results_correction_present_check`: a correction cannot be `pending` / `approved` / `applied` unless something was suggested.
- `validation_results_review_check`: `reviewed_at` is set iff a review decision exists.

**Uniqueness**
- `questions_source_external_id_key` (partial): each MedMCQA id is ingested once, so re-running ingestion is idempotent with `ON CONFLICT DO NOTHING`.
- `question_options_question_label_key`, `question_revisions_question_number_key`, `topics_subject_name_key`, `subjects_name_key`.
- `question_embeddings_question_model_type_key`: one vector per question / model / content type.
- `generated_question_references_pair_key` and the `_not_self` check: no duplicate or self references.

**Triggers**
- `set_updated_at()`: on `questions`, `question_options`, `generation_requests` and `background_jobs`.

## 5. Indexes

| Index | Type | Serves |
|---|---|---|
| `question_embeddings_hnsw_cosine_idx` | HNSW, `vector_cosine_ops`, m=16, ef_construction=64 | k-NN retrieval for RAG and similarity search |
| `question_embeddings_model_type_idx` | B-tree | restricting search to one model / content type |
| `questions_subject_topic_idx` | B-tree | RAG metadata filtering, browsing by subject/topic |
| `questions_difficulty_idx` | partial B-tree | difficulty filter |
| `questions_status_idx` | B-tree | validation work lists |
| `questions_source_external_id_key` | partial unique | idempotent ingestion |
| `questions_generation_request_idx` | partial B-tree | questions produced by a run |
| `validation_results_question_created_idx` | B-tree `(question_id, created_at DESC)` | latest validation per question |
| `validation_results_pending_review_idx` | partial B-tree | reviewer queue |
| `question_revisions_validation_idx` | partial B-tree | revisions caused by a validation |
| `generated_question_references_source_idx` | B-tree | "which generated questions used this source?" |
| `background_jobs_claim_idx` | partial B-tree `(priority DESC, run_after, job_id) WHERE status='queued'` | job claiming |
| `background_jobs_running_idx` | partial B-tree | finding stuck jobs |
| `background_jobs_question_idx`, `background_jobs_generation_request_idx` | partial B-tree | jobs for an entity |

Cosine distance is used because sentence-embedding models are normally compared by cosine.
HNSW is used instead of IVFFlat because it needs no training step, so it can be built on an
empty table and keeps its recall as rows are added.

### Reference queries

Semantic retrieval with metadata filters (RAG context):

```sql
-- pgvector 0.8+: keep scanning the HNSW graph until LIMIT rows pass the filters
SET hnsw.iterative_scan = relaxed_order;
SET hnsw.ef_search = 100;

SELECT q.question_id, q.question_text, e.embedding <=> $1 AS distance
FROM question_embeddings e
JOIN questions q USING (question_id)
WHERE e.model_name   = $2
  AND e.content_type = 'question_with_options'
  AND q.subject_id   = $3
  AND q.status IN ('validated', 'corrected')
  AND e.content_hash = q.content_hash          -- skip stale vectors
ORDER BY e.embedding <=> $1
LIMIT 5;
```

Claiming a job (each worker runs this in its own transaction):

```sql
UPDATE background_jobs j
SET status = 'running', locked_by = $1, locked_at = now(), attempts = j.attempts + 1
WHERE j.job_id = (
    SELECT job_id FROM background_jobs
    WHERE status = 'queued' AND run_after <= now()
    ORDER BY priority DESC, run_after, job_id
    FOR UPDATE SKIP LOCKED
    LIMIT 1)
RETURNING j.*;
```

Ingesting one MedMCQA row:

```sql
BEGIN;
INSERT INTO questions (source_type, external_id, dataset_split, question_text, explanation,
                       choice_type, subject_id, topic_id, content_hash)
VALUES ('medmcqa', $1, $2, $3, $4, $5, $6, $7, $8)
ON CONFLICT (source_type, external_id) WHERE external_id IS NOT NULL DO NOTHING
RETURNING question_id;
-- then, if a row was returned, four INSERTs into question_options (is_correct from cop)
COMMIT;   -- option-set triggers run here
```

## 6. Design decisions

1. **Options in a child table, not `opa`–`opd` columns.** This allows per-option correctness,
   per-option corrections and `multi` choice questions without changing the schema. The cost
   (always exactly four options) is paid by a deferred trigger.
2. **One `questions` table for ingested and generated MCQs.** Generated questions go through
   the same validation, embedding and retrieval pipeline, and `generated_question_references`
   can point at either kind. `source_type` tells them apart.
3. **Subjects and topics normalised.** MedMCQA repeats about 21 subject names over roughly
   194k rows. FKs make RAG filters exact and stop variant spellings.
4. **Validation results are append-only by convention.** Each LLM run is a new row, so a
   question's validation history is visible. The current verdict is the latest row.
5. **`content_hash` on questions and embeddings.** This lets the system find vectors computed
   from an older version of a question (`e.content_hash <> q.content_hash`) without comparing
   text.
6. **Job queue in PostgreSQL.** `FOR UPDATE SKIP LOCKED` gives safe concurrent claiming
   without adding Redis or RabbitMQ. Jobs can also be written in the same transaction as the
   data change that causes them (for example "question corrected → enqueue re-embed").
7. **`TEXT` + `CHECK` instead of `ENUM`.** These are easier to extend and work cleanly with
   SQLAlchemy / Pydantic string enums.
8. **Delete policies.** Reference data is `RESTRICT`. Children that have no meaning without
   their question are `CASCADE`. Optional links are `SET NULL`.

## 7. Assumptions and limitations

**Assumptions**
- The embedding dimension is 768. If the chosen model differs (for example 1024 or 1536),
  change `vector(768)` before first deployment, because changing it later means re-embedding.
  HNSW supports up to 2,000 dimensions for `vector`.
- Every question has exactly four options (true for MedMCQA). Generated questions must also
  follow this.
- MedMCQA's `test` split has no answer key (`cop` is -1). As written, the option-set trigger
  rejects those rows, so they must be skipped or stored only after a key is supplied.
- Difficulty is not in MedMCQA. It is nullable and filled in by generation or later labelling.
- Users and authentication are out of scope. `requested_by`, `reviewed_by` and `changed_by`
  are free-text identities supplied by the API layer.

**Limitations of V1, planned for V2**
- `content_hash` is computed by the application. Nothing in the database stops it from being
  stale or wrong, and editing `question_options` does not refresh it.
- `question_embeddings` has an unconditional unique key, so a re-embedded vector overwrites
  the old one (no history). Nothing stops a vector computed from outdated content from being
  stored, apart from the `content_hash` comparison at query time.
- `validation_results` and `question_revisions` are append-only only by convention. Rows can
  be updated or deleted, and `ON DELETE CASCADE` from `questions` deletes the audit history
  together with the question.
- `validation_results` mixes the LLM verdict with the human review workflow in one row
  (`correction_status`).
- Applying a correction (update question, write revision, update status) is the
  application's job. There is no database function that makes it atomic.
- `generated_question_references` rows can be edited or deleted, and `ON DELETE CASCADE` on
  `source_question_id` loses provenance if a source question is deleted. The database does
  not check that `generated_question_id` refers to a generated question.
- Jobs have no heartbeat and no lease expiry. A worker that crashes leaves its job `running`
  until something resets it, and there is no ownership token to stop a slow worker from
  completing a job that has already been given to another worker.
- Per-row option-set triggers add overhead to bulk ingestion (about 1M option rows for the full
  dataset). For the initial load, use batched transactions or `COPY` into staging tables.
- HNSW with restrictive `WHERE` filters can return fewer than `LIMIT` rows. Use
  `hnsw.iterative_scan` (pgvector 0.8+) or a partial index per model.
