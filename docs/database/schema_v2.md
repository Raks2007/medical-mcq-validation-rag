# Database Schema V2: Medical MCQ Validation and RAG Generation System

Executable SQL: [`db/archive/schema_v2.sql`](../../db/archive/schema_v2.sql), baseline [`db/archive/schema_v1.sql`](../../db/archive/schema_v1.sql) ([V1 design](schema_v1.md))
Target: PostgreSQL 14+ with pgvector 0.5+ and pgcrypto.
Tests: [`db/tests/test_schema_v2.mjs`](../../db/tests/test_schema_v2.mjs). 72 checks, all passing on PostgreSQL 17.5 + pgvector + pgcrypto (PGlite).

```powershell
psql -v ON_ERROR_STOP=1 -1 -d mcq -f db/archive/schema_v2.sql
```

```powershell
cd db/tests; npm install; npm test
```

Error codes raised by the schema, for the FastAPI layer to map:

| SQLSTATE | Meaning | Typical handling |
|---|---|---|
| `MQ001` | Stale content: version/hash does not match the question | Drop the result; a newer job exists |
| `MQ002` | Job lease lost or not owned by the caller | Roll back, stop working on the job |
| `MQ003` | Attempt to modify or delete an immutable record | Bug; return 409 |
| `MQ004` | Invalid state transition | Return 409 with the message |

---

## 1. Summary of V2 changes compared with V1

| Area | V1 | V2 | Why |
|---|---|---|---|
| Content hash | Computed by the app, never checked | Computed by triggers with pgcrypto from a defined serialisation; app values overwritten | V1 hash could be stale or wrong, and option edits did not update it |
| Content version | None | `questions.content_version`, +1 once per changing transaction; `content_xact_id` | Embeddings, validations and references need a precise, cheap identity for "which content" |
| Option edits | No effect on hash | Statement trigger re-hashes the parent question | Options are part of the content |
| Embeddings | `UNIQUE (question_id, model_name, content_type)`, overwritten on re-embed | History kept; `is_active`, `content_version`; **partial** unique index `WHERE is_active`; freshness check under row lock | Requirement 2 |
| Content change → embeddings | Nothing | Active embeddings retired; one `embed_question` job enqueued | Stops stale vectors from serving RAG |
| `validation_results` | Mutable; held review state; `ON DELETE CASCADE` | Immutable (trigger); records `validated_content_version/hash`; `RESTRICT` | Audit records must survive |
| Review / approval | `validation_results.correction_status` | **New table `question_corrections`** with an enforced state machine | Separates the LLM verdict from the human workflow |
| Revisions | App-supplied, partial snapshot, mutable, `CASCADE` | Snapshot (incl. options, choice type, metadata) taken by trigger under lock; immutable; `RESTRICT` | Revisions must capture the true prior state |
| Apply correction | App code | `apply_question_correction()`; and a commit-time rule "no content change without a revision" | Atomicity and complete history |
| References | Mutable; `CASCADE` both sides; no type check | Immutable; `RESTRICT`; generated/source type rules; source version + hash recorded; unique rank | Provenance must not be lost or forged |
| Generated questions | `generation_request_id` optional, `SET NULL` | Required for `generated`, `RESTRICT` | Lineage to the run |
| Jobs | `locked_by/locked_at` only | `lease_token`, `lease_expires_at`, `heartbeat_at`; claim/heartbeat/complete/fail/recover functions; lease guard trigger | Requirement 5 |
| Question deletion | Hard delete cascaded everything | Hard delete blocked once history exists; `status = 'archived'` instead | Audit preservation |
| `source_type` | Mutable | Immutable after insert | Type rules on references depend on it |

**V1 functionality removed or moved.** Nothing was dropped silently:
- `validation_results.correction_status`, `reviewed_by` and `reviewed_at` moved to `question_corrections` (`status`, `decided_by`, `decided_at`).
- `background_jobs_running_idx` is now keyed on `lease_expires_at` instead of `locked_at`.
- `question_embeddings_question_model_type_key` became the partial index `question_embeddings_active_key`.
- Every other V1 table, column, key, check and index is kept with its V1 name.

**Structural change.** One table was added: `question_corrections`. V1 kept the approval state in
`validation_results`, so a validation row could not be immutable. That conflicts with
requirement 3, which asks for immutable validations with a separate approval status, so the
state needs its own table.

## 2. Updated architecture overview

