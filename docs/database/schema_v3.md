# Database Schema V3: Medical MCQ Validation and RAG Generation System

| File | Purpose |
|---|---|
| [`db/roles_v3.sql`](../../db/roles_v3.sql) | Roles, extensions and schema privileges. Run once, as superuser. |
| [`db/schema_v3.sql`](../../db/schema_v3.sql) | Complete V3 schema, created as `mcq_owner`, including executed GRANT/REVOKE |
| [`db/tests/test_schema_v3.sql`](../../db/tests/test_schema_v3.sql) | 64 targeted SQL test cases (psql or PGlite) |
| [`db/tests/run_sql_tests.mjs`](../../db/tests/run_sql_tests.mjs) | PGlite runner for the SQL tests |

Baseline: [V2 schema](../../db/archive/schema_v2.sql) / [V2 design](schema_v2.md). V3 is targeted hardening. The 11 tables,
their names, relationships, the hash/version design and all V2 workflows are kept.

```powershell
psql -v ON_ERROR_STOP=1 -d mcq -f db/roles_v3.sql
```

```powershell
psql -v ON_ERROR_STOP=1 -1 -d mcq -f db/schema_v3.sql
```

```powershell
cd db/tests; npm install; npm test
```

### What was actually executed

| Suite | Engine | Result |
|---|---|---|
| `test_schema_v3.sql` (V3 targeted cases, mostly as `mcq_app`) | PGlite 0.3.16 = PostgreSQL 17.5 + pgvector + pgcrypto, single connection | **64 / 64 pass** |
| V2 suite run against V3 (`npm run test:v2-on-v3`, as superuser) | same | 68 / 72. The 4 differences are deliberate V3 changes (§1.2). |
| V1 and V2 suites against their own schemas | same | 17 / 17 and 72 / 72 |

**Not executed:** PostgreSQL 14, 15 or 16; a real server with several concurrent connections;
the V2→V3 migration in §8. See §10.

---

## 1. V2 → V3 change summary

### 1.1 Changes

| # | Area | V2 defect | V3 change |
|---|---|---|---|
| F1 | Job leases | `heartbeat`/`complete`/`fail` checked only the token, so an **expired** lease could still renew, complete or fail. Lease times used `now()` (transaction start), so a long transaction could act on a lease that had already expired. | One locking check, `lock_leased_job()`, verifies status, token **and** `lease_expires_at > clock_timestamp()` under a row lock. Every lease operation uses it. The guard trigger enforces the same rule for any UPDATE. Lease timestamps use `clock_timestamp()`. |
| F2 | Revisions | The commit check accepted a revision of version *v* written in **any earlier transaction**, so a premature revision covered a later change. Standalone revisions were allowed. Several revisions per version were allowed. A correction that changed nothing could still write a revision. | New `revision_xact_id`. Revisions are refused if the question already changed in the transaction. A deferred check rejects a revision not followed by its change **in the same transaction**. The change check now requires a revision **from this transaction**. A partial unique index allows one revision per version. Correction links are only possible via `apply_question_correction`, at most one per correction. A no-op correction returns `no_change` with no revision. |
| F3 | Job permissions | Privileges were a comment. Any role with UPDATE could change jobs directly. | `mcq_owner` / `mcq_app` roles. `mcq_app` has **no UPDATE/DELETE** on `background_jobs` and can only INSERT the input columns. Lifecycle goes through `SECURITY DEFINER` functions with `search_path = pg_catalog, public, pg_temp`, EXECUTE revoked from PUBLIC and granted to `mcq_app`. A new insert check forces new jobs to start `queued` and clean. New `cancel_background_job()` replaces the direct UPDATE V2 relied on. A verification block at the end of the schema fails the install if `mcq_app` has any forbidden privilege. |
| F4 | Correction decisions | `decided_by`, `decided_at` and `decision_note` of an approved correction could be rewritten. `approved → rejected` rewrote a decision. Any role with UPDATE could change corrections. | Guard allows a fixed set of columns per transition. Decided, applied and superseded timestamps are set by the database. `approved → rejected` was removed. `mcq_app` has no INSERT/UPDATE/DELETE on `question_corrections`; it uses `decide_question_correction()` and `revise_correction_proposal()`. Superseding is recorded in new columns `superseded_at` and `superseded_reason`, instead of appending to `decision_note`. |
| F5 | Embedding history | Any role could DELETE historical embeddings. | `mcq_app` has no DELETE, and UPDATE only on `is_active`, `deactivated_at` and `deactivation_reason`. A new `BEFORE DELETE` guard admits only owner-level roles. That includes `ON DELETE CASCADE`, which runs as the table owner. |
| A2 | References | References could be added to a generated question at any later time, i.e. provenance could be attached after the fact. | References must be inserted in the transaction that created the generated question. |
| A3 | Migration provenance | The V1→V2 procedure in `schema_v2.md` §10 told you to **fabricate** `validated_content_version = 1` and the current hash, and the same for references and revisions. | Version and hash columns on `validation_results`, `generated_question_references`, `question_revisions` and `question_corrections.base_content_version` may be **NULL = unknown**, for legacy rows only. Triggers still require values on every new row. |

