-- =============================================================================
-- Medical MCQ Validation and RAG Generation System
-- PostgreSQL schema, V2
--
-- V2 hardens V1 (db/archive/schema_v1.sql). Design notes: docs/database/schema_v2.md
--
-- Requires: PostgreSQL 14+, pgvector 0.5+ (HNSW), pgcrypto.
-- Run in a single transaction:  psql -v ON_ERROR_STOP=1 -1 -f db/archive/schema_v2.sql
--
-- Tables (11 = V1's 10 + question_corrections):
--   1. subjects                        (unchanged)
--   2. topics                          (unchanged)
--   3. generation_requests             (unchanged)
--   4. questions                       + content_version, content_xact_id; hash maintained by DB
--   5. question_options                options changes re-hash their question
--   6. validation_results              immutable; review columns moved out
--   7. question_revisions              immutable; full snapshot captured by DB
--   8. question_corrections            NEW: approval / application workflow
--   9. question_embeddings             versioned; history kept; one active per key
--  10. generated_question_references   immutable; source version recorded
--  11. background_jobs                 lease token, lease expiry, heartbeat
--
-- Custom SQLSTATEs raised by this schema (stable, for application handling):
--   MQ001  stale content: version/hash does not match the question
--   MQ002  job lease lost or not owned by caller
--   MQ003  attempt to modify or delete an immutable record
--   MQ004  invalid state transition
-- =============================================================================

CREATE EXTENSION IF NOT EXISTS vector;
CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- -----------------------------------------------------------------------------
-- Shared trigger functions
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION set_updated_at()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    NEW.updated_at := now();
    RETURN NEW;
END;
$$;

-- Audit tables: reject UPDATE, DELETE and TRUNCATE.
CREATE OR REPLACE FUNCTION forbid_modification()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION '% on % is not allowed: rows are immutable audit records',
        TG_OP, TG_TABLE_NAME
        USING ERRCODE = 'MQ003';
END;
$$;

-- =============================================================================
-- 1. subjects  (unchanged from V1)
-- =============================================================================
CREATE TABLE subjects (
    subject_id   BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name         TEXT NOT NULL,
    created_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT subjects_name_not_blank CHECK (btrim(name) <> ''),
    CONSTRAINT subjects_name_key UNIQUE (name)
);

-- =============================================================================
-- 2. topics  (unchanged from V1)
-- =============================================================================
CREATE TABLE topics (
    topic_id     BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    subject_id   BIGINT NOT NULL REFERENCES subjects (subject_id) ON DELETE RESTRICT,
    name         TEXT NOT NULL,
    created_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT topics_name_not_blank CHECK (btrim(name) <> ''),
    CONSTRAINT topics_subject_name_key UNIQUE (subject_id, name),
    CONSTRAINT topics_topic_subject_key UNIQUE (topic_id, subject_id)
);

-- =============================================================================
-- 3. generation_requests  (unchanged from V1)
-- =============================================================================
CREATE TABLE generation_requests (
    generation_request_id  BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    subject_id             BIGINT REFERENCES subjects (subject_id) ON DELETE RESTRICT,
    topic_id               BIGINT,
    difficulty             TEXT,
    requested_count        INTEGER NOT NULL DEFAULT 1,
    query_text             TEXT,
    model_name             TEXT NOT NULL,
    embedding_model_name   TEXT NOT NULL,
    retrieval_params       JSONB NOT NULL DEFAULT '{}'::jsonb,
    status                 TEXT NOT NULL DEFAULT 'pending',
    error_message          TEXT,
    requested_by           TEXT,
    created_at             TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at             TIMESTAMPTZ NOT NULL DEFAULT now(),
    completed_at           TIMESTAMPTZ,
    CONSTRAINT generation_requests_difficulty_check
        CHECK (difficulty IS NULL OR difficulty IN ('easy', 'medium', 'hard')),
    CONSTRAINT generation_requests_count_check
        CHECK (requested_count BETWEEN 1 AND 100),
    CONSTRAINT generation_requests_status_check
        CHECK (status IN ('pending', 'running', 'completed', 'failed', 'cancelled')),
    CONSTRAINT generation_requests_completed_at_check
        CHECK ((status IN ('completed', 'failed', 'cancelled')) = (completed_at IS NOT NULL)),
    CONSTRAINT generation_requests_topic_fk
        FOREIGN KEY (topic_id, subject_id) REFERENCES topics (topic_id, subject_id)
        ON DELETE RESTRICT
);

CREATE TRIGGER generation_requests_set_updated_at
    BEFORE UPDATE ON generation_requests
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- =============================================================================
-- 4. questions
-- V2: content_hash / content_version / content_xact_id are owned by the
-- database. Values supplied by the application are overwritten.
-- =============================================================================
CREATE TABLE questions (
    question_id            BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    source_type            TEXT NOT NULL,
    external_id            TEXT,
    dataset_split          TEXT,
    -- V2: RESTRICT (was SET NULL) so generation lineage cannot be lost.
    generation_request_id  BIGINT REFERENCES generation_requests (generation_request_id)
                               ON DELETE RESTRICT,
    question_text          TEXT NOT NULL,
    explanation            TEXT,
    choice_type            TEXT NOT NULL DEFAULT 'single',
    subject_id             BIGINT NOT NULL REFERENCES subjects (subject_id) ON DELETE RESTRICT,
    topic_id               BIGINT,
    difficulty             TEXT,
    status                 TEXT NOT NULL DEFAULT 'pending_validation',
    -- SHA-256 hex of the canonical serialisation (see question_content_serialization).
    content_hash           CHAR(64) NOT NULL,
    -- V2: starts at 1, +1 once per transaction that changes the hashed content.
    content_version        INTEGER NOT NULL DEFAULT 1,
    -- V2: transaction that last changed the content (makes the bump once-per-transaction).
    content_xact_id        XID8 NOT NULL,
    created_at             TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at             TIMESTAMPTZ NOT NULL DEFAULT now(),

    CONSTRAINT questions_source_type_check
        CHECK (source_type IN ('medmcqa', 'generated', 'manual')),
    CONSTRAINT questions_external_id_check
        CHECK (source_type <> 'medmcqa' OR external_id IS NOT NULL),
    CONSTRAINT questions_dataset_split_check
        CHECK (dataset_split IS NULL OR dataset_split IN ('train', 'validation', 'test')),
    -- V2: generated questions must name their generation request (lineage).
    CONSTRAINT questions_generation_request_check
        CHECK ((generation_request_id IS NOT NULL) = (source_type = 'generated')),
    CONSTRAINT questions_text_not_blank
        CHECK (btrim(question_text) <> ''),
    CONSTRAINT questions_choice_type_check
        CHECK (choice_type IN ('single', 'multi')),
    CONSTRAINT questions_difficulty_check
        CHECK (difficulty IS NULL OR difficulty IN ('easy', 'medium', 'hard')),
    -- V2: 'archived' replaces hard deletes for questions that carry history.
    CONSTRAINT questions_status_check
        CHECK (status IN ('pending_validation', 'validated', 'flagged',
                          'corrected', 'rejected', 'archived')),
    CONSTRAINT questions_content_hash_format
        CHECK (content_hash ~ '^[0-9a-f]{64}$'),
    CONSTRAINT questions_content_version_check
        CHECK (content_version >= 1),
    CONSTRAINT questions_topic_fk
        FOREIGN KEY (topic_id, subject_id) REFERENCES topics (topic_id, subject_id)
        ON DELETE RESTRICT
);

CREATE UNIQUE INDEX questions_source_external_id_key
    ON questions (source_type, external_id)
    WHERE external_id IS NOT NULL;
CREATE INDEX questions_subject_topic_idx  ON questions (subject_id, topic_id);
CREATE INDEX questions_difficulty_idx     ON questions (difficulty) WHERE difficulty IS NOT NULL;
CREATE INDEX questions_status_idx         ON questions (status);
CREATE INDEX questions_generation_request_idx
    ON questions (generation_request_id) WHERE generation_request_id IS NOT NULL;

CREATE TRIGGER questions_set_updated_at
    BEFORE UPDATE ON questions
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- =============================================================================
-- 5. question_options  (columns unchanged from V1)
-- =============================================================================
CREATE TABLE question_options (
    option_id      BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    question_id    BIGINT NOT NULL REFERENCES questions (question_id) ON DELETE CASCADE,
    option_label   CHAR(1) NOT NULL,
    option_text    TEXT NOT NULL,
    is_correct     BOOLEAN NOT NULL DEFAULT false,
    created_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT question_options_label_check CHECK (option_label IN ('A', 'B', 'C', 'D')),
    CONSTRAINT question_options_text_not_blank CHECK (btrim(option_text) <> ''),
    CONSTRAINT question_options_question_label_key UNIQUE (question_id, option_label)
);

CREATE TRIGGER question_options_set_updated_at
    BEFORE UPDATE ON question_options
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- -----------------------------------------------------------------------------
-- Content hashing (pgcrypto)
--
-- Canonical serialisation, UTF-8, every field length-prefixed so no value can
-- be confused with a separator:
--
--   mcq-content/v1\n
--   question_text:<bytes>:<value>\n
--   explanation:<bytes>:<value>\n            (NULL is encoded as  explanation:-1:\n)
--   choice_type:<bytes>:<value>\n
--   option.A.text:<bytes>:<value>\n
--   option.A.is_correct:<bytes>:true|false\n
--   ... options B, C, D in label order (byte order, COLLATE "C")
--
-- <bytes> is the UTF-8 byte length of <value>. Text is hashed exactly as
-- stored (no trimming or Unicode normalisation).
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION mcq_hash_field(p_name TEXT, p_value TEXT)
RETURNS TEXT
LANGUAGE sql
STABLE
AS $$
    SELECT p_name || ':'
        || coalesce(octet_length(convert_to(p_value, 'UTF8'))::text, '-1') || ':'
        || coalesce(p_value, '') || E'\n';
$$;

CREATE OR REPLACE FUNCTION question_content_serialization(
    p_question_text TEXT,
    p_explanation   TEXT,
    p_choice_type   TEXT,
    p_question_id   BIGINT)
RETURNS TEXT
LANGUAGE sql
STABLE
AS $$
    SELECT 'mcq-content/v1' || E'\n'
        || mcq_hash_field('question_text', p_question_text)
        || mcq_hash_field('explanation',   p_explanation)
        || mcq_hash_field('choice_type',   p_choice_type)
        || coalesce((
               SELECT string_agg(
                          mcq_hash_field('option.' || o.option_label || '.text', o.option_text)
                       || mcq_hash_field('option.' || o.option_label || '.is_correct',
                                         CASE WHEN o.is_correct THEN 'true' ELSE 'false' END),
                          '' ORDER BY o.option_label COLLATE "C")
               FROM question_options o
               WHERE o.question_id = p_question_id), '');
$$;

CREATE OR REPLACE FUNCTION compute_question_content_hash(
    p_question_text TEXT,
    p_explanation   TEXT,
    p_choice_type   TEXT,
    p_question_id   BIGINT)
RETURNS CHAR(64)
LANGUAGE sql
STABLE
AS $$
    SELECT encode(digest(convert_to(
               question_content_serialization(p_question_text, p_explanation,
                                              p_choice_type, p_question_id),
               'UTF8'), 'sha256'), 'hex');
$$;

-- Audit helper: questions whose stored hash does not match a recomputation.
-- Should always return no rows; anything returned means triggers were bypassed.
CREATE OR REPLACE FUNCTION find_stale_question_hashes()
RETURNS TABLE (question_id BIGINT, stored_hash CHAR(64), computed_hash CHAR(64))
LANGUAGE sql
STABLE
AS $$
    SELECT q.question_id, q.content_hash,
           compute_question_content_hash(q.question_text, q.explanation,
                                         q.choice_type, q.question_id)
    FROM questions q
    WHERE q.content_hash <> compute_question_content_hash(q.question_text, q.explanation,
                                                          q.choice_type, q.question_id);
$$;

-- Snapshot of a question's options, used by revisions.
CREATE OR REPLACE FUNCTION question_options_snapshot(p_question_id BIGINT)
RETURNS JSONB
LANGUAGE sql
STABLE
AS $$
    SELECT coalesce(jsonb_agg(jsonb_build_object(
               'label', o.option_label,
               'text', o.option_text,
               'is_correct', o.is_correct)
           ORDER BY o.option_label COLLATE "C"), '[]'::jsonb)
    FROM question_options o
    WHERE o.question_id = p_question_id;
$$;

-- BEFORE INSERT OR UPDATE on questions: the database owns the hash and version.
CREATE OR REPLACE FUNCTION questions_maintain_content()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    v_hash CHAR(64);
BEGIN
    v_hash := compute_question_content_hash(NEW.question_text, NEW.explanation,
                                            NEW.choice_type, NEW.question_id);

    IF TG_OP = 'INSERT' THEN
        NEW.content_hash    := v_hash;
        NEW.content_version := 1;
        NEW.content_xact_id := pg_current_xact_id();
        RETURN NEW;
    END IF;

    IF NEW.source_type IS DISTINCT FROM OLD.source_type THEN
        RAISE EXCEPTION 'questions.source_type cannot be changed (question %)', OLD.question_id
            USING ERRCODE = 'MQ004';
    END IF;

    IF v_hash IS DISTINCT FROM OLD.content_hash THEN
        IF OLD.content_xact_id = pg_current_xact_id() THEN
            NEW.content_version := OLD.content_version;       -- already bumped in this txn
        ELSE
            NEW.content_version := OLD.content_version + 1;
        END IF;
        NEW.content_xact_id := pg_current_xact_id();
    ELSE
        NEW.content_version := OLD.content_version;
        NEW.content_xact_id := OLD.content_xact_id;
    END IF;
    NEW.content_hash := v_hash;
    RETURN NEW;
END;
$$;

CREATE TRIGGER questions_maintain_content
    BEFORE INSERT OR UPDATE ON questions
    FOR EACH ROW EXECUTE FUNCTION questions_maintain_content();

-- Option changes re-hash their question: a no-op UPDATE on the parent fires
-- questions_maintain_content, which recomputes from the current options.
-- Statement-level with transition tables: one parent touch per question per
-- statement, however many option rows changed.
CREATE OR REPLACE FUNCTION question_options_rehash_questions()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        UPDATE questions q SET content_hash = q.content_hash
        WHERE q.question_id IN (SELECT DISTINCT question_id FROM new_rows);
    ELSIF TG_OP = 'UPDATE' THEN
        UPDATE questions q SET content_hash = q.content_hash
        WHERE q.question_id IN (SELECT question_id FROM new_rows
                                UNION SELECT question_id FROM old_rows);
    ELSE
        UPDATE questions q SET content_hash = q.content_hash
        WHERE q.question_id IN (SELECT DISTINCT question_id FROM old_rows);
    END IF;
    RETURN NULL;
END;
$$;

CREATE TRIGGER question_options_rehash_ins
    AFTER INSERT ON question_options
    REFERENCING NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION question_options_rehash_questions();
CREATE TRIGGER question_options_rehash_upd
    AFTER UPDATE ON question_options
    REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION question_options_rehash_questions();
CREATE TRIGGER question_options_rehash_del
    AFTER DELETE ON question_options
    REFERENCING OLD TABLE AS old_rows
    FOR EACH STATEMENT EXECUTE FUNCTION question_options_rehash_questions();

-- Options cannot be moved between questions (would desynchronise two hashes
-- and two revision histories at once).
CREATE OR REPLACE FUNCTION question_options_freeze_parent()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.question_id IS DISTINCT FROM OLD.question_id THEN
        RAISE EXCEPTION 'question_options.question_id cannot be changed (option %)', OLD.option_id
            USING ERRCODE = 'MQ004';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER question_options_freeze_parent
    BEFORE UPDATE ON question_options
    FOR EACH ROW EXECUTE FUNCTION question_options_freeze_parent();

-- TRUNCATE skips row triggers, so it would bypass re-hashing and the option-set check.
CREATE TRIGGER question_options_no_truncate
    BEFORE TRUNCATE ON question_options
    FOR EACH STATEMENT EXECUTE FUNCTION forbid_modification();

-- Option-set integrity (from V1, unchanged): exactly 4 options, >= 1 correct,
-- exactly 1 correct for 'single'; checked at COMMIT.
CREATE OR REPLACE FUNCTION check_question_option_set(p_question_id BIGINT)
RETURNS void
LANGUAGE plpgsql
AS $$
DECLARE
    v_choice_type   TEXT;
    v_option_count  INTEGER;
    v_correct_count INTEGER;
BEGIN
    SELECT choice_type INTO v_choice_type
    FROM questions WHERE question_id = p_question_id;

    IF NOT FOUND THEN
        RETURN;
    END IF;

    SELECT count(*), count(*) FILTER (WHERE is_correct)
    INTO v_option_count, v_correct_count
    FROM question_options WHERE question_id = p_question_id;

    IF v_option_count <> 4 THEN
        RAISE EXCEPTION 'question % must have exactly 4 options, found %',
            p_question_id, v_option_count
            USING ERRCODE = 'check_violation';
    END IF;

    IF v_correct_count = 0 THEN
        RAISE EXCEPTION 'question % has no correct option', p_question_id
            USING ERRCODE = 'check_violation';
    END IF;

    IF v_choice_type = 'single' AND v_correct_count <> 1 THEN
        RAISE EXCEPTION 'single-choice question % must have exactly 1 correct option, found %',
            p_question_id, v_correct_count
            USING ERRCODE = 'check_violation';
    END IF;
END;
$$;

CREATE OR REPLACE FUNCTION trg_check_options_from_options()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF TG_OP IN ('UPDATE', 'DELETE') THEN
        PERFORM check_question_option_set(OLD.question_id);
    END IF;
    IF TG_OP = 'INSERT' THEN
        PERFORM check_question_option_set(NEW.question_id);
    END IF;
    RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION trg_check_options_from_question()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    PERFORM check_question_option_set(NEW.question_id);
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER question_options_set_check
    AFTER INSERT OR UPDATE OR DELETE ON question_options
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION trg_check_options_from_options();

CREATE CONSTRAINT TRIGGER questions_option_set_check
    AFTER INSERT OR UPDATE OF choice_type ON questions
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION trg_check_options_from_question();

-- =============================================================================
-- 6. validation_results
-- V2: immutable. Records which content version was validated. The review /
-- approval columns (correction_status, reviewed_by, reviewed_at) moved to
-- question_corrections.
-- =============================================================================
CREATE TABLE validation_results (
    validation_id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    -- V2: RESTRICT (was CASCADE) so deleting a question cannot erase its audit trail.
    question_id                BIGINT NOT NULL REFERENCES questions (question_id) ON DELETE RESTRICT,
    validated_content_version  INTEGER NOT NULL,
    validated_content_hash     CHAR(64) NOT NULL,
    model_name                 TEXT NOT NULL,
    prompt_version             TEXT NOT NULL,
    validation_status          TEXT NOT NULL,
    is_answer_correct          BOOLEAN,
    suggested_correct_option   CHAR(1),
    confidence                 NUMERIC(4, 3),
    suggested_corrections      JSONB,
    validation_details         JSONB NOT NULL DEFAULT '{}'::jsonb,
    created_at                 TIMESTAMPTZ NOT NULL DEFAULT now(),

    CONSTRAINT validation_results_status_check
        CHECK (validation_status IN ('valid', 'invalid', 'needs_review', 'error')),
    CONSTRAINT validation_results_suggested_option_check
        CHECK (suggested_correct_option IS NULL
               OR suggested_correct_option IN ('A', 'B', 'C', 'D')),
    CONSTRAINT validation_results_confidence_check
        CHECK (confidence IS NULL OR confidence BETWEEN 0 AND 1),
    CONSTRAINT validation_results_suggestions_object
        CHECK (suggested_corrections IS NULL OR jsonb_typeof(suggested_corrections) = 'object'),
    CONSTRAINT validation_results_content_version_check
        CHECK (validated_content_version >= 1),
    CONSTRAINT validation_results_content_hash_format
        CHECK (validated_content_hash ~ '^[0-9a-f]{64}$'),
    -- Target for composite FKs proving a child row belongs to the same question.
    CONSTRAINT validation_results_id_question_key UNIQUE (validation_id, question_id)
);

CREATE INDEX validation_results_question_created_idx
    ON validation_results (question_id, created_at DESC);

-- =============================================================================
-- 7. question_revisions
-- V2: immutable; the previous state (including options) is captured by the
-- database, not supplied by the application.
-- =============================================================================
CREATE TABLE question_revisions (
    revision_id               BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    question_id               BIGINT NOT NULL REFERENCES questions (question_id) ON DELETE RESTRICT,
    revision_number           INTEGER NOT NULL,
    validation_id             BIGINT,
    correction_id             BIGINT,     -- FK added after question_corrections exists
    previous_content_version  INTEGER NOT NULL,
    previous_content_hash     CHAR(64) NOT NULL,
    previous_question_text    TEXT NOT NULL,
    previous_explanation      TEXT,
    previous_choice_type      TEXT NOT NULL,
    previous_subject_id       BIGINT NOT NULL,
    previous_topic_id         BIGINT,
    previous_difficulty       TEXT,
    previous_status           TEXT NOT NULL,
    previous_options          JSONB NOT NULL,
    change_reason             TEXT NOT NULL,
    changed_by                TEXT NOT NULL,
    created_at                TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT question_revisions_number_check CHECK (revision_number >= 1),
    CONSTRAINT question_revisions_question_number_key UNIQUE (question_id, revision_number),
    CONSTRAINT question_revisions_reason_not_blank CHECK (btrim(change_reason) <> ''),
    CONSTRAINT question_revisions_changed_by_not_blank CHECK (btrim(changed_by) <> ''),
    CONSTRAINT question_revisions_options_array CHECK (jsonb_typeof(previous_options) = 'array'),
    -- The validation must be about the same question.
    CONSTRAINT question_revisions_validation_fk
        FOREIGN KEY (validation_id, question_id)
        REFERENCES validation_results (validation_id, question_id) ON DELETE RESTRICT,
    CONSTRAINT question_revisions_id_correction_key UNIQUE (revision_id, correction_id)
);

CREATE INDEX question_revisions_validation_idx
    ON question_revisions (validation_id) WHERE validation_id IS NOT NULL;
CREATE INDEX question_revisions_version_idx
    ON question_revisions (question_id, previous_content_version);

-- =============================================================================
-- 8. question_corrections  (NEW in V2)
-- Approval and application state of an LLM-suggested correction, separated
-- from the immutable validation result that suggested it.
--   pending -> approved | rejected | superseded
--   approved -> applied | rejected | superseded
--   applied, rejected, superseded are terminal.
-- =============================================================================

-- Allowed shape of proposed_changes:
--   {"question_text": "...", "explanation": "..." | null,
--    "correct_option": "A".."D", "options": {"B": "new text", ...}}
-- At least one key; no other keys.
CREATE OR REPLACE FUNCTION is_valid_correction_changes(p JSONB)
RETURNS BOOLEAN
LANGUAGE plpgsql
IMMUTABLE
AS $$
BEGIN
    IF p IS NULL OR jsonb_typeof(p) <> 'object' OR p = '{}'::jsonb THEN
        RETURN false;
    END IF;
    IF EXISTS (SELECT 1 FROM jsonb_object_keys(p) k
               WHERE k NOT IN ('question_text', 'explanation', 'correct_option', 'options')) THEN
        RETURN false;
    END IF;
    IF p ? 'question_text' AND (jsonb_typeof(p -> 'question_text') <> 'string'
                                OR btrim(p ->> 'question_text') = '') THEN
        RETURN false;
    END IF;
    IF p ? 'explanation' AND jsonb_typeof(p -> 'explanation') NOT IN ('string', 'null') THEN
        RETURN false;
    END IF;
    IF p ? 'correct_option' AND (jsonb_typeof(p -> 'correct_option') <> 'string'
                                 OR (p ->> 'correct_option') NOT IN ('A', 'B', 'C', 'D')) THEN
        RETURN false;
    END IF;
    IF p ? 'options' THEN
        IF jsonb_typeof(p -> 'options') <> 'object' OR p -> 'options' = '{}'::jsonb THEN
            RETURN false;
        END IF;
        IF EXISTS (SELECT 1 FROM jsonb_each(p -> 'options') e
                   WHERE e.key NOT IN ('A', 'B', 'C', 'D')
                      OR jsonb_typeof(e.value) <> 'string'
                      OR btrim(e.value #>> '{}') = '') THEN
            RETURN false;
        END IF;
    END IF;
    RETURN true;
END;
$$;

CREATE TABLE question_corrections (
    correction_id            BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    question_id              BIGINT NOT NULL REFERENCES questions (question_id) ON DELETE RESTRICT,
    validation_id            BIGINT NOT NULL,
    -- Content version the suggestion was made against (copied from the validation).
    base_content_version     INTEGER NOT NULL,
    proposed_changes         JSONB NOT NULL,
    status                   TEXT NOT NULL DEFAULT 'pending',
    decided_by               TEXT,
    decided_at               TIMESTAMPTZ,
    decision_note            TEXT,
    applied_revision_id      BIGINT,
    applied_by               TEXT,
    applied_at               TIMESTAMPTZ,
    applied_content_version  INTEGER,
    created_at               TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at               TIMESTAMPTZ NOT NULL DEFAULT now(),

    CONSTRAINT question_corrections_status_check
        CHECK (status IN ('pending', 'approved', 'rejected', 'applied', 'superseded')),
    CONSTRAINT question_corrections_changes_check
        CHECK (is_valid_correction_changes(proposed_changes)),
    CONSTRAINT question_corrections_decision_check
        CHECK ((status = 'pending') = (decided_at IS NULL)
               AND (status = 'pending') = (decided_by IS NULL)),
    CONSTRAINT question_corrections_applied_check
        CHECK ((status = 'applied') = (applied_revision_id IS NOT NULL)
               AND (status = 'applied') = (applied_by IS NOT NULL)
               AND (status = 'applied') = (applied_at IS NOT NULL)
               AND (status = 'applied') = (applied_content_version IS NOT NULL)),
    -- One correction workflow per validation result.
    CONSTRAINT question_corrections_validation_key UNIQUE (validation_id),
    -- The validation must be about the same question.
    CONSTRAINT question_corrections_validation_fk
        FOREIGN KEY (validation_id, question_id)
        REFERENCES validation_results (validation_id, question_id) ON DELETE RESTRICT,
    CONSTRAINT question_corrections_id_question_key UNIQUE (correction_id, question_id),
    -- The applied revision must have been created for this correction.
    CONSTRAINT question_corrections_applied_revision_fk
        FOREIGN KEY (applied_revision_id, correction_id)
        REFERENCES question_revisions (revision_id, correction_id) ON DELETE RESTRICT
);

-- Review queue.
CREATE INDEX question_corrections_open_idx
    ON question_corrections (status, created_at)
    WHERE status IN ('pending', 'approved');
CREATE INDEX question_corrections_question_idx
    ON question_corrections (question_id, created_at DESC);

-- Revision -> correction FK (deferred from table creation because of the cycle).
ALTER TABLE question_revisions
    ADD CONSTRAINT question_revisions_correction_fk
        FOREIGN KEY (correction_id, question_id)
        REFERENCES question_corrections (correction_id, question_id) ON DELETE RESTRICT;

CREATE TRIGGER question_corrections_set_updated_at
    BEFORE UPDATE ON question_corrections
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- -----------------------------------------------------------------------------
-- Content-version reference check used by validation_results and
-- generated_question_references: a recorded (version, hash) must be the
-- question's current content or a version preserved in question_revisions.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION assert_question_content_version(
    p_question_id BIGINT,
    p_version     INTEGER,
    p_hash        TEXT)
RETURNS void
LANGUAGE plpgsql
AS $$
DECLARE
    v_cur_version INTEGER;
    v_cur_hash    TEXT;
    v_old_hash    TEXT;
BEGIN
    SELECT content_version, content_hash INTO v_cur_version, v_cur_hash
    FROM questions WHERE question_id = p_question_id;
    IF NOT FOUND THEN
        RETURN;  -- the foreign key reports the missing question
    END IF;

    IF p_version = v_cur_version THEN
        IF p_hash IS DISTINCT FROM v_cur_hash THEN
            RAISE EXCEPTION 'question % version % has hash %, not %',
                p_question_id, p_version, v_cur_hash, p_hash
                USING ERRCODE = 'MQ001';
        END IF;
    ELSIF p_version BETWEEN 1 AND v_cur_version - 1 THEN
        SELECT previous_content_hash INTO v_old_hash
        FROM question_revisions
        WHERE question_id = p_question_id AND previous_content_version = p_version
        LIMIT 1;
        IF v_old_hash IS DISTINCT FROM p_hash THEN
            RAISE EXCEPTION 'question % version % is not a recorded version with hash %',
                p_question_id, p_version, p_hash
                USING ERRCODE = 'MQ001';
        END IF;
    ELSE
        RAISE EXCEPTION 'question % has no content version % (current is %)',
            p_question_id, p_version, v_cur_version
            USING ERRCODE = 'MQ001';
    END IF;
END;
$$;

-- validation_results: verify the validated version, then open a correction
-- workflow if the LLM suggested a usable change.
CREATE OR REPLACE FUNCTION validation_results_before_insert()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    PERFORM assert_question_content_version(NEW.question_id,
                                            NEW.validated_content_version,
                                            NEW.validated_content_hash);
    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION validation_results_open_correction()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    v_changes JSONB;
BEGIN
    IF NEW.validation_status = 'error' THEN
        RETURN NULL;
    END IF;

    SELECT coalesce(jsonb_object_agg(key, value), '{}'::jsonb) INTO v_changes
    FROM jsonb_each(coalesce(NEW.suggested_corrections, '{}'::jsonb))
    WHERE key IN ('question_text', 'explanation', 'options');

    IF NEW.suggested_correct_option IS NOT NULL AND NEW.is_answer_correct IS DISTINCT FROM true THEN
        v_changes := v_changes || jsonb_build_object('correct_option', NEW.suggested_correct_option);
    END IF;

    -- Malformed suggestions stay visible in validation_results but do not
    -- enter the approval workflow.
    IF is_valid_correction_changes(v_changes) THEN
        INSERT INTO question_corrections (question_id, validation_id, base_content_version,
                                          proposed_changes)
        VALUES (NEW.question_id, NEW.validation_id, NEW.validated_content_version, v_changes);
    END IF;
    RETURN NULL;
END;
$$;

CREATE TRIGGER validation_results_before_insert
    BEFORE INSERT ON validation_results
    FOR EACH ROW EXECUTE FUNCTION validation_results_before_insert();
CREATE TRIGGER validation_results_open_correction
    AFTER INSERT ON validation_results
    FOR EACH ROW EXECUTE FUNCTION validation_results_open_correction();
CREATE TRIGGER validation_results_immutable
    BEFORE UPDATE OR DELETE ON validation_results
    FOR EACH ROW EXECUTE FUNCTION forbid_modification();
CREATE TRIGGER validation_results_no_truncate
    BEFORE TRUNCATE ON validation_results
    FOR EACH STATEMENT EXECUTE FUNCTION forbid_modification();

-- question_corrections: insert as pending only; enforce the state machine.
CREATE OR REPLACE FUNCTION question_corrections_guard()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'question_corrections rows cannot be deleted (correction %)', OLD.correction_id
            USING ERRCODE = 'MQ003';
    END IF;

    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'pending' THEN
            RAISE EXCEPTION 'corrections must be created as pending' USING ERRCODE = 'MQ004';
        END IF;
        SELECT validated_content_version INTO NEW.base_content_version
        FROM validation_results WHERE validation_id = NEW.validation_id;
        RETURN NEW;
    END IF;

    -- UPDATE
    IF NEW.question_id <> OLD.question_id OR NEW.validation_id <> OLD.validation_id
       OR NEW.base_content_version <> OLD.base_content_version
       OR NEW.created_at <> OLD.created_at THEN
        RAISE EXCEPTION 'identity columns of correction % cannot change', OLD.correction_id
            USING ERRCODE = 'MQ003';
    END IF;

    IF OLD.status IN ('applied', 'rejected', 'superseded') THEN
        RAISE EXCEPTION 'correction % is %, which is final', OLD.correction_id, OLD.status
            USING ERRCODE = 'MQ003';
    END IF;

    IF NEW.proposed_changes IS DISTINCT FROM OLD.proposed_changes AND OLD.status <> 'pending' THEN
        RAISE EXCEPTION 'proposed changes of correction % can only be edited while pending',
            OLD.correction_id USING ERRCODE = 'MQ004';
    END IF;

    IF NEW.status <> OLD.status AND NOT (
           (OLD.status = 'pending'  AND NEW.status IN ('approved', 'rejected', 'superseded'))
        OR (OLD.status = 'approved' AND NEW.status IN ('applied', 'rejected', 'superseded'))) THEN
        RAISE EXCEPTION 'correction % cannot go from % to %', OLD.correction_id, OLD.status, NEW.status
            USING ERRCODE = 'MQ004';
    END IF;

    IF OLD.status = 'approved' AND (NEW.decided_by IS DISTINCT FROM OLD.decided_by
                                    OR NEW.decided_at IS DISTINCT FROM OLD.decided_at)
       AND NEW.status = 'applied' THEN
        RAISE EXCEPTION 'applying correction % cannot rewrite its approval', OLD.correction_id
            USING ERRCODE = 'MQ003';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER question_corrections_guard
    BEFORE INSERT OR UPDATE OR DELETE ON question_corrections
    FOR EACH ROW EXECUTE FUNCTION question_corrections_guard();
CREATE TRIGGER question_corrections_no_truncate
    BEFORE TRUNCATE ON question_corrections
    FOR EACH STATEMENT EXECUTE FUNCTION forbid_modification();

-- question_revisions: the database writes the snapshot. Whatever the
-- application passes in previous_* is overwritten with the question's
-- current committed-or-own-transaction state, under a row lock.
CREATE OR REPLACE FUNCTION question_revisions_before_insert()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    q questions%ROWTYPE;
BEGIN
    SELECT * INTO q FROM questions WHERE question_id = NEW.question_id FOR NO KEY UPDATE;
    IF NOT FOUND THEN
        RETURN NEW;  -- the foreign key reports the missing question
    END IF;

    NEW.revision_number := coalesce((SELECT max(revision_number) FROM question_revisions
                                     WHERE question_id = NEW.question_id), 0) + 1;
    NEW.previous_content_version := q.content_version;
    NEW.previous_content_hash    := q.content_hash;
    NEW.previous_question_text   := q.question_text;
    NEW.previous_explanation     := q.explanation;
    NEW.previous_choice_type     := q.choice_type;
    NEW.previous_subject_id      := q.subject_id;
    NEW.previous_topic_id        := q.topic_id;
    NEW.previous_difficulty      := q.difficulty;
    NEW.previous_status          := q.status;
    NEW.previous_options         := question_options_snapshot(NEW.question_id);
    NEW.created_at               := now();

    IF NEW.correction_id IS NOT NULL THEN
        SELECT c.validation_id INTO NEW.validation_id
        FROM question_corrections c WHERE c.correction_id = NEW.correction_id;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER question_revisions_before_insert
    BEFORE INSERT ON question_revisions
    FOR EACH ROW EXECUTE FUNCTION question_revisions_before_insert();
CREATE TRIGGER question_revisions_immutable
    BEFORE UPDATE OR DELETE ON question_revisions
    FOR EACH ROW EXECUTE FUNCTION forbid_modification();
CREATE TRIGGER question_revisions_no_truncate
    BEFORE TRUNCATE ON question_revisions
    FOR EACH STATEMENT EXECUTE FUNCTION forbid_modification();

-- Every content-version bump must be accompanied, in the same transaction, by
-- a revision that captured the version being replaced. Checked at COMMIT.
-- A revision written AFTER the change would snapshot the new version and so
-- does not satisfy this.
CREATE OR REPLACE FUNCTION questions_require_revision()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    v_version INTEGER;
BEGIN
    SELECT content_version INTO v_version FROM questions WHERE question_id = NEW.question_id;
    IF NOT FOUND THEN
        RETURN NULL;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM question_revisions
                   WHERE question_id = NEW.question_id
                     AND previous_content_version = v_version - 1) THEN
        RAISE EXCEPTION 'question % content changed to version % without a revision of version %',
            NEW.question_id, v_version, v_version - 1
            USING ERRCODE = 'MQ004',
                  HINT = 'INSERT INTO question_revisions before changing the question, '
                         'or use apply_question_correction().';
    END IF;
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER questions_revision_required
    AFTER UPDATE ON questions
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW
    WHEN (OLD.content_version IS DISTINCT FROM NEW.content_version)
    EXECUTE FUNCTION questions_require_revision();

-- -----------------------------------------------------------------------------
-- apply_question_correction: the only supported way to apply an approved
-- correction. Runs inside the caller's transaction; all of the following
-- commit or roll back together:
--   1. lock the correction and the question
--   2. if the question changed since the validation, mark 'superseded'
--   3. write the revision (full pre-change snapshot)
--   4. update question text / explanation / options / correct answer
--   5. mark the correction 'applied'; supersede other open corrections
--      that were made against older content
-- Returns 'applied' or 'superseded'.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION apply_question_correction(
    p_correction_id BIGINT,
    p_applied_by    TEXT)
RETURNS TEXT
LANGUAGE plpgsql
AS $$
DECLARE
    c            question_corrections%ROWTYPE;
    v_version    INTEGER;
    v_revision   BIGINT;
    v_new        INTEGER;
    v_changes    JSONB;
BEGIN
    IF p_applied_by IS NULL OR btrim(p_applied_by) = '' THEN
        RAISE EXCEPTION 'p_applied_by is required';
    END IF;

    SELECT * INTO c FROM question_corrections
    WHERE correction_id = p_correction_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'correction % does not exist', p_correction_id
            USING ERRCODE = 'no_data_found';
    END IF;
    IF c.status <> 'approved' THEN
        RAISE EXCEPTION 'correction % is %, only approved corrections can be applied',
            p_correction_id, c.status USING ERRCODE = 'MQ004';
    END IF;

    SELECT content_version INTO v_version
    FROM questions WHERE question_id = c.question_id FOR NO KEY UPDATE;

    IF v_version <> c.base_content_version THEN
        UPDATE question_corrections
        SET status = 'superseded',
            decision_note = coalesce(decision_note || E'\n', '')
                || format('superseded: question is at version %s, correction was made against %s',
                          v_version, c.base_content_version)
        WHERE correction_id = p_correction_id;
        RETURN 'superseded';
    END IF;

    -- Snapshot columns are filled by question_revisions_before_insert.
    INSERT INTO question_revisions (question_id, correction_id, change_reason, changed_by)
    VALUES (c.question_id, c.correction_id,
            format('applied correction %s (validation %s)', c.correction_id, c.validation_id),
            p_applied_by)
    RETURNING revision_id INTO v_revision;

    v_changes := c.proposed_changes;

    UPDATE questions
    SET question_text = coalesce(v_changes ->> 'question_text', question_text),
        explanation   = CASE WHEN v_changes ? 'explanation'
                             THEN v_changes ->> 'explanation' ELSE explanation END,
        status        = 'corrected'
    WHERE question_id = c.question_id;

    IF v_changes ? 'options' THEN
        UPDATE question_options o
        SET option_text = e.value
        FROM jsonb_each_text(v_changes -> 'options') e
        WHERE o.question_id = c.question_id AND o.option_label = e.key;
    END IF;

    IF v_changes ? 'correct_option' THEN
        UPDATE question_options
        SET is_correct = (option_label = v_changes ->> 'correct_option')
        WHERE question_id = c.question_id;
    END IF;

    SELECT content_version INTO v_new FROM questions WHERE question_id = c.question_id;

    UPDATE question_corrections
    SET status = 'applied',
        applied_revision_id = v_revision,
        applied_by = p_applied_by,
        applied_at = now(),
        applied_content_version = v_new
    WHERE correction_id = p_correction_id;

    UPDATE question_corrections
    SET status = 'superseded',
        decided_by = coalesce(decided_by, 'system'),
        decided_at = coalesce(decided_at, now()),
        decision_note = coalesce(decision_note || E'\n', '')
            || format('superseded by correction %s', p_correction_id)
    WHERE question_id = c.question_id
      AND status IN ('pending', 'approved')
      AND correction_id <> p_correction_id
      AND base_content_version < v_new;

    RETURN 'applied';
END;
$$;

-- =============================================================================
-- 9. question_embeddings
-- V2: each vector records the exact content version + hash it was computed
-- from. History is retained (is_active = false). At most one active vector
-- per (question, model, content_type), and an active vector always matches
-- the question's current content.
--
-- Dimension 768 is an assumption carried over from V1.
-- =============================================================================
CREATE TABLE question_embeddings (
    embedding_id         BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    question_id          BIGINT NOT NULL REFERENCES questions (question_id) ON DELETE CASCADE,
    model_name           TEXT NOT NULL,
    content_type         TEXT NOT NULL DEFAULT 'question_with_options',
    embedding            vector(768) NOT NULL,
    content_version      INTEGER NOT NULL,
    content_hash         CHAR(64) NOT NULL,
    is_active            BOOLEAN NOT NULL DEFAULT true,
    deactivated_at       TIMESTAMPTZ,
    deactivation_reason  TEXT,
    created_at           TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT question_embeddings_content_type_check
        CHECK (content_type IN ('question', 'question_with_options', 'explanation')),
    CONSTRAINT question_embeddings_content_hash_format
        CHECK (content_hash ~ '^[0-9a-f]{64}$'),
    CONSTRAINT question_embeddings_content_version_check
        CHECK (content_version >= 1),
    CONSTRAINT question_embeddings_active_check
        CHECK (is_active = (deactivated_at IS NULL)
               AND is_active = (deactivation_reason IS NULL)),
    CONSTRAINT question_embeddings_reason_check
        CHECK (deactivation_reason IS NULL
               OR deactivation_reason IN ('superseded', 'content_changed', 'retired'))
);

-- V2: replaces V1's unconditional UNIQUE (question_id, model_name, content_type).
CREATE UNIQUE INDEX question_embeddings_active_key
    ON question_embeddings (question_id, model_name, content_type)
    WHERE is_active;

-- ANN index over active vectors only (queries must include "is_active").
CREATE INDEX question_embeddings_hnsw_cosine_idx
    ON question_embeddings USING hnsw (embedding vector_cosine_ops)
    WITH (m = 16, ef_construction = 64)
    WHERE is_active;

CREATE INDEX question_embeddings_model_type_idx
    ON question_embeddings (model_name, content_type)
    WHERE is_active;

-- History lookups.
CREATE INDEX question_embeddings_history_idx
    ON question_embeddings (question_id, model_name, content_type, created_at DESC);

-- BEFORE INSERT: an active embedding is accepted only if it matches the
-- question's current content. The question row is locked FOR NO KEY UPDATE,
-- which serialises this insert against (a) content changes to the question
-- and (b) other embedding inserts for the same question. The previous active
-- vector for the same key is then retired.
CREATE OR REPLACE FUNCTION question_embeddings_before_insert()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    v_version INTEGER;
    v_hash    CHAR(64);
BEGIN
    IF NOT NEW.is_active THEN
        RETURN NEW;  -- historical import; the CHECK requires deactivated_at / reason
    END IF;

    SELECT content_version, content_hash INTO v_version, v_hash
    FROM questions WHERE question_id = NEW.question_id
    FOR NO KEY UPDATE;
    IF NOT FOUND THEN
        RETURN NEW;  -- the foreign key reports the missing question
    END IF;

    IF NEW.content_version <> v_version OR NEW.content_hash <> v_hash THEN
        RAISE EXCEPTION 'stale embedding for question %: built from version % (%), current is % (%)',
            NEW.question_id, NEW.content_version, NEW.content_hash, v_version, v_hash
            USING ERRCODE = 'MQ001';
    END IF;

    UPDATE question_embeddings
    SET is_active = false, deactivated_at = now(), deactivation_reason = 'superseded'
    WHERE question_id  = NEW.question_id
      AND model_name   = NEW.model_name
      AND content_type = NEW.content_type
      AND is_active;

    RETURN NEW;
END;
$$;

CREATE TRIGGER question_embeddings_before_insert
    BEFORE INSERT ON question_embeddings
    FOR EACH ROW EXECUTE FUNCTION question_embeddings_before_insert();

-- BEFORE UPDATE: vectors are immutable; the only permitted change is
-- deactivating an active row. Reactivation is refused (it would skip the
-- freshness check); insert a new row instead.
CREATE OR REPLACE FUNCTION question_embeddings_guard_update()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.embedding_id    IS DISTINCT FROM OLD.embedding_id
       OR NEW.question_id     IS DISTINCT FROM OLD.question_id
       OR NEW.model_name      IS DISTINCT FROM OLD.model_name
       OR NEW.content_type    IS DISTINCT FROM OLD.content_type
       OR NEW.embedding       IS DISTINCT FROM OLD.embedding
       OR NEW.content_version IS DISTINCT FROM OLD.content_version
       OR NEW.content_hash    IS DISTINCT FROM OLD.content_hash
       OR NEW.created_at      IS DISTINCT FROM OLD.created_at THEN
        RAISE EXCEPTION 'embedding % is immutable; insert a new row instead', OLD.embedding_id
            USING ERRCODE = 'MQ003';
    END IF;
    IF NOT OLD.is_active THEN
        RAISE EXCEPTION 'embedding % is inactive and cannot be changed or reactivated',
            OLD.embedding_id USING ERRCODE = 'MQ003';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER question_embeddings_guard_update
    BEFORE UPDATE ON question_embeddings
    FOR EACH ROW EXECUTE FUNCTION question_embeddings_guard_update();

-- =============================================================================
-- 10. generated_question_references
-- V2: immutable; RESTRICT on both sides; type-checked; records which content
-- version of the source question was retrieved.
-- =============================================================================
CREATE TABLE generated_question_references (
    reference_id            BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    generated_question_id   BIGINT NOT NULL REFERENCES questions (question_id) ON DELETE RESTRICT,
    source_question_id      BIGINT NOT NULL REFERENCES questions (question_id) ON DELETE RESTRICT,
    source_content_version  INTEGER NOT NULL,
    source_content_hash     CHAR(64) NOT NULL,
    similarity_score        REAL,
    retrieval_rank          INTEGER,
    created_at              TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT generated_question_references_not_self
        CHECK (generated_question_id <> source_question_id),
    CONSTRAINT generated_question_references_rank_check
        CHECK (retrieval_rank IS NULL OR retrieval_rank >= 1),
    CONSTRAINT generated_question_references_source_hash_format
        CHECK (source_content_hash ~ '^[0-9a-f]{64}$'),
    CONSTRAINT generated_question_references_pair_key
        UNIQUE (generated_question_id, source_question_id),
    -- Two sources cannot share a rank within one generated question.
    CONSTRAINT generated_question_references_rank_key
        UNIQUE (generated_question_id, retrieval_rank)
);

CREATE INDEX generated_question_references_source_idx
    ON generated_question_references (source_question_id);

-- Source-type rules:
--   generated_question_id must be a 'generated' question;
--   source_question_id must be a corpus question ('medmcqa' or 'manual').
-- Because sources are never generated, provenance chains cannot form cycles.
CREATE OR REPLACE FUNCTION generated_question_references_before_insert()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    v_generated_type TEXT;
    v_source_type    TEXT;
BEGIN
    SELECT source_type INTO v_generated_type FROM questions
    WHERE question_id = NEW.generated_question_id;
    SELECT source_type INTO v_source_type FROM questions
    WHERE question_id = NEW.source_question_id;

    IF v_generated_type IS DISTINCT FROM 'generated' THEN
        RAISE EXCEPTION 'question % is not a generated question (source_type %)',
            NEW.generated_question_id, v_generated_type USING ERRCODE = 'check_violation';
    END IF;
    IF v_source_type NOT IN ('medmcqa', 'manual') THEN
        RAISE EXCEPTION 'question % cannot be a RAG source (source_type %)',
            NEW.source_question_id, v_source_type USING ERRCODE = 'check_violation';
    END IF;

    PERFORM assert_question_content_version(NEW.source_question_id,
                                            NEW.source_content_version,
                                            NEW.source_content_hash);
    RETURN NEW;
END;
$$;

CREATE TRIGGER generated_question_references_before_insert
    BEFORE INSERT ON generated_question_references
    FOR EACH ROW EXECUTE FUNCTION generated_question_references_before_insert();
CREATE TRIGGER generated_question_references_immutable
    BEFORE UPDATE OR DELETE ON generated_question_references
    FOR EACH ROW EXECUTE FUNCTION forbid_modification();
CREATE TRIGGER generated_question_references_no_truncate
    BEFORE TRUNCATE ON generated_question_references
    FOR EACH STATEMENT EXECUTE FUNCTION forbid_modification();

-- =============================================================================
-- 11. background_jobs
-- V2: leases. A claim issues a fresh lease_token and lease_expires_at; the
-- worker renews with heartbeats; finishing requires the current token.
-- =============================================================================
CREATE TABLE background_jobs (
    job_id                 BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    job_type               TEXT NOT NULL,
    status                 TEXT NOT NULL DEFAULT 'queued',
    priority               SMALLINT NOT NULL DEFAULT 0,
    payload                JSONB NOT NULL DEFAULT '{}'::jsonb,
    result                 JSONB,
    question_id            BIGINT REFERENCES questions (question_id) ON DELETE SET NULL,
    generation_request_id  BIGINT REFERENCES generation_requests (generation_request_id)
                               ON DELETE SET NULL,
    attempts               INTEGER NOT NULL DEFAULT 0,
    max_attempts           INTEGER NOT NULL DEFAULT 3,
    last_error             TEXT,
    run_after              TIMESTAMPTZ NOT NULL DEFAULT now(),
    locked_by              TEXT,          -- worker identity holding the lease
    locked_at              TIMESTAMPTZ,   -- when the current lease was claimed
    lease_token            UUID,          -- V2: ownership proof for the current lease
    lease_expires_at       TIMESTAMPTZ,   -- V2: after this, recovery may reclaim the job
    heartbeat_at           TIMESTAMPTZ,   -- V2: last heartbeat from the owner
    created_at             TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at             TIMESTAMPTZ NOT NULL DEFAULT now(),
    finished_at            TIMESTAMPTZ,
    CONSTRAINT background_jobs_type_check
        CHECK (job_type IN ('ingest_dataset', 'validate_question',
                            'embed_question', 'generate_questions')),
    CONSTRAINT background_jobs_status_check
        CHECK (status IN ('queued', 'running', 'succeeded', 'failed', 'cancelled')),
    CONSTRAINT background_jobs_attempts_check
        CHECK (attempts >= 0 AND max_attempts >= 1 AND attempts <= max_attempts),
    -- A queued job always has at least one attempt left.
    CONSTRAINT background_jobs_queued_attempts_check
        CHECK (status <> 'queued' OR attempts < max_attempts),
    -- running <=> a complete lease is present.
    CONSTRAINT background_jobs_lock_check
        CHECK ((status = 'running') = (locked_by IS NOT NULL AND locked_at IS NOT NULL
                                       AND lease_token IS NOT NULL
                                       AND lease_expires_at IS NOT NULL
                                       AND heartbeat_at IS NOT NULL)),
    -- not running => no lease fields linger.
    CONSTRAINT background_jobs_lease_cleared_check
        CHECK (status = 'running' OR (locked_by IS NULL AND locked_at IS NULL
                                      AND lease_token IS NULL AND lease_expires_at IS NULL
                                      AND heartbeat_at IS NULL)),
    CONSTRAINT background_jobs_lease_order_check
        CHECK (lease_expires_at IS NULL OR lease_expires_at > locked_at),
    CONSTRAINT background_jobs_worker_not_blank
        CHECK (locked_by IS NULL OR btrim(locked_by) <> ''),
    CONSTRAINT background_jobs_finished_check
        CHECK ((status IN ('succeeded', 'failed', 'cancelled')) = (finished_at IS NOT NULL))
);

CREATE INDEX background_jobs_claim_idx
    ON background_jobs (priority DESC, run_after, job_id)
    WHERE status = 'queued';
-- V2: keyed on lease expiry for recovery (V1 keyed on locked_at).
CREATE INDEX background_jobs_running_idx
    ON background_jobs (lease_expires_at)
    WHERE status = 'running';
CREATE INDEX background_jobs_question_idx
    ON background_jobs (question_id) WHERE question_id IS NOT NULL;
CREATE INDEX background_jobs_generation_request_idx
    ON background_jobs (generation_request_id) WHERE generation_request_id IS NOT NULL;

CREATE TRIGGER background_jobs_set_updated_at
    BEFORE UPDATE ON background_jobs
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- Lease guard. Applies to every UPDATE, including ones that bypass the job
-- functions below:
--   * terminal jobs are frozen (FK SET NULL still allowed);
--   * a running job's lease cannot be swapped in place;
--   * a running job may only be changed by the lease owner (the transaction
--     has set mcq.lease_token to the current token, which the job functions
--     do), or, once the lease has expired, moved to queued/failed by recovery.
CREATE OR REPLACE FUNCTION background_jobs_guard()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    v_ignore CONSTANT TEXT[] := ARRAY['question_id', 'generation_request_id', 'updated_at'];
BEGIN
    IF (to_jsonb(NEW) - v_ignore) = (to_jsonb(OLD) - v_ignore) THEN
        RETURN NEW;  -- only FK columns changed (e.g. ON DELETE SET NULL)
    END IF;

    IF OLD.status IN ('succeeded', 'failed', 'cancelled') THEN
        RAISE EXCEPTION 'job % is % and cannot change', OLD.job_id, OLD.status
            USING ERRCODE = 'MQ004';
    END IF;

    IF OLD.status = 'queued' THEN
        IF NEW.status NOT IN ('queued', 'running', 'cancelled') THEN
            RAISE EXCEPTION 'job % cannot go from queued to %', OLD.job_id, NEW.status
                USING ERRCODE = 'MQ004';
        END IF;
        RETURN NEW;
    END IF;

    -- OLD.status = 'running'
    IF NEW.status = 'running'
       AND (NEW.lease_token IS DISTINCT FROM OLD.lease_token
            OR NEW.locked_by IS DISTINCT FROM OLD.locked_by
            OR NEW.locked_at IS DISTINCT FROM OLD.locked_at
            OR NEW.attempts  IS DISTINCT FROM OLD.attempts) THEN
        RAISE EXCEPTION 'lease of job % cannot be transferred in place', OLD.job_id
            USING ERRCODE = 'MQ002';
    END IF;

    IF current_setting('mcq.lease_token', true) = OLD.lease_token::text THEN
        RETURN NEW;  -- caller owns the lease
    END IF;

    IF OLD.lease_expires_at < now() AND NEW.status IN ('queued', 'failed') THEN
        RETURN NEW;  -- recovery of an expired lease
    END IF;

    RAISE EXCEPTION 'job % is leased to % (token not presented or lease not expired)',
        OLD.job_id, OLD.locked_by
        USING ERRCODE = 'MQ002';
END;
$$;

CREATE TRIGGER background_jobs_guard
    BEFORE UPDATE ON background_jobs
    FOR EACH ROW EXECUTE FUNCTION background_jobs_guard();

-- -----------------------------------------------------------------------------
-- Job API. Call claim / heartbeat / recover each in their own short
-- transaction. Call complete / fail inside the transaction that writes the
-- job's results, so a worker that has lost its lease rolls its work back.
-- -----------------------------------------------------------------------------

-- Claim one job. Returns zero rows when nothing is claimable.
CREATE OR REPLACE FUNCTION claim_background_job(
    p_worker_id      TEXT,
    p_lease_duration INTERVAL DEFAULT interval '5 minutes',
    p_job_types      TEXT[]   DEFAULT NULL)
RETURNS SETOF background_jobs
LANGUAGE sql
AS $$
    WITH next_job AS (
        SELECT job_id
        FROM background_jobs
        WHERE status = 'queued'
          AND run_after <= now()
          AND (p_job_types IS NULL OR job_type = ANY (p_job_types))
        ORDER BY priority DESC, run_after, job_id
        LIMIT 1
        FOR UPDATE SKIP LOCKED
    )
    UPDATE background_jobs j
    SET status           = 'running',
        locked_by        = p_worker_id,
        locked_at        = now(),
        heartbeat_at     = now(),
        lease_token      = gen_random_uuid(),
        lease_expires_at = now() + p_lease_duration,
        attempts         = j.attempts + 1
    FROM next_job
    WHERE j.job_id = next_job.job_id
    RETURNING j.*;
$$;

-- Renew the lease. Returns the new expiry; raises MQ002 if the lease is lost.
CREATE OR REPLACE FUNCTION heartbeat_background_job(
    p_job_id         BIGINT,
    p_lease_token    UUID,
    p_lease_duration INTERVAL DEFAULT interval '5 minutes')
RETURNS TIMESTAMPTZ
LANGUAGE plpgsql
AS $$
DECLARE
    v_expires TIMESTAMPTZ;
BEGIN
    PERFORM set_config('mcq.lease_token', p_lease_token::text, true);
    UPDATE background_jobs
    SET heartbeat_at = now(), lease_expires_at = now() + p_lease_duration
    WHERE job_id = p_job_id AND status = 'running' AND lease_token = p_lease_token
    RETURNING lease_expires_at INTO v_expires;

    IF v_expires IS NULL THEN
        RAISE EXCEPTION 'lease on job % lost', p_job_id USING ERRCODE = 'MQ002';
    END IF;
    RETURN v_expires;
END;
$$;

-- Mark the job succeeded. Raises MQ002 (rolling back the caller's
-- transaction) if the caller no longer holds the lease.
CREATE OR REPLACE FUNCTION complete_background_job(
    p_job_id      BIGINT,
    p_lease_token UUID,
    p_result      JSONB DEFAULT NULL)
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
    PERFORM set_config('mcq.lease_token', p_lease_token::text, true);
    UPDATE background_jobs
    SET status = 'succeeded', result = p_result, finished_at = now(), last_error = NULL,
        locked_by = NULL, locked_at = NULL, heartbeat_at = NULL,
        lease_token = NULL, lease_expires_at = NULL
    WHERE job_id = p_job_id AND status = 'running' AND lease_token = p_lease_token;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'lease on job % lost; result discarded', p_job_id USING ERRCODE = 'MQ002';
    END IF;
END;
$$;

-- Record a failed attempt. Retryable failures with attempts left go back to
-- 'queued' with exponential backoff (30s, 60s, 120s ... capped at 1h);
-- otherwise the job becomes terminally 'failed'. Returns the new status.
CREATE OR REPLACE FUNCTION fail_background_job(
    p_job_id      BIGINT,
    p_lease_token UUID,
    p_error       TEXT,
    p_retryable   BOOLEAN  DEFAULT true,
    p_retry_delay INTERVAL DEFAULT NULL)
RETURNS TEXT
LANGUAGE plpgsql
AS $$
DECLARE
    v_status TEXT;
BEGIN
    PERFORM set_config('mcq.lease_token', p_lease_token::text, true);
    UPDATE background_jobs
    SET status      = CASE WHEN p_retryable AND attempts < max_attempts
                           THEN 'queued' ELSE 'failed' END,
        run_after   = CASE WHEN p_retryable AND attempts < max_attempts
                           THEN now() + coalesce(p_retry_delay,
                                    least(interval '1 hour',
                                          interval '30 seconds' * power(2, greatest(attempts - 1, 0))))
                           ELSE run_after END,
        finished_at = CASE WHEN p_retryable AND attempts < max_attempts
                           THEN NULL ELSE now() END,
        last_error  = p_error,
        locked_by = NULL, locked_at = NULL, heartbeat_at = NULL,
        lease_token = NULL, lease_expires_at = NULL
    WHERE job_id = p_job_id AND status = 'running' AND lease_token = p_lease_token
    RETURNING status INTO v_status;

    IF v_status IS NULL THEN
        RAISE EXCEPTION 'lease on job % lost', p_job_id USING ERRCODE = 'MQ002';
    END IF;
    RETURN v_status;
END;
$$;

-- Reclaim jobs whose lease expired (crashed or stalled workers). Jobs with
-- attempts left are re-queued immediately; the rest become terminally
-- 'failed'. Safe to run from several workers at once (SKIP LOCKED).
CREATE OR REPLACE FUNCTION recover_expired_background_jobs(p_limit INTEGER DEFAULT 100)
RETURNS TABLE (recovered_job_id BIGINT, new_status TEXT)
LANGUAGE sql
AS $$
    WITH expired AS (
        SELECT job_id
        FROM background_jobs
        WHERE status = 'running' AND lease_expires_at < now()
        ORDER BY lease_expires_at
        LIMIT p_limit
        FOR UPDATE SKIP LOCKED
    )
    UPDATE background_jobs j
    SET status      = CASE WHEN j.attempts < j.max_attempts THEN 'queued' ELSE 'failed' END,
        finished_at = CASE WHEN j.attempts < j.max_attempts THEN NULL ELSE now() END,
        run_after   = now(),
        last_error  = format('lease expired: worker %s, lease expired at %s',
                             j.locked_by, j.lease_expires_at),
        locked_by = NULL, locked_at = NULL, heartbeat_at = NULL,
        lease_token = NULL, lease_expires_at = NULL
    FROM expired
    WHERE j.job_id = expired.job_id
    RETURNING j.job_id, j.status;
$$;

-- =============================================================================
-- Cross-table trigger: content change -> retire embeddings -> re-embed job
-- (defined last because it touches question_embeddings and background_jobs)
-- =============================================================================
CREATE OR REPLACE FUNCTION questions_after_content_change()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    v_targets JSONB;
BEGIN
    WITH retired AS (
        UPDATE question_embeddings
        SET is_active = false, deactivated_at = now(), deactivation_reason = 'content_changed'
        WHERE question_id = NEW.question_id AND is_active
        RETURNING model_name, content_type
    )
    SELECT jsonb_agg(jsonb_build_object('model_name', model_name,
                                        'content_type', content_type))
    INTO v_targets
    FROM retired;

    IF v_targets IS NOT NULL THEN
        INSERT INTO background_jobs (job_type, question_id, payload)
        VALUES ('embed_question', NEW.question_id,
                jsonb_build_object('question_id', NEW.question_id,
                                   'content_version', NEW.content_version,
                                   'targets', v_targets,
                                   'reason', 'content_changed'));
    END IF;
    RETURN NULL;
END;
$$;

CREATE TRIGGER questions_after_content_change
    AFTER UPDATE ON questions
    FOR EACH ROW
    WHEN (OLD.content_hash IS DISTINCT FROM NEW.content_hash)
    EXECUTE FUNCTION questions_after_content_change();

-- =============================================================================
-- Recommended privileges (deployment responsibility; roles are cluster-wide
-- objects, so this is not executed here). Triggers are enforced for every
-- role except superusers and table owners, who can disable them.
--
--   CREATE ROLE mcq_owner NOLOGIN;              -- owns all objects; migrations only
--   CREATE ROLE mcq_app LOGIN PASSWORD '...';   -- FastAPI + workers
--   GRANT SELECT, INSERT ON ALL TABLES IN SCHEMA public TO mcq_app;
--   GRANT UPDATE ON questions, question_options, question_embeddings,
--                   question_corrections, background_jobs, generation_requests TO mcq_app;
--   GRANT DELETE ON question_options, question_embeddings TO mcq_app;
--   REVOKE TRUNCATE ON ALL TABLES IN SCHEMA public FROM mcq_app;
--   -- No UPDATE/DELETE on validation_results, question_revisions,
--   -- generated_question_references: immutable by privilege as well as trigger.
-- =============================================================================