```mermaid
erDiagram
    subjects ||--o{ topics : has
    subjects ||--o{ questions : classifies
    topics ||--o{ questions : classifies
    generation_requests ||--o{ questions : "produced (RESTRICT)"
    questions ||--|{ question_options : "has 4 (CASCADE)"
    questions ||--o{ validation_results : "validated by (RESTRICT)"
    validation_results ||--o| question_corrections : "proposes (RESTRICT)"
    questions ||--o{ question_corrections : "corrected by (RESTRICT)"
    questions ||--o{ question_revisions : "history (RESTRICT)"
    question_corrections |o--o{ question_revisions : "applied as"
    questions ||--o{ question_embeddings : "embedded as (CASCADE)"
    questions ||--o{ generated_question_references : "generated / source (RESTRICT)"
    questions |o--o{ background_jobs : "subject of (SET NULL)"
```

| Group | Tables | Mutability |
|---|---|---|
| Reference data | `subjects`, `topics` | Mutable |
| Content | `questions`, `question_options` | Mutable; hash/version owned by DB; every content change must have a revision |
| Audit | `validation_results`, `question_revisions`, `generated_question_references` | Insert-only |
| Workflow | `question_corrections` | State machine; final states frozen; no delete |
| Derived | `question_embeddings` | Insert + deactivate only; history retained |
| RAG runs | `generation_requests` | Mutable |
| Processing | `background_jobs` | Lease-guarded state machine |

**Delete policy.** Children that are derived from a question or only mean something with it
use `CASCADE` (`question_options`, `question_embeddings`). Every audit or provenance link uses
`RESTRICT`. `background_jobs` keeps `SET NULL`, because a job row is operational data, not
audit. In practice a question can be hard-deleted only while it has no validations,
revisions, corrections or references. After that it is retired with `status = 'archived'`.

## 3. Complete revised schema

The full schema is in [`db/archive/schema_v2.sql`](../../db/archive/schema_v2.sql) (about 1,500 lines, run as one transaction).
Column-level changes relative to V1:

| Table | Added | Removed / moved | Changed |
|---|---|---|---|
| questions | `content_version INT`, `content_xact_id XID8` | | `status` + `archived`; `generation_request_id` RESTRICT and required iff `generated` |
| validation_results | `validated_content_version`, `validated_content_hash` | `correction_status`, `reviewed_by`, `reviewed_at` → `question_corrections` | FK RESTRICT |
| question_revisions | `correction_id`, `previous_content_version`, `previous_choice_type`, `previous_subject_id`, `previous_topic_id`, `previous_difficulty`, `previous_status` | | `previous_options`, `previous_content_hash` NOT NULL; FKs RESTRICT |
| question_corrections | *new table* | | |
| question_embeddings | `content_version`, `is_active`, `deactivated_at`, `deactivation_reason` | | unique key now partial |
| generated_question_references | `source_content_version`, `source_content_hash` | | FKs RESTRICT |
| background_jobs | `lease_token UUID`, `lease_expires_at`, `heartbeat_at` | | |

## 4. Constraints, indexes, functions and triggers

### 4.1 New or changed constraints

| Constraint | Table | Purpose |
|---|---|---|
| `questions_generation_request_check` (changed) | questions | `generated` ⇔ has a generation request |
| `questions_content_version_check` | questions | version ≥ 1 |
| `questions_status_check` (changed) | questions | adds `archived` for soft retirement |
| `validation_results_content_version_check`, `_content_hash_format` | validation_results | well-formed version reference |
| `validation_results_suggestions_object` | validation_results | suggestions are a JSON object |
| `validation_results_id_question_key` | validation_results | target for composite FKs (same-question proof) |
| `question_revisions_validation_fk`, `question_revisions_correction_fk` | question_revisions | composite `(id, question_id)` FKs: the linked validation/correction is about the same question |
| `question_revisions_reason_not_blank`, `_changed_by_not_blank`, `_options_array` | question_revisions | revisions must say who and why, with a well-formed options snapshot |
| `question_corrections_changes_check` | question_corrections | `is_valid_correction_changes()`: only `question_text`, `explanation`, `correct_option`, `options{A–D}`, well-typed |
| `question_corrections_decision_check` | question_corrections | decided_by/decided_at set ⇔ status ≠ pending |
| `question_corrections_applied_check` | question_corrections | all `applied_*` columns set ⇔ status = applied |
| `question_corrections_validation_key` | question_corrections | one workflow per validation |
| `question_corrections_validation_fk` | question_corrections | validation belongs to the same question |
| `question_corrections_applied_revision_fk` | question_corrections | `(applied_revision_id, correction_id)` → revision created *for this correction* |
| `question_embeddings_active_check`, `_reason_check`, `_content_version_check` | question_embeddings | active ⇔ no deactivation data; known reasons |
| `generated_question_references_source_hash_format` | references | well-formed version reference |
| `generated_question_references_rank_key` | references | one source per rank within a generated question |
| `background_jobs_queued_attempts_check` | background_jobs | a queued job always has an attempt left |
| `background_jobs_lock_check` (changed) | background_jobs | running ⇔ full lease present |
| `background_jobs_lease_cleared_check` | background_jobs | not running ⇒ no lease data lingers |
| `background_jobs_lease_order_check` | background_jobs | expiry after claim time |
| `background_jobs_worker_not_blank` | background_jobs | worker identity required |