New database objects: `jsonb_changed_keys()`, `current_role_owns()`, `lock_leased_job()`,
`validate_lease_duration()`, `cancel_background_job()`, `decide_question_correction()`,
`revise_correction_proposal()`, `question_revisions_require_change()` (deferred constraint trigger),
`question_embeddings_guard_delete`, `background_jobs_insert_check`, `question_revisions_version_key`,
`question_revisions_correction_key`, and constraints `*_content_ref_check`,
`question_corrections_superseded_check`, `question_corrections_decided_by_not_blank`.

New columns: `question_revisions.revision_xact_id`, `question_corrections.superseded_at`,
`question_corrections.superseded_reason`. No table was added or removed, and no column was
renamed or dropped.

### 1.2 Behaviour that changes for callers

| V2 behaviour | V3 | Why |
|---|---|---|
| Heartbeat after lease expiry renewed the lease | `MQ002` | F1 |
| `complete`/`fail` after expiry (before recovery) succeeded | `MQ002`; the work transaction rolls back | F1 |
| Approve / reject / edit proposal via `UPDATE question_corrections` | `decide_question_correction()`, `revise_correction_proposal()` | F4 |
| `approved → rejected` | Not allowed. An approved correction ends `applied` or `superseded`. | F4 |
| Superseding appended to `decision_note` | Written to `superseded_reason` / `superseded_at` | F4 |
| Revision without a content change (e.g. "metadata note") | Rejected at commit | F2 |
| `apply_question_correction` on already-matching content wrote a revision | Returns `'no_change'`, marks `superseded`, no revision | F2 |
| Cancel via `UPDATE background_jobs` | `cancel_background_job()` | F3 |
| `INSERT INTO background_jobs (..., status = 'cancelled')` | Rejected; jobs start `queued` | F3 |
| Reference inserted in a later transaction | `MQ004` | A2 |
| Blank worker id rejected by a CHECK (`23514`) | Rejected by `claim_background_job` (`22023`) before the UPDATE | F3 |

These are exactly the four V2-suite cases that fail against V3: the later reference insert ×2,
the worker-id error code, and inserting a job already `cancelled`.

---

## 2. Fix 1: background job lease expiry

### 2.1 Mechanism

```
lock_leased_job(job_id, token):
    SELECT * FROM background_jobs WHERE job_id = $1 FOR UPDATE;   -- waits, never skips
    status <> 'running' or token mismatch      → MQ002 "lease lost"
    lease_expires_at <= clock_timestamp()       → MQ002 "lease expired at …"
    set_config('mcq.lease_token', token, true)  -- for the guard trigger
```

`heartbeat_background_job`, `complete_background_job`, `fail_background_job` and
`cancel_background_job` (for running jobs) all call it first, then run their UPDATE.
`background_jobs_guard` repeats the decision at UPDATE time, for every role:

| OLD status | Who | Allowed |
|---|---|---|
| any | only `question_id` / `generation_request_id` changed (FK `SET NULL`) | yes |
| succeeded / failed / cancelled | anyone | no (`MQ004`) |
| queued | anyone with UPDATE (owner, functions) | → running (attempts + 1, live lease), queued, cancelled |
| running | token presented **and** lease live | → any; running → running may only change `heartbeat_at`, `lease_expires_at` |
| running | lease expired | → queued / failed (recovery) |
| running | otherwise | no (`MQ002`) |

`claim_background_job` and `recover_expired_background_jobs` keep `FOR UPDATE SKIP LOCKED`.
Recovery behaves as in V2: attempts left → `queued`, otherwise terminal `failed`. Its predicate
is now `lease_expires_at <= clock_timestamp()`.

### 2.2 Why `clock_timestamp()`

`now()` is frozen at transaction start. A worker typically calls `complete_background_job`
at the end of a long transaction holding its results. With `now()` the expiry check would use
the start time and pass even if the lease had run out minutes earlier. `clock_timestamp()` is
the wall-clock time of the check itself. All lease times (claim, heartbeat, recovery, guard)
use it, so they are on one clock, the database server's.

### 2.3 Concurrency guarantees (READ COMMITTED)

1. **At most one live lease per job.** A claim requires `status = 'queued'` and runs on a
   `SKIP LOCKED` row lock. A queued job has no token, and recovery clears the token before
   re-queueing.
2. **A stale or expired worker cannot change the job.** Every write path goes through
   `lock_leased_job` or the guard, and both reject a mismatched token or an expired lease.
   `mcq_app` has no UPDATE privilege, so there is no path that skips both.
3. **Fencing point.** The expiry check happens after the row lock is held. From then until
   commit no other session can recover or claim the row: recovery uses `SKIP LOCKED` and
   skips it. So a `complete` that passed the check commits atomically even if the wall clock
   crosses `lease_expires_at` before COMMIT. A `complete` that arrives after expiry is
   refused even if nobody has reclaimed the job yet.
4. **Races with recovery.** If recovery locks first, `lock_leased_job` waits, then re-reads
   the committed row (status `queued`, token NULL) and raises `MQ002`. If the worker locks
   first, recovery skips the row. If the worker's lease is still live, recovery would not
   select it anyway.
5. **Side effects are fenced too.** Workers call `complete`/`fail` inside the transaction
   that writes their results, so `MQ002` rolls those writes back as well (tested).
6. **Heartbeats** must run on a separate connection in their own short transaction, and the
   work transaction must not lock the job row before `complete`. Otherwise the heartbeat
   blocks behind it.
7. **Isolation.** Under REPEATABLE READ or SERIALIZABLE, a lock on a row changed by a
   concurrent transaction raises `40001` instead of re-reading. Treat that as a lost lease.
   Use READ COMMITTED for job calls.

---

## 3. Fix 2: revision and content-change consistency

Invariant: **for every transaction that changes a question's hashed content, there is exactly
one revision. It was written in that transaction, before the first change, and records the
state immediately before it.**

| Rule | Where | When |
|---|---|---|
| Content version increases at most once per transaction | `questions_maintain_content` (unchanged from V2) | each UPDATE |
| A revision cannot be written once the question's content was created or changed in this transaction | `question_revisions_before_insert` (`content_xact_id = pg_current_xact_id()` → `MQ004`) | immediately |
| The snapshot is taken by the database under `FOR NO KEY UPDATE`, together with `revision_xact_id` | `question_revisions_before_insert` | immediately |
| At most one revision per (question, replaced version) | `question_revisions_version_key` (partial unique, V3 rows) | immediately |
| A revision must be followed in its own transaction by the change it describes: `content_xact_id = revision_xact_id` and `content_version = previous_content_version + 1` | `question_revisions_require_change` (deferred) | COMMIT |
| A content change requires a revision of version − 1 **with `revision_xact_id` = this transaction** | `questions_require_revision` (deferred) | COMMIT |
| Only `apply_question_correction` may link a revision to a correction; at most one revision per correction | transaction-local `mcq.applying_correction` check + `question_revisions_correction_key` | immediately |