### 4.2 New or changed indexes

| Index | Purpose |
|---|---|
| `question_embeddings_active_key` (partial unique `WHERE is_active`) | At most one active vector per question/model/content type. Replaces the V1 unconditional key. It is also the last line of defence if triggers are bypassed (tested with the trigger disabled). |
| `question_embeddings_hnsw_cosine_idx` (now `WHERE is_active`) | ANN search over current vectors only; history adds no search cost. Queries must include `is_active`. |
| `question_embeddings_model_type_idx` (now partial) | Model/content-type filter on active vectors |
| `question_embeddings_history_idx` | History per question/model/type |
| `question_revisions_version_idx` | Look up a revision by `previous_content_version` (used by the revision rule and version checks) |
| `question_corrections_open_idx` | Reviewer queue (pending/approved) |
| `question_corrections_question_idx` | Corrections per question |
| `background_jobs_running_idx` (now on `lease_expires_at`) | Expired-lease recovery scan |
| `validation_results_pending_review_idx` | **Removed.** The column it indexed moved; replaced by `question_corrections_open_idx`. |

### 4.3 Functions

| Function | Purpose |
|---|---|
| `mcq_hash_field`, `question_content_serialization`, `compute_question_content_hash` | Canonical serialisation and SHA-256 (pgcrypto `digest`) |
| `find_stale_question_hashes()` | Audit: questions whose stored hash ≠ recomputation (should always be empty) |
| `question_options_snapshot()` | JSON snapshot of options for revisions |
| `assert_question_content_version()` | A recorded (version, hash) must be the current content or one preserved in a revision |
| `is_valid_correction_changes()` | Shape check for proposed corrections (used in a CHECK) |
| `apply_question_correction()` | Atomic correction application |
| `claim_background_job()`, `heartbeat_background_job()`, `complete_background_job()`, `fail_background_job()`, `recover_expired_background_jobs()` | Job lease API |
| `forbid_modification()` | Shared "immutable" trigger body |

### 4.4 Triggers

| Trigger | On | Timing | Purpose |
|---|---|---|---|
| `questions_maintain_content` | questions | BEFORE INSERT/UPDATE row | Recompute hash, manage version, freeze `source_type` |
| `question_options_rehash_ins/upd/del` | question_options | AFTER statement, transition tables | Re-hash affected parent questions once per statement |
| `question_options_freeze_parent` | question_options | BEFORE UPDATE | Options cannot move between questions |
| `question_options_no_truncate` | question_options | BEFORE TRUNCATE | TRUNCATE would bypass re-hashing |
| `question_options_set_check`, `questions_option_set_check` | both | deferred constraint | V1 option-set rule (unchanged) |
| `questions_revision_required` | questions | deferred constraint, `WHEN version changed` | No content change commits without a revision of the replaced version |
| `questions_after_content_change` | questions | AFTER UPDATE `WHEN hash changed` | Retire active embeddings and enqueue a re-embed job |
| `validation_results_before_insert` | validation_results | BEFORE INSERT | Verify the validated version/hash |
| `validation_results_open_correction` | validation_results | AFTER INSERT | Open a pending correction for usable suggestions |
| `*_immutable`, `*_no_truncate` | validation_results, question_revisions, generated_question_references | BEFORE UPDATE/DELETE/TRUNCATE | Immutability |
| `question_corrections_guard` | question_corrections | BEFORE INSERT/UPDATE/DELETE | Pending-only insert, state machine, frozen final states, no delete |
| `question_corrections_no_truncate` | question_corrections | BEFORE TRUNCATE | |
| `question_revisions_before_insert` | question_revisions | BEFORE INSERT | Lock question, write the full snapshot, assign revision number |
| `question_embeddings_before_insert` | question_embeddings | BEFORE INSERT | Lock question, verify freshness, retire the previous active vector |
| `question_embeddings_guard_update` | question_embeddings | BEFORE UPDATE | Only active → inactive allowed |
| `generated_question_references_before_insert` | references | BEFORE INSERT | Type rules and source version check |
| `background_jobs_guard` | background_jobs | BEFORE UPDATE | Lease ownership and state machine |
| `*_set_updated_at` | mutable tables | BEFORE UPDATE | As V1 (+ `question_corrections`) |

## 5. Content hash and version management

### 5.1 What is hashed

The question stem, explanation, `choice_type`, and for each option its label, text and
`is_correct`. Subject, topic, difficulty and status are metadata. They are not hashed and do
not change the version.

### 5.2 Deterministic serialisation

```
mcq-content/v1\n
question_text:<n>:<value>\n
explanation:<n>:<value>\n        NULL → "explanation:-1:\n"
choice_type:<n>:<value>\n
option.A.text:<n>:<value>\n
option.A.is_correct:<n>:true|false\n
… B, C, D in byte order of label (COLLATE "C")
```

- `<n>` is the UTF-8 byte length, so a value containing `:` or a newline cannot be confused
  with a separator, and an empty string differs from NULL.
- Text is hashed exactly as stored, with no trimming or Unicode normalisation. Two strings
  that render the same but use different code points hash differently. That is deliberate:
  the hash identifies bytes, not meaning.
- The leading `mcq-content/v1` tag lets the format change later: a `v2` serialisation would
  hash differently by construction.
- The result is `encode(digest(convert_to(s,'UTF8'),'sha256'),'hex')`. It does not depend on
  the database encoding, collation or `jsonb` key order.

Python reference implementation. The test suite checks the DB hash against an equivalent JS
implementation.

```python
import hashlib

def _f(name, value):
    if value is None:
        return f"{name}:-1:\n"
    return f"{name}:{len(value.encode('utf-8'))}:{value}\n"

def content_hash(question_text, explanation, choice_type, options):  # options: [(label, text, is_correct)]
    s = "mcq-content/v1\n" + _f("question_text", question_text) + _f("explanation", explanation) + _f("choice_type", choice_type)
    for label, text, ok in sorted(options):
        s += _f(f"option.{label}.text", text) + _f(f"option.{label}.is_correct", "true" if ok else "false")
    return hashlib.sha256(s.encode("utf-8")).hexdigest()
```

### 5.3 Maintenance

1. `questions_maintain_content` (BEFORE INSERT/UPDATE) recomputes the hash from the row being
   written and the current options. Whatever the application put in `content_hash`,
   `content_version` or `content_xact_id` is overwritten. **A stale hash cannot be stored
   through normal DML.**
2. Option changes fire `question_options_rehash_*` (AFTER, once per statement). These run
   `UPDATE questions SET content_hash = content_hash` for the affected question ids, which
   fires step 1 against the new option state.
3. Version: when the recomputed hash differs from the stored one, the version increases by 1,
   **unless** `content_xact_id` already equals `pg_current_xact_id()`, meaning it was already
   bumped in this transaction. So:
   - creating a question and its four options in one transaction gives version 1;
   - a correction that edits the stem, two options and the key in one transaction gives exactly +1;
   - a status-only update gives +0.
4. `find_stale_question_hashes()` is the audit check. It returns rows only if triggers were
   disabled or bypassed.

## 6. Embedding concurrency and consistency

### 6.1 Rules enforced by the database

1. Every embedding records `content_version` and `content_hash`.
2. An **active** embedding can only be inserted if both equal the question's current values.
   Otherwise the insert fails with `MQ001`.
3. At most one active row per `(question_id, model_name, content_type)`, enforced by the
   partial unique index.
4. When a question's hash changes, its active embeddings are deactivated
   (`content_changed`) in the same transaction.
5. Rows are never edited. The only allowed update is active → inactive, and reactivation is
   refused. History stays until deleted on purpose.

Together, rules 2 and 4 mean that at every commit point, an active embedding matches the
question's current content.

### 6.2 Locking strategy

`question_embeddings_before_insert` runs inside the INSERT statement:

```
SELECT content_version, content_hash FROM questions WHERE question_id = $1 FOR NO KEY UPDATE;
-- compare with NEW.content_version / NEW.content_hash → MQ001 on mismatch
UPDATE question_embeddings SET is_active = false, ... WHERE <same key> AND is_active;
-- INSERT proceeds
```

- `FOR NO KEY UPDATE` conflicts with itself and with the row lock an `UPDATE questions` takes.
  So for one question, embedding inserts and content changes run one at a time. It does
  **not** conflict with `FOR KEY SHARE`, so foreign-key checks from other tables (new
  validations, options) are not blocked.