Together these mean:
- **Standalone or premature revisions** fail at COMMIT. They cannot survive to cover a later change.
- **Content changes without a revision** fail at COMMIT.
- **"Revise after the change"** fails at once, so the snapshot can only be pre-change.
- **Multiple increments for one correction** can't happen: `apply_question_correction` makes
  every edit in one transaction, and a transaction bumps the version at most once. A second
  apply is refused (`applied` is final), and the unique index rejects a second revision.
- **No-op corrections** are applied inside a subtransaction. If the version did not move,
  the subtransaction is rolled back, so no revision and no edits remain. The correction
  becomes `superseded` with reason "no change" and the call returns `'no_change'`.

`pg_current_xact_id()` returns the top-level transaction id even inside subtransactions and
PL/pgSQL exception blocks, so all of these comparisons are stable within one transaction.

---

## 4. Fix 3: background job permissions

### 4.1 Ownership and execution model

| Object | Owner | `mcq_app` |
|---|---|---|
| All tables, functions and sequences in `schema_v3.sql` | `mcq_owner` (NOLOGIN, not superuser) | see below |
| `background_jobs` | `mcq_owner` | SELECT; INSERT on `job_type, priority, payload, question_id, generation_request_id, max_attempts, run_after` only |
| `claim/heartbeat/complete/fail/cancel/recover_*` | `mcq_owner`, **SECURITY DEFINER** | EXECUTE (revoked from PUBLIC) |
| `lock_leased_job` | `mcq_owner`, invoker | none (revoked from PUBLIC) |

`SECURITY DEFINER` functions run as `mcq_owner`, which has UPDATE on `background_jobs`. The
application can therefore change a job only through code that checks the lease. They are
safe because:
- `SET search_path = pg_catalog, public, pg_temp` is fixed in each definer function.
  `pg_catalog` is searched first and `pg_temp` last, so a caller's temporary objects cannot
  shadow `gen_random_uuid`, operators or tables.
- `roles_v3.sql` revokes `CREATE ON SCHEMA public` from PUBLIC, so only `mcq_owner` can put
  objects on that path.
- `mcq_owner` is not a superuser, so a flaw in a definer function cannot escalate beyond the
  schema owner.
- Arguments are validated: non-blank worker id, lease duration > 0 and ≤ 1 hour,
  non-negative retry delay, recovery limit clamped to 1–1000.
- The **privilege check is the token**. EXECUTE is granted to `mcq_app` only, and then every
  lease operation requires the current, unexpired `lease_token`.

### 4.2 Executable privilege SQL (end of `schema_v3.sql`)

```sql
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM mcq_app;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO mcq_app;
GRANT INSERT, UPDATE, DELETE ON subjects, topics, generation_requests,
                                questions, question_options TO mcq_app;
GRANT INSERT ON validation_results, question_revisions,
                generated_question_references TO mcq_app;
GRANT INSERT ON question_embeddings TO mcq_app;
GRANT UPDATE (is_active, deactivated_at, deactivation_reason) ON question_embeddings TO mcq_app;
GRANT INSERT (job_type, priority, payload, question_id, generation_request_id,
              max_attempts, run_after) ON background_jobs TO mcq_app;
REVOKE ALL ON FUNCTION claim_background_job(TEXT, INTERVAL, TEXT[]), … , lock_leased_job(BIGINT, UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION claim_background_job(TEXT, INTERVAL, TEXT[]), … , apply_question_correction(BIGINT, TEXT) TO mcq_app;
```

The schema then **checks its own result**. A `DO` block raises an error, aborting the
install, if `mcq_app` holds UPDATE/DELETE on `background_jobs`, `question_corrections` or any
audit table, DELETE on `question_embeddings`, TRUNCATE/TRIGGER anywhere it was checked, write
access to `background_jobs.status`, or if PUBLIC can execute the job functions.

Roles (`roles_v3.sql`): `mcq_owner` and `mcq_app` are created NOLOGIN, NOSUPERUSER and
NOBYPASSRLS. The script fails if either is a superuser or BYPASSRLS, or if `mcq_app` is a
member of `mcq_owner`. Application logins are members of `mcq_app`:

```sql
CREATE ROLE mcq_api LOGIN IN ROLE mcq_app;   -- then \password mcq_api
CREATE ROLE mcq_worker LOGIN IN ROLE mcq_app;
```