- **Embedding insert vs. content change.** If the content update commits first, the embedder
  waits for the lock, then reads the new version and fails with `MQ001`. If the embedder
  commits first, the content update waits, then its AFTER trigger deactivates the vector that
  was just inserted. Either way, no stale active vector is left.
- **Two embedders, same key.** The second waits for the first. Under READ COMMITTED, its
  UPDATE then sees the first one's committed row and deactivates it, and its INSERT
  succeeds. Under REPEATABLE READ or SERIALIZABLE, the second can get a unique violation on
  `question_embeddings_active_key` instead. It never produces two active rows. **Use READ
  COMMITTED for embedding writes** and treat `23505` as "retry".
- **Deadlock avoidance.** The embedding transaction locks the question before touching any
  embedding row, and the content-change path does the same. Workers should insert
  embeddings for one question per transaction, or sort question ids when batching.

### 6.3 Worker flow and outdated or failed jobs

```
1. claim_background_job(...)                       -- own transaction
2. SELECT question_text, explanation, choice_type, options, content_version, content_hash
   FROM questions ... (no lock)                    -- snapshot of the input
3. call the embedding model (outside any transaction; heartbeat meanwhile)
4. BEGIN;
     INSERT INTO question_embeddings (..., content_version, content_hash) VALUES (<from step 2>);
     SELECT complete_background_job(job_id, token, '{"embedding_id": ...}');
   COMMIT;
```

| Outcome | Handling |
|---|---|
| `MQ001` at step 4 (content changed during step 3) | Roll back and call `complete_background_job(..., '{"outcome":"stale"}')`. The content change already enqueued a fresh `embed_question` job, so retrying this one is pointless. |
| Model/API error | `fail_background_job(..., p_retryable => true)`, which backs off and retries up to `max_attempts` |
| Bad input (e.g. text too long) | `fail_background_job(..., p_retryable => false)`, which fails terminally |
| Worker crash | The lease expires and `recover_expired_background_jobs()` re-queues the job |
| Lease lost before step 4 | `complete_background_job` raises `MQ002`, so the embedding insert in the same transaction rolls back too |

Re-embed jobs come from `questions_after_content_change`. The job payload lists the exact
`(model_name, content_type)` pairs that were retired, plus the new `content_version`. One job
is created per content change, because version bumps and retirements both happen once per
transaction. New questions are not auto-enqueued, so bulk ingestion stays cheap. The
ingestion job enqueues embedding work in batches.

## 7. Validation history and correction workflow

### 7.1 Records

| Record | Mutability | Holds |
|---|---|---|
| `validation_results` | Insert-only (`MQ003` on UPDATE/DELETE/TRUNCATE; FK RESTRICT) | LLM verdict about **one content version** (`validated_content_version/hash`, checked on insert) |
| `question_corrections` | State machine; final states frozen; no delete | Approval and application of one validation's suggestion |
| `question_revisions` | Insert-only | Full pre-change snapshot, who and why, link to correction/validation |

A validation can be recorded for an **older** version when the LLM call outlived a content
change. This is accepted if that version and hash are preserved in a revision. Fabricated
versions are rejected.

### 7.2 Correction lifecycle

```
                 ┌──────────► rejected
   pending ──────┤
      │          └──────────► superseded
      ▼
   approved ───► applied
      │ └─────► rejected
      └───────► superseded
```

- Created automatically (`validation_results_open_correction`) when a non-`error` validation
  suggests usable changes. Unknown keys in `suggested_corrections` are dropped. Malformed
  suggestions stay visible in the validation but open no workflow.
- Approve or reject with a plain UPDATE that sets `status`, `decided_by` and `decided_at`.
  The guard trigger enforces the allowed transitions.
- `proposed_changes` can be edited only while `pending`.

### 7.3 Applying a correction

`SELECT apply_question_correction(:correction_id, :reviewer);` runs in the caller's
transaction:

1. Locks the correction (`FOR UPDATE`) and the question (`FOR NO KEY UPDATE`).
2. If the question's version ≠ `base_content_version`, marks the correction `superseded` and
   returns `'superseded'`. This is optimistic concurrency: a correction written for old
   content is never applied to new content.
3. Inserts a `question_revisions` row. Its trigger writes the snapshot: text, explanation,
   choice type, subject, topic, difficulty, status, all options with correctness, version
   and hash.
4. Updates the stem, explanation, option texts and correct option. The hash and version
   update automatically (+1).
5. Marks the correction `applied`, with `applied_revision_id`, `applied_by`, `applied_at`
   and `applied_content_version`.
6. Marks other open corrections for the question that are based on older content as
   `superseded`.

Everything commits or rolls back together. The deferred option-set check (exactly 4
options, a valid key) runs at COMMIT.

### 7.4 "No content change without history"

The deferred constraint trigger `questions_revision_required` runs at COMMIT for every
question whose version changed. It requires a revision whose `previous_content_version` is
the version that was replaced. The snapshot is taken by the trigger at insert time, so a
revision written **after** the change captures the new version and does not satisfy the
rule. Manual edits must therefore write the revision **first**:

```sql
BEGIN;
INSERT INTO question_revisions (question_id, change_reason, changed_by) VALUES ($1, 'typo', $2);
UPDATE question_options SET option_text = $3 WHERE question_id = $1 AND option_label = 'B';
COMMIT;
```

## 8. Generated-question reference protection

**Enforced by the database**

| Guarantee | Mechanism |
|---|---|
| No UPDATE/DELETE/TRUNCATE of references | `forbid_modification` triggers (`MQ003`) |
| Referenced questions cannot be deleted | Both FKs `RESTRICT` |
| Generation run cannot be deleted while it has questions | `questions.generation_request_id` `RESTRICT` |
| Generated questions always name their run | `questions_generation_request_check` |
| Generated side is `generated`; source side is `medmcqa`/`manual` | `generated_question_references_before_insert` |
| `source_type` cannot be changed afterwards to break the above | `questions_maintain_content` |
| No self-reference, no duplicate pair, no duplicate rank | CHECK + UNIQUE |
| The exact source content used is recorded and real | `source_content_version/hash` + `assert_question_content_version` |
| No cycles | Sources are never `generated` |

Because the source version and hash are stored, later corrections to a source question do
not blur lineage. `question_revisions` still holds the source text exactly as it was
retrieved.

**Policy choice.** Generated questions cannot themselves be used as RAG sources. This
prevents generated content feeding further generation and keeps lineage one level deep. If
that should be allowed later, relax the check in
`generated_question_references_before_insert` and add a cycle check.

**Application-level responsibilities** (the database cannot decide these)
- Who may trigger generation or write references. That is an authorisation decision for the
  API layer.
- That the references written are the documents that were **actually** retrieved. The
  database checks that they are real, typed and versioned, not that they were in the
  prompt.
- That references are written in the same transaction as the generated question (see §11).
- Database privileges: run the app as a non-owner role with no UPDATE/DELETE/TRUNCATE on
  audit tables. The recommended grants are at the end of `schema_v2.sql`. Table owners and
  superusers can disable triggers, so immutability against them is an operational control,
  not a schema one.

## 9. Background job leasing, heartbeat and recovery

### 9.1 Model

| Column | Meaning |
|---|---|
| `locked_by` | Worker identity (e.g. `hostname:pid:uuid`) |
| `locked_at` | When the current lease was granted |
| `lease_token` | Random UUID issued per claim; ownership proof |
| `lease_expires_at` | Recovery may reclaim the job after this |
| `heartbeat_at` | Last renewal |
| `attempts` / `max_attempts` | Incremented at claim; a queued job always has attempts left |

### 9.2 Operations (executable SQL)

```sql
-- Claim (own short transaction / autocommit). Zero rows = nothing to do.
SELECT * FROM claim_background_job('worker-7', interval '5 minutes', ARRAY['embed_question']);

-- Heartbeat every ~lease/3 (own transaction, separate from the work transaction).
SELECT heartbeat_background_job(:job_id, :lease_token, interval '5 minutes');   -- MQ002 → stop

-- Finish, in the SAME transaction as the job's writes.
BEGIN;
  -- ... job's inserts/updates ...
  SELECT complete_background_job(:job_id, :lease_token, '{"embedding_id": 42}');  -- MQ002 → whole txn rolls back
COMMIT;

-- Failed attempt (retryable → re-queued with 30s·2^(n-1) backoff, max 1h; else terminal).
SELECT fail_background_job(:job_id, :lease_token, 'rate limited', p_retryable => true);

-- Recovery (any worker, e.g. before each claim, or a scheduler every 30s).
SELECT * FROM recover_expired_background_jobs(100);
```

`claim_background_job` is:

```sql
WITH next_job AS (
    SELECT job_id FROM background_jobs
    WHERE status = 'queued' AND run_after <= now()
      AND (p_job_types IS NULL OR job_type = ANY (p_job_types))
    ORDER BY priority DESC, run_after, job_id
    LIMIT 1
    FOR UPDATE SKIP LOCKED)
UPDATE background_jobs j
SET status = 'running', locked_by = p_worker_id, locked_at = now(), heartbeat_at = now(),
    lease_token = gen_random_uuid(), lease_expires_at = now() + p_lease_duration,
    attempts = j.attempts + 1
FROM next_job WHERE j.job_id = next_job.job_id
RETURNING j.*;
```

### 9.3 Why two workers cannot hold the same job

- **Claim.** `FOR UPDATE SKIP LOCKED` row-locks the candidate. A concurrent claimer skips
  locked rows instead of waiting. When the first commits, the row is `running` and no longer
  matches `status = 'queued'`.
- **Stale worker.** Every finishing operation matches `lease_token = :token AND status =
  'running'`. Recovery clears the token and a re-claim issues a new one, so the old worker's
  `complete` / `fail` / `heartbeat` matches zero rows and raises `MQ002`. Because `complete`
  runs inside the work transaction, the stale worker's data writes roll back with it (tested).
- **Bypassing the functions.** `background_jobs_guard` rejects any UPDATE to a running job
  unless one of these holds:
  1. the transaction has set `mcq.lease_token` to the current token (the functions do this
     with `set_config(..., true)`, local to the transaction);
  2. the lease has expired and the job is moving to `queued`/`failed` (recovery).

  It also forbids swapping the lease in place (`running → running` with a new token,
  worker or attempts) and freezes terminal jobs. The only exception is `ON DELETE SET NULL`
  on the FK columns.
- **Recovery vs. a late heartbeat.** Both update the same row, so the row lock orders them.
  If recovery wins, the token is gone and the heartbeat raises `MQ002`. If the heartbeat
  wins, the lease is extended and recovery's `lease_expires_at < now()` no longer matches.
  Under READ COMMITTED, PostgreSQL re-checks the WHERE clause on the updated row.

### 9.4 Retries and terminal failure

| Event | attempts < max | attempts = max |
|---|---|---|
| `fail_background_job(retryable)` | `queued`, `run_after = now() + backoff` | `failed` (terminal), `finished_at` set |
| `fail_background_job(retryable => false)` | `failed` | `failed` |
| Lease expires | `queued`, immediately runnable | `failed`, `last_error = 'lease expired: …'` |

Terminal jobs (`succeeded`, `failed`, `cancelled`) cannot change. To retry one, enqueue a new
job, which keeps the history of the failed one.

**Clock note.** Leases use the database clock (`now()`), never worker clocks. `now()` is the
transaction start time, so claim, heartbeat and recover must each run in their own short
transaction.

## 10. Backward compatibility and migration from V1

V2 is not drop-in compatible with V1 at the SQL level. Required application changes:

| V1 usage | V2 replacement |
|---|---|
| App computes and writes `content_hash` | Stop. The DB computes it; writes are ignored. Read `content_hash` and `content_version` back. |
| `UPDATE` question/options to correct | `apply_question_correction()`, or write a revision first (§7.4) |
| `UPDATE validation_results SET correction_status…` | `UPDATE question_corrections SET status…` |
| Insert `validation_results` | Must include `validated_content_version`, `validated_content_hash` |
| Insert `generated_question_references` | Must include `source_content_version`, `source_content_hash` |
| Insert embedding = upsert on the unique key | Plain INSERT with `content_version`/`content_hash`; the old row is retired automatically |
| Similarity search | Add `AND e.is_active` (needed to use the partial HNSW index) |
| Job claim / complete via raw UPDATE | Use the job functions |
| `DELETE FROM questions` | `UPDATE questions SET status = 'archived'` once the question has history |

Suggested migration (one maintenance window; take a backup first):

1. `CREATE EXTENSION pgcrypto;`
2. **questions:** add `content_version` (default 1) and `content_xact_id` (`DEFAULT '0'`,
   then drop the default). Create the hashing functions. Recompute `content_hash` for every
   row with `compute_question_content_hash(...)`. V1 hashes were app-defined, so they are
   replaced. Then create the question triggers.
3. **Generated questions with NULL `generation_request_id`** (possible in V1 through
   `SET NULL`) violate the new check. Either attach them to a placeholder
   `generation_requests` row ("migrated, origin unknown") or add the check `NOT VALID` and
   fix the data before `VALIDATE CONSTRAINT`.