Migrations: `GRANT mcq_owner TO <dba>;` then `SET ROLE mcq_owner;`.

### 4.3 Why triggers still matter

Privileges stop `mcq_app`. The guards also stop mistakes made in an owner session: direct
UPDATEs without the token, terminal-job edits, and inserting a running job. The tests check
both layers. A superuser or a session running as `mcq_owner` can still `ALTER TABLE …
DISABLE TRIGGER`. That cannot be prevented from inside the schema (§10).

---

## 5. Fix 4: correction decision metadata

`question_corrections_guard` computes the set of changed columns (`jsonb_changed_keys`,
ignoring `updated_at`) and compares it with the set allowed for the transition:

| Transition | Columns that may change | Set by DB |
|---|---|---|
| pending → pending | `proposed_changes` | |
| pending → approved / rejected | `status, decided_by, decided_at, decision_note` | `decided_at := now()` |
| pending → superseded | `status, decided_by, decided_at, superseded_at, superseded_reason` | `decided_at`, `superseded_at` |
| approved → applied | `status, applied_revision_id, applied_by, applied_at, applied_content_version` | `applied_at` |
| approved → superseded | `status, superseded_at, superseded_reason` | `superseded_at` |
| approved → approved | nothing | |
| applied / rejected / superseded → anything | nothing; the row is final (`MQ003`) | |
| any other pair | invalid transition (`MQ004`) | |

So once a correction is approved, its `decided_by`, `decided_at`, `decision_note` and
`proposed_changes` can never change, and an approval cannot be backdated. Rejected
corrections are frozen entirely. Re-approval is impossible both through the function
(`decide_question_correction` requires `pending`) and through direct UPDATE (the guard).
Inserts must be `pending` with no decision, applied or superseded data. Deletes and TRUNCATE
are refused.

**Removed transition.** `approved → rejected` (V2) is not allowed, because it overwrote an
approval. To stop an approved correction, either let it be superseded by applying another
correction, or (if it must never be applied) record the reason in a new validation. A
dedicated "withdrawn" status would be the clean extension if this is needed.

**Application responsibility.** `decided_by` is a name supplied by the API. The database
cannot authenticate the clinician behind it. It only guarantees that, once written, the name
cannot change.

---

## 6. Fix 5: embedding history

- `mcq_app`: INSERT, plus UPDATE of `is_active`, `deactivated_at` and `deactivation_reason`
  only, and only active → inactive (V2 guard). **No DELETE**, enforced by privilege (`42501`,
  tested).
- `question_embeddings_guard_delete` (BEFORE DELETE) admits only roles with the owner's
  privileges (`current_role_owns`). This is defence in depth for sessions that somehow have
  DELETE.
- The active-embedding mechanism is unchanged: freshness check under `FOR NO KEY UPDATE`,
  retiring the previous vector, the partial unique index `question_embeddings_active_key`,
  and the partial HNSW index. Retirement and replacement were re-tested **as `mcq_app`**.

**Can history still be removed?**
- Yes, by `mcq_owner` or a superuser (retention purges), e.g. `SET ROLE mcq_owner; DELETE FROM
  question_embeddings WHERE NOT is_active AND deactivated_at < now() - interval '180 days';`
  (tested).
- Yes, through `ON DELETE CASCADE` when a question is deleted. Referential actions run as the
  table owner, so they pass the guard (tested). In practice this only applies to questions
  with **no** audit history: any validation, revision, correction or reference blocks the
  delete with `RESTRICT`. If embeddings of never-validated questions must also be kept,
  revoke DELETE on `questions` from `mcq_app` and retire questions with `status = 'archived'`.

---

## 7. Additional integrity checks