4. **validation_results:** add `validated_content_version = 1` and
   `validated_content_hash = <new current hash>`. This is an assumption: V1 cannot say which
   content was validated, so state it in the migration notes. Create `question_corrections`
   from rows where `correction_status <> 'none'`. Map `pending/approved/rejected/applied`
   directly, and `reviewed_by/at` to `decided_by/at`. For historic `applied` rows there is no
   linked revision, so migrate them as `superseded` with a note, or skip the
   `applied_revision_fk` check for migrated rows. Then drop the three moved columns.
5. **question_revisions:** add the new columns. V1 rows lack `previous_choice_type`,
   `previous_subject_id`, `previous_status` and possibly `previous_options`. Backfill from
   the current question where that is reasonable, and mark the row in `change_reason`
   (`'[migrated from V1; snapshot incomplete]'`). Set `previous_content_version = 1`.
6. **question_embeddings:** add `content_version = 1`, `is_active = (content_hash = new
   question hash)`. Rows whose V1 hash cannot match the new algorithm become inactive with
   `deactivation_reason = 'content_changed'`, so **plan a full re-embed**. Replace the unique
   key and the HNSW index (`CREATE INDEX CONCURRENTLY` outside the transaction on large
   tables).
7. **generated_question_references:** add `source_content_version = 1`,
   `source_content_hash = current hash`. Check for duplicate ranks before adding
   `generated_question_references_rank_key`.
8. **background_jobs:** wait until no job is `running` (or re-queue running ones), then add
   the lease columns, the new checks and the functions.
9. Switch FKs from CASCADE/SET NULL to RESTRICT, then create the immutability triggers
   **last**, because the backfills above need UPDATE.
10. Run `SELECT * FROM find_stale_question_hashes();`. It must return no rows.

The test suite runs `schema_v2.sql` from scratch. It does **not** test an in-place migration
of V1 data. Write and rehearse that script against a copy of real data.

## 11. Remaining limitations and unresolved risks

**Verification gaps**
- The tests run on PGlite, a single-connection PostgreSQL 17.5 build. Lock interactions
  (embedding vs. content change, concurrent claims, recovery vs. heartbeat) are reasoned
  about in §6.2 and §9.3 but **not exercised with real concurrent connections**. Before
  production, run a multi-connection test (for example pytest + psycopg with two sessions
  and `pg_sleep`) against the target PostgreSQL/pgvector versions.
- Not load-tested: the statement-level re-hash triggers and deferred checks add per-row work
  to ingesting about 194k questions and 776k options. Use multi-row option inserts (one
  statement per question or batch) to keep one re-hash per statement.

**Limits of database enforcement**
- Owners and superusers can `DISABLE TRIGGER`, set `session_replication_role = replica`, or
  drop constraints. Immutability against them depends on role separation (grants at the end
  of `schema_v2.sql`) and, if required, an external audit log.
- `mcq.lease_token` is a session setting that any client can set. It prevents **mistakes**
  (a stale worker or a raw UPDATE without the token), not a malicious client that reads the
  token from the table. Malicious clients are an authorisation concern.
- The database checks that references, validations and embeddings point at real content
  versions. It cannot prove that the application used that content, for example that the
  retrieved sources were what went into the prompt.

**Design trade-offs**
- One hash covers all content. Editing only the explanation also invalidates
  `content_type = 'question'` embeddings, which is safe but over-eager. Per-content-type
  hashes would fix this at the cost of more columns.
- If content changes and then changes back within one transaction, the version still
  increases by one.
- Generated questions cannot be RAG sources (policy, §8).
- Nothing forces every generated question to have at least one reference, or forces
  references to be written in the same transaction as the question. A deferred
  "≥ 1 reference" check is easy to add if that policy is confirmed.
- Embedding history grows without bound. It needs a retention policy, for example deleting
  inactive vectors older than N days that no reference or report needs.
- HNSW with selective filters can return fewer than k rows. Use `hnsw.iterative_scan`
  (pgvector 0.8+) or per-model partial indexes.
- The embedding dimension is still fixed at 768 (V1 assumption). Changing the model
  dimension means a new column or table and a full re-embed.
- MedMCQA's test split has no answer key and is still rejected by the option-set rule (as in V1).
- `apply_question_correction` supports a single correct option. A correction that needs
  several correct options for `multi` questions needs an `options_correct` list in
  `proposed_changes`.
- `question_corrections` is one-to-one with a validation. A human-initiated correction with
  no LLM validation goes through a manual revision (§7.4) instead.

**Not production-ready until:** concurrent-session tests pass on the target versions, the
V1→V2 migration has been rehearsed on real data, role separation is in place, and ingestion
throughput with the triggers is measured.