| # | Area | Finding | Action |
|---|---|---|---|
| 1 | `applied_revision_id` belongs to the same question | **No defect.** The composite FK `(applied_revision_id, correction_id) → question_revisions (revision_id, correction_id)` forces the revision to carry this correction's id. `question_revisions_correction_fk (correction_id, question_id) → question_corrections (correction_id, question_id)` then forces that revision's question to equal the correction's. | None. Covered by the test "cross-question applied revision assignment" (`23503`). |
| 2 | References vs. source provenance | **Defect:** references could be added to a generated question in any later transaction, attaching sources that were never used to generate it. Recorded source versions were already verified (V2). | References must be written in the generated question's creation transaction (A2). |
| 3 | Fabricated history in migration | **Defect in V2 docs:** the V1→V2 guidance assigned version 1 and the *current* hash to legacy validations, references and revisions. Those values are invented. | Nullable "unknown" columns for legacy rows only; new rows still require verified values (A3, §8). |
| 4 | TRUNCATE coverage | **No defect in triggers.** `BEFORE TRUNCATE` guards were already on `validation_results`, `question_revisions`, `question_corrections`, `generated_question_references` and `question_options`; they also fire for `TRUNCATE … CASCADE`. V2 only *suggested* revoking TRUNCATE. | TRUNCATE now revoked from `mcq_app` by executed SQL (tested `42501`); trigger still blocks the owner (tested `MQ003`). |
| 5 | Permission model vs. protections | **Defects:** (a) V2 grants were comments, so every role that could connect had whatever privileges it was given ad hoc. (b) A schema created by a superuser would make any SECURITY DEFINER function run as superuser. (c) PUBLIC has EXECUTE on functions by default. (d) `public` schema CREATE for PUBLIC (PG ≤ 14) would allow `search_path` hijacking. | `mcq_owner` non-superuser owner via `SET ROLE`; EXECUTE revoked from PUBLIC; `CREATE ON SCHEMA public` revoked; privileges verified at install. |

---

## 8. Migration from V2 to V3

**Not executed.** Rehearse it on a copy of production data and run the test suite against
the result. Do it in one transaction, as a superuser (or a member of `mcq_owner` once
ownership is moved). `ALTER TABLE` takes ACCESS EXCLUSIVE locks, so stop the API and workers
first.

**Preserving history.** No audit row is deleted or rewritten, except where V2 data contains
values that were *invented* by the V1→V2 procedure. Those are set to NULL (unknown), which is
more truthful. Immutability triggers are disabled only inside the migration transaction and
re-enabled before COMMIT. Nothing else can see or write the tables meanwhile, because of the
locks.

```sql
-- 0. Prerequisite (separate run): psql -f db/roles_v3.sql
BEGIN;

-- 1. Ownership: SECURITY DEFINER functions must run as mcq_owner, not as the V2 creator.
REASSIGN OWNED BY <v2_owner_role> TO mcq_owner;      -- or ALTER TABLE/FUNCTION … OWNER TO mcq_owner per object

-- 2. Columns and constraints (no data rewrite)
ALTER TABLE validation_results
    ALTER COLUMN validated_content_version DROP NOT NULL,
    ALTER COLUMN validated_content_hash DROP NOT NULL,
    ADD CONSTRAINT validation_results_content_ref_check
        CHECK ((validated_content_version IS NULL) = (validated_content_hash IS NULL));

ALTER TABLE question_revisions
    ADD COLUMN revision_xact_id XID8,                 -- NULL for all V2 rows: "pre-V3"
    ALTER COLUMN previous_content_version DROP NOT NULL,
    ALTER COLUMN previous_content_hash DROP NOT NULL,
    ADD CONSTRAINT question_revisions_content_ref_check
        CHECK ((previous_content_version IS NULL) = (previous_content_hash IS NULL)
               AND (revision_xact_id IS NULL OR previous_content_version IS NOT NULL));
CREATE UNIQUE INDEX question_revisions_version_key
    ON question_revisions (question_id, previous_content_version) WHERE revision_xact_id IS NOT NULL;
-- V2 allowed several revisions per correction only via manual links; check first:
--   SELECT correction_id FROM question_revisions WHERE correction_id IS NOT NULL
--   GROUP BY 1 HAVING count(*) > 1;           -- must be empty
CREATE UNIQUE INDEX question_revisions_correction_key
    ON question_revisions (correction_id) WHERE correction_id IS NOT NULL;

ALTER TABLE question_corrections
    ALTER COLUMN base_content_version DROP NOT NULL,
    ADD COLUMN superseded_at TIMESTAMPTZ,
    ADD COLUMN superseded_reason TEXT;
ALTER TABLE question_corrections DISABLE TRIGGER question_corrections_guard;
UPDATE question_corrections                            -- V2 recorded supersession in decision_note
SET superseded_at = updated_at,
    superseded_reason = coalesce(nullif(decision_note, ''), 'superseded (migrated from V2)')
WHERE status = 'superseded';
ALTER TABLE question_corrections ENABLE TRIGGER question_corrections_guard;
ALTER TABLE question_corrections
    ADD CONSTRAINT question_corrections_superseded_check
        CHECK ((status = 'superseded') = (superseded_at IS NOT NULL)
               AND (status = 'superseded') = (superseded_reason IS NOT NULL)),
    ADD CONSTRAINT question_corrections_decided_by_not_blank
        CHECK (decided_by IS NULL OR btrim(decided_by) <> '');

ALTER TABLE generated_question_references
    ALTER COLUMN source_content_version DROP NOT NULL,
    ALTER COLUMN source_content_hash DROP NOT NULL,
    ADD CONSTRAINT generated_question_references_source_ref_check
        CHECK ((source_content_version IS NULL) = (source_content_hash IS NULL));

-- 3. Only if the V2 database was filled by the V1→V2 procedure: un-fabricate.
--    :cutover = when V2 went live. Rows before it got invented versions/hashes.
ALTER TABLE validation_results DISABLE TRIGGER validation_results_immutable;
UPDATE validation_results SET validated_content_version = NULL, validated_content_hash = NULL
WHERE created_at < :cutover;
ALTER TABLE validation_results ENABLE TRIGGER validation_results_immutable;
-- same pattern for generated_question_references (source_content_*),
-- question_revisions (previous_content_*; V1 snapshots were incomplete anyway),
-- and question_corrections.base_content_version for corrections of those validations
-- (guard disabled as above). Legacy corrections with NULL base can never be applied:
-- apply_question_correction() marks them superseded.

-- 4. Functions, triggers, privileges: run the function and trigger sections of
--    db/schema_v3.sql (CREATE OR REPLACE FUNCTION is idempotent; for triggers that
--    are new or changed, DROP TRIGGER IF EXISTS … then CREATE). New in V3:
--    question_revisions_require_change, question_embeddings_guard_delete,
--    background_jobs_insert_check, and the functions listed in §1.1.
--    Then run the "Privileges" section, including its verification DO block.

-- 5. Verify
SELECT * FROM find_stale_question_hashes();           -- must be empty
COMMIT;
```

**In-flight jobs.** Running V2 leases remain valid under V3. The only change is that once
expired they can no longer be heartbeated or completed. Workers must already handle
`MQ002`. Deploy the V3 worker code, which calls `cancel_background_job` and the correction
functions instead of UPDATEs, **before** step 4. Otherwise the old code gets `42501`.

**Compatibility.** Everything used here is available in PostgreSQL 14+:
- `xid8` and `pg_current_xact_id()`, PG13+;
- `gen_random_uuid()` in core, PG13+;
- transition tables, constraint triggers with `WHEN`, and `SET` clauses on functions;
- pgvector 0.5+ for HNSW;
- pgcrypto `digest`.

Only PostgreSQL 17.5 was used to execute it.

---

## 9. Test cases

Every required case is in [`test_schema_v3.sql`](../../db/tests/test_schema_v3.sql). Required cases → test names:

| Required case | Test(s) | Expected |
|---|---|---|
| Expired worker attempting to heartbeat | `expired worker cannot heartbeat` (real 300 ms lease + `pg_sleep(0.5)`) | `MQ002` |
| Expired worker attempting to complete | `expired worker cannot complete` | `MQ002` |
| Expired worker attempting to fail | `expired worker cannot fail the job` (+ cancel) | `MQ002` |
| Stale worker modifying a reclaimed job | `stale worker-1 cannot heartbeat / complete / fail the reclaimed job`, `stale worker-1 side effects rolled back`, `stale token presented on a direct UPDATE` | `MQ002` |
| Standalone revision insertion | `standalone revision insertion is rejected at commit` | `MQ004` |
| Content change without a valid revision | `content change without a valid revision is rejected at commit`, `revision written after the change is rejected` | `MQ004` |
| Logical correction causing multiple version increments | `one logical change = exactly one version increment and one revision`, `a logical correction causes exactly one version increment`, `two revisions for one change are rejected`, `applied correction cannot be applied twice`, `no_change leaves no revision and no version increment` | +1 / `23505` / `MQ004` |
| Modifying approved correction metadata | `approved correction metadata (decided_by / decided_at backdating) cannot be modified, even by owner`, `approved -> rejected is not a valid transition`, `approved -> applied cannot smuggle a decision change`, `approved correction cannot be re-approved` | `MQ003` / `MQ004` |
| Modifying rejected correction metadata | `rejected correction metadata (decision_note) cannot be modified`, `rejected correction cannot be re-approved / re-decided` | `MQ003` / `MQ004` |
| Application role directly updating `background_jobs` | `mcq_app cannot UPDATE background_jobs directly`, `… mark a job succeeded directly`, `… insert a job that is already running`, `… DELETE jobs` | `42501` |
| Application role deleting historical embeddings | `mcq_app cannot delete historical embeddings` (+ `owner can still purge`) | `42501` |
| Cross-question applied revision assignment | `cross-question applied revision assignment is rejected` | `23503` |

Deferred checks are made observable inside a test with `SET CONSTRAINTS ALL IMMEDIATE`,
which evaluates exactly what COMMIT would. Run with psql on a fresh database after the
roles and schema scripts (`psql -d mcq_test -f db/tests/test_schema_v3.sql`). The final
block raises an error if any test failed.

---

## 10. Final verification and remaining risks

**Checked by execution (PostgreSQL 17.5, PGlite)**
- The schema installs as `mcq_owner`, with all 11 tables owned by it and the privilege
  self-check passing.
- Every function, trigger and constraint referenced exists. The full workflow
  (ingest → validate → decide → apply → embed → retire → generate with references → jobs)
  runs **as `mcq_app`**, which proves its privileges are sufficient.
- Trigger order and transaction behaviour: BEFORE triggers run before FK checks (forged links
  fail with `MQ004`, not FK errors); deferred checks fire at commit; definer triggers insert
  corrections without `mcq_app` INSERT; cascades pass the embedding delete guard.
- Fencing: expired and stale tokens are rejected by every lease function and by direct
  UPDATE, and a stale worker's own writes roll back.

**Requires runtime testing before production**
1. **Real concurrency.** PGlite has one connection, so lock waits, `SKIP LOCKED` between
   claimers, recovery racing `complete`, and two embedders racing were reasoned through but
   not executed. Use two or more psycopg sessions with `pg_sleep` against the target server.
2. **Versions.** PostgreSQL 14/15/16 and the deployed pgvector version.
3. **The V2→V3 migration** in §8, on real data.
4. **Performance.** Per-row guards, `jsonb_changed_keys` (`to_jsonb` of the row) on job and
   correction updates, and bulk ingestion throughput.
5. **Clock.** Leases depend on the database server clock. A large backward or forward step
   (NTP correction) shortens or lengthens leases. Keep leases comfortably longer than
   heartbeat intervals (for example 5 min lease, 1 min heartbeat).

**Limits that cannot be solved inside the schema**
- Superusers and `mcq_owner` sessions can disable triggers or change grants. Immutability
  against them needs operational controls (limited membership in `mcq_owner`, audit logging).
- `mcq_app` can read `lease_token` (it has SELECT on `background_jobs`), so a malicious
  application process could complete another worker's job. The token prevents **mistakes**,
  not malice from a fully trusted role. If that matters, split `mcq_app` into API and worker
  roles and expose jobs to the API through a view without `lease_token`.
- `decided_by`, `applied_by` and `changed_by` are identities asserted by the application.
- A content change that is reverted within the same transaction still increases the version
  (from V2).
- Remaining V2 limitations are unchanged: one hash across content types, generated
  questions cannot be RAG sources, the vector(768) assumption, and the MedMCQA test split
  having no answer key.
