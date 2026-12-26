-- =============================================================================
-- Medical MCQ Validation and RAG Generation System
-- PostgreSQL schema, V3
--
-- V3 hardens V2 (db/archive/schema_v2.sql). Design notes: docs/database/schema_v3.md
--
-- Requires: PostgreSQL 14+, pgvector 0.5+ (HNSW), pgcrypto.
-- Prerequisite: db/roles_v3.sql (roles mcq_owner / mcq_app, extensions,
-- schema privileges). Then, as a superuser or a member of mcq_owner:
--
--   psql -v ON_ERROR_STOP=1 -1 -d mcq -f db/schema_v3.sql
--
-- Every object below is created as mcq_owner (SET ROLE), so SECURITY DEFINER
-- functions run as a non-superuser owner. Privileges are granted, not
-- suggested, in the final section of this file.
--
-- Tables (11, unchanged set from V2):
--   subjects, topics, generation_requests, questions, question_options,
--   validation_results, question_revisions, question_corrections,
--   question_embeddings, generated_question_references, background_jobs
--
-- Custom SQLSTATEs (unchanged from V2):
--   MQ001  stale content: version/hash does not match the question
--   MQ002  job lease lost, expired, or not owned by caller
--   MQ003  attempt to modify or delete an immutable record / field
--   MQ004  invalid state transition or workflow violation
-- =============================================================================

CREATE EXTENSION IF NOT EXISTS vector;
CREATE EXTENSION IF NOT EXISTS pgcrypto;

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'mcq_owner')
       OR NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'mcq_app') THEN
        RAISE EXCEPTION 'roles mcq_owner and mcq_app are missing: run db/roles_v3.sql first';
    END IF;
END;
$$;

SET ROLE mcq_owner;

-- -----------------------------------------------------------------------------
-- Shared helpers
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

-- V3: names of top-level keys whose values differ between two row images.
-- Used by guards that allow only specific columns to change per transition.
CREATE OR REPLACE FUNCTION jsonb_changed_keys(p_new JSONB, p_old JSONB)
RETURNS TEXT[]
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT coalesce(array_agg(n.key ORDER BY n.key), ARRAY[]::text[])
    FROM jsonb_each(p_new) n
    JOIN jsonb_each(p_old) o USING (key)
    WHERE n.value IS DISTINCT FROM o.value;
$$;

-- V3: true if the current role has the privileges of the table's owner
-- (the owner itself, a member of it, or a superuser). Referential actions
-- such as ON DELETE CASCADE run as the table owner, so they pass this check.
CREATE OR REPLACE FUNCTION current_role_owns(p_table REGCLASS)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
AS $$
    SELECT pg_has_role(current_user, c.relowner, 'USAGE')
    FROM pg_class c
    WHERE c.oid = p_table;
$$;

-- =============================================================================
-- 1. subjects  (unchanged)
-- =============================================================================
CREATE TABLE subjects (
    subject_id   BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name         TEXT NOT NULL,
    created_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT subjects_name_not_blank CHECK (btrim(name) <> ''),
    CONSTRAINT subjects_name_key UNIQUE (name)
);

-- =============================================================================
-- 2. topics  (unchanged)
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
-- 3. generation_requests  (unchanged)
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
-- 4. questions  (unchanged from V2)
-- content_hash / content_version / content_xact_id are owned by the database.
-- =============================================================================
CREATE TABLE questions (
    question_id            BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    source_type            TEXT NOT NULL,
    external_id            TEXT,
    dataset_split          TEXT,
    generation_request_id  BIGINT REFERENCES generation_requests (generation_request_id)
                               ON DELETE RESTRICT,
    question_text          TEXT NOT NULL,
    explanation            TEXT,
    choice_type            TEXT NOT NULL DEFAULT 'single',
    subject_id             BIGINT NOT NULL REFERENCES subjects (subject_id) ON DELETE RESTRICT,
    topic_id               BIGINT,
    difficulty             TEXT,
    status                 TEXT NOT NULL DEFAULT 'pending_validation',
    content_hash           CHAR(64) NOT NULL,
    content_version        INTEGER NOT NULL DEFAULT 1,
    content_xact_id        XID8 NOT NULL,
    created_at             TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at             TIMESTAMPTZ NOT NULL DEFAULT now(),

    CONSTRAINT questions_source_type_check
        CHECK (source_type IN ('medmcqa', 'generated', 'manual')),
    CONSTRAINT questions_external_id_check
        CHECK (source_type <> 'medmcqa' OR external_id IS NOT NULL),
    CONSTRAINT questions_dataset_split_check
        CHECK (dataset_split IS NULL OR dataset_split IN ('train', 'validation', 'test')),
    CONSTRAINT questions_generation_request_check
        CHECK ((generation_request_id IS NOT NULL) = (source_type = 'generated')),
    CONSTRAINT questions_text_not_blank
        CHECK (btrim(question_text) <> ''),
    CONSTRAINT questions_choice_type_check
        CHECK (choice_type IN ('single', 'multi')),
    CONSTRAINT questions_difficulty_check
        CHECK (difficulty IS NULL OR difficulty IN ('easy', 'medium', 'hard')),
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
-- 5. question_options  (unchanged from V2)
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
-- Content hashing (unchanged from V2). Canonical serialisation:
--   mcq-content/v1\n
--   question_text:<bytes>:<value>\n
--   explanation:<bytes>:<value>\n            (NULL -> explanation:-1:\n)
--   choice_type:<bytes>:<value>\n
--   option.<L>.text:<bytes>:<value>\n
--   option.<L>.is_correct:<bytes>:true|false\n     for L in A..D (COLLATE "C")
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

-- BEFORE INSERT OR UPDATE on questions (unchanged from V2): recompute the hash;
-- bump content_version at most once per transaction; freeze source_type.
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
            NEW.content_version := OLD.content_version;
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

CREATE TRIGGER question_options_no_truncate
    BEFORE TRUNCATE ON question_options
    FOR EACH STATEMENT EXECUTE FUNCTION forbid_modification();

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
-- V3: validated_content_version/hash may be NULL, but only for legacy rows
-- whose validated content is genuinely unknown (migrated from V1). New rows
-- must carry a verified version; the BEFORE INSERT trigger enforces it.
-- =============================================================================
CREATE TABLE validation_results (
    validation_id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    question_id                BIGINT NOT NULL REFERENCES questions (question_id) ON DELETE RESTRICT,
    validated_content_version  INTEGER,
    validated_content_hash     CHAR(64),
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
    -- V3: version and hash are known together or unknown together.
    CONSTRAINT validation_results_content_ref_check
        CHECK ((validated_content_version IS NULL) = (validated_content_hash IS NULL)),
    CONSTRAINT validation_results_id_question_key UNIQUE (validation_id, question_id)
);

CREATE INDEX validation_results_question_created_idx
    ON validation_results (question_id, created_at DESC);

-- =============================================================================
-- 7. question_revisions
-- V3: revision_xact_id records the transaction that wrote the revision; a
-- revision must be followed by a content change in that same transaction,
-- and a content change must be preceded by exactly one revision in it.
-- previous_content_version/hash may be NULL only for legacy (pre-V2) rows.
-- =============================================================================
CREATE TABLE question_revisions (
    revision_id               BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    question_id               BIGINT NOT NULL REFERENCES questions (question_id) ON DELETE RESTRICT,
    revision_number           INTEGER NOT NULL,
    validation_id             BIGINT,
    correction_id             BIGINT,
    previous_content_version  INTEGER,
    previous_content_hash     CHAR(64),
    previous_question_text    TEXT NOT NULL,
    previous_explanation      TEXT,
    previous_choice_type      TEXT NOT NULL,
    previous_subject_id       BIGINT NOT NULL,
    previous_topic_id         BIGINT,
    previous_difficulty       TEXT,
    previous_status           TEXT NOT NULL,
    previous_options          JSONB NOT NULL,
    revision_xact_id          XID8,
    change_reason             TEXT NOT NULL,
    changed_by                TEXT NOT NULL,
    created_at                TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT question_revisions_number_check CHECK (revision_number >= 1),
    CONSTRAINT question_revisions_question_number_key UNIQUE (question_id, revision_number),
    CONSTRAINT question_revisions_reason_not_blank CHECK (btrim(change_reason) <> ''),
    CONSTRAINT question_revisions_changed_by_not_blank CHECK (btrim(changed_by) <> ''),
    CONSTRAINT question_revisions_options_array CHECK (jsonb_typeof(previous_options) = 'array'),
    -- V3: version and hash are known together or unknown together (legacy
    -- V1 rows). revision_xact_id is set on every row written under V3; rows
    -- carried over from V2 have a version but no transaction id.
    CONSTRAINT question_revisions_content_ref_check
        CHECK ((previous_content_version IS NULL) = (previous_content_hash IS NULL)
               AND (revision_xact_id IS NULL OR previous_content_version IS NOT NULL)),
    CONSTRAINT question_revisions_validation_fk
        FOREIGN KEY (validation_id, question_id)
        REFERENCES validation_results (validation_id, question_id) ON DELETE RESTRICT,
    CONSTRAINT question_revisions_id_correction_key UNIQUE (revision_id, correction_id)
);

CREATE INDEX question_revisions_validation_idx
    ON question_revisions (validation_id) WHERE validation_id IS NOT NULL;
CREATE INDEX question_revisions_version_idx
    ON question_revisions (question_id, previous_content_version);
-- V3: each content version is replaced at most once, so it has at most one
-- revision. Partial so that V2 history (which allowed several revisions per
-- version) migrates without rewriting immutable rows.
CREATE UNIQUE INDEX question_revisions_version_key
    ON question_revisions (question_id, previous_content_version)
    WHERE revision_xact_id IS NOT NULL;
-- V3: a correction is applied at most once, so it has at most one revision.
CREATE UNIQUE INDEX question_revisions_correction_key
    ON question_revisions (correction_id) WHERE correction_id IS NOT NULL;

-- =============================================================================
-- 8. question_corrections
-- V3: decisions are immutable once made; superseding is recorded in its own
-- columns instead of rewriting decision_note.
--   pending  -> approved | rejected | superseded
--   approved -> applied  | superseded
--   applied, rejected, superseded are final.
-- (V2 also allowed approved -> rejected; V3 removes it because it rewrites
--  an approval decision.)
-- =============================================================================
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
    -- NULL only for legacy corrections whose base content is unknown.
    base_content_version     INTEGER,
    proposed_changes         JSONB NOT NULL,
    status                   TEXT NOT NULL DEFAULT 'pending',
    decided_by               TEXT,
    decided_at               TIMESTAMPTZ,
    decision_note            TEXT,
    applied_revision_id      BIGINT,
    applied_by               TEXT,
    applied_at               TIMESTAMPTZ,
    applied_content_version  INTEGER,
    superseded_at            TIMESTAMPTZ,       -- V3
    superseded_reason        TEXT,              -- V3
    created_at               TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at               TIMESTAMPTZ NOT NULL DEFAULT now(),

    CONSTRAINT question_corrections_status_check
        CHECK (status IN ('pending', 'approved', 'rejected', 'applied', 'superseded')),
    CONSTRAINT question_corrections_changes_check
        CHECK (is_valid_correction_changes(proposed_changes)),
    CONSTRAINT question_corrections_decision_check
        CHECK ((status = 'pending') = (decided_at IS NULL)
               AND (status = 'pending') = (decided_by IS NULL)),
    CONSTRAINT question_corrections_decided_by_not_blank          -- V3
        CHECK (decided_by IS NULL OR btrim(decided_by) <> ''),
    CONSTRAINT question_corrections_applied_check
        CHECK ((status = 'applied') = (applied_revision_id IS NOT NULL)
               AND (status = 'applied') = (applied_by IS NOT NULL)
               AND (status = 'applied') = (applied_at IS NOT NULL)
               AND (status = 'applied') = (applied_content_version IS NOT NULL)),
    CONSTRAINT question_corrections_superseded_check              -- V3
        CHECK ((status = 'superseded') = (superseded_at IS NOT NULL)
               AND (status = 'superseded') = (superseded_reason IS NOT NULL)),
    CONSTRAINT question_corrections_validation_key UNIQUE (validation_id),
    CONSTRAINT question_corrections_validation_fk
        FOREIGN KEY (validation_id, question_id)
        REFERENCES validation_results (validation_id, question_id) ON DELETE RESTRICT,
    CONSTRAINT question_corrections_id_question_key UNIQUE (correction_id, question_id),
    -- The applied revision was created for this correction. Together with
    -- question_revisions_correction_fk this also proves it is a revision of
    -- the same question.
    CONSTRAINT question_corrections_applied_revision_fk
        FOREIGN KEY (applied_revision_id, correction_id)
        REFERENCES question_revisions (revision_id, correction_id) ON DELETE RESTRICT
);

CREATE INDEX question_corrections_open_idx
    ON question_corrections (status, created_at)
    WHERE status IN ('pending', 'approved');
CREATE INDEX question_corrections_question_idx
    ON question_corrections (question_id, created_at DESC);

ALTER TABLE question_revisions
    ADD CONSTRAINT question_revisions_correction_fk
        FOREIGN KEY (correction_id, question_id)
        REFERENCES question_corrections (correction_id, question_id) ON DELETE RESTRICT;

CREATE TRIGGER question_corrections_set_updated_at
    BEFORE UPDATE ON question_corrections
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- -----------------------------------------------------------------------------
-- Content-version reference check (unchanged from V2).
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
        RETURN;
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
        WHERE question_id = p_question_id AND previous_content_version = p_version;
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

-- validation_results: new rows must carry a verified content version.
CREATE OR REPLACE FUNCTION validation_results_before_insert()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.validated_content_version IS NULL OR NEW.validated_content_hash IS NULL THEN
        RAISE EXCEPTION 'validated_content_version and validated_content_hash are required'
            USING ERRCODE = 'not_null_violation';
    END IF;
    PERFORM assert_question_content_version(NEW.question_id,
                                            NEW.validated_content_version,
                                            NEW.validated_content_hash);
    RETURN NEW;
END;
$$;

-- V3: SECURITY DEFINER so that mcq_app needs no INSERT privilege on
-- question_corrections; corrections are only ever opened by this trigger.
CREATE OR REPLACE FUNCTION validation_results_open_correction()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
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

-- -----------------------------------------------------------------------------
-- question_corrections guard (V3). Applies to every role, including the
-- owner, as defence in depth behind the privilege model.
-- Each transition may change only a fixed set of columns; decision, applied
-- and superseded timestamps are set by the database.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION question_corrections_guard()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    v_changed TEXT[];
    v_allowed TEXT[];
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'question_corrections rows cannot be deleted (correction %)', OLD.correction_id
            USING ERRCODE = 'MQ003';
    END IF;

    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'pending'
           OR NEW.decided_by IS NOT NULL OR NEW.decided_at IS NOT NULL
           OR NEW.decision_note IS NOT NULL
           OR NEW.applied_revision_id IS NOT NULL OR NEW.applied_by IS NOT NULL
           OR NEW.applied_at IS NOT NULL OR NEW.applied_content_version IS NOT NULL
           OR NEW.superseded_at IS NOT NULL OR NEW.superseded_reason IS NOT NULL THEN
            RAISE EXCEPTION 'corrections must be created as pending with no decision'
                USING ERRCODE = 'MQ004';
        END IF;
        SELECT validated_content_version INTO NEW.base_content_version
        FROM validation_results WHERE validation_id = NEW.validation_id;
        RETURN NEW;
    END IF;

    -- UPDATE
    IF OLD.status IN ('applied', 'rejected', 'superseded') THEN
        RAISE EXCEPTION 'correction % is %, which is final', OLD.correction_id, OLD.status
            USING ERRCODE = 'MQ003';
    END IF;

    -- Database-owned timestamps for each transition.
    IF OLD.status = 'pending' AND NEW.status IN ('approved', 'rejected', 'superseded') THEN
        NEW.decided_at := now();
    END IF;
    IF NEW.status = 'applied' AND OLD.status <> 'applied' THEN
        NEW.applied_at := now();
    END IF;
    IF NEW.status = 'superseded' AND OLD.status <> 'superseded' THEN
        NEW.superseded_at := now();
    END IF;

    v_changed := array_remove(jsonb_changed_keys(to_jsonb(NEW), to_jsonb(OLD)), 'updated_at');

    v_allowed := CASE
        WHEN OLD.status = 'pending'  AND NEW.status = 'pending'
            THEN ARRAY['proposed_changes']
        WHEN OLD.status = 'pending'  AND NEW.status IN ('approved', 'rejected')
            THEN ARRAY['status', 'decided_by', 'decided_at', 'decision_note']
        WHEN OLD.status = 'pending'  AND NEW.status = 'superseded'
            THEN ARRAY['status', 'decided_by', 'decided_at', 'superseded_at', 'superseded_reason']
        WHEN OLD.status = 'approved' AND NEW.status = 'applied'
            THEN ARRAY['status', 'applied_revision_id', 'applied_by', 'applied_at',
                       'applied_content_version']
        WHEN OLD.status = 'approved' AND NEW.status = 'superseded'
            THEN ARRAY['status', 'superseded_at', 'superseded_reason']
        WHEN OLD.status = 'approved' AND NEW.status = 'approved'
            THEN ARRAY[]::text[]
        ELSE NULL
    END;

    IF v_allowed IS NULL THEN
        RAISE EXCEPTION 'correction % cannot go from % to %', OLD.correction_id, OLD.status, NEW.status
            USING ERRCODE = 'MQ004';
    END IF;

    IF NOT (v_changed <@ v_allowed) THEN
        RAISE EXCEPTION 'correction % (%): columns % cannot change on % -> %',
            OLD.correction_id, OLD.status,
            (SELECT array_agg(c) FROM unnest(v_changed) c WHERE c <> ALL (v_allowed)),
            OLD.status, NEW.status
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

-- -----------------------------------------------------------------------------
-- question_revisions (V3)
--
-- BEFORE INSERT: lock the question, refuse if its content already changed in
-- this transaction (the snapshot would not be the pre-change state), refuse
-- correction links not made by apply_question_correction, then write the
-- snapshot and the transaction id.
-- -----------------------------------------------------------------------------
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

    IF q.content_xact_id = pg_current_xact_id() THEN
        RAISE EXCEPTION 'question % was created or already changed in this transaction; '
                        'insert the revision before changing the content', NEW.question_id
            USING ERRCODE = 'MQ004';
    END IF;

    IF NEW.correction_id IS NOT NULL
       AND current_setting('mcq.applying_correction', true)
           IS DISTINCT FROM NEW.correction_id::text THEN
        RAISE EXCEPTION 'revisions can be linked to a correction only by apply_question_correction()'
            USING ERRCODE = 'MQ004';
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
    NEW.revision_xact_id         := pg_current_xact_id();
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

-- V3, at COMMIT: a revision must be followed, in its own transaction, by the
-- content change it describes (version = previous + 1, changed by this txn).
-- Rejects standalone revisions and revisions written "in advance".
CREATE OR REPLACE FUNCTION question_revisions_require_change()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    v_version INTEGER;
    v_xact    XID8;
BEGIN
    SELECT content_version, content_xact_id INTO v_version, v_xact
    FROM questions WHERE question_id = NEW.question_id;

    IF v_xact IS DISTINCT FROM NEW.revision_xact_id
       OR v_version IS DISTINCT FROM NEW.previous_content_version + 1 THEN
        RAISE EXCEPTION 'revision % of question % is not followed by a content change in the same transaction',
            NEW.revision_id, NEW.question_id
            USING ERRCODE = 'MQ004',
                  HINT = 'A revision records the state immediately before a content change; '
                         'insert it and change the question in one transaction.';
    END IF;
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER question_revisions_require_change
    AFTER INSERT ON question_revisions
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION question_revisions_require_change();

-- V3, at COMMIT: a content-version bump requires a revision of the replaced
-- version written in THIS transaction (V2 accepted one from any transaction).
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
                     AND previous_content_version = v_version - 1
                     AND revision_xact_id = pg_current_xact_id()) THEN
        RAISE EXCEPTION 'question % content changed to version % without a revision of version % in this transaction',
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
-- Correction workflow functions (V3: SECURITY DEFINER; mcq_app has no direct
-- UPDATE on question_corrections).
-- -----------------------------------------------------------------------------

-- Approve or reject a pending correction. decided_at is set by the database.
CREATE OR REPLACE FUNCTION decide_question_correction(
    p_correction_id BIGINT,
    p_decision      TEXT,
    p_decided_by    TEXT,
    p_note          TEXT DEFAULT NULL)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
    c question_corrections%ROWTYPE;
BEGIN
    IF p_decision IS NULL OR p_decision NOT IN ('approved', 'rejected') THEN
        RAISE EXCEPTION 'decision must be approved or rejected, got %', p_decision
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF p_decided_by IS NULL OR btrim(p_decided_by) = '' THEN
        RAISE EXCEPTION 'p_decided_by is required' USING ERRCODE = 'invalid_parameter_value';
    END IF;

    SELECT * INTO c FROM question_corrections WHERE correction_id = p_correction_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'correction % does not exist', p_correction_id USING ERRCODE = 'no_data_found';
    END IF;
    IF c.status <> 'pending' THEN
        RAISE EXCEPTION 'correction % is already % (decided by % at %)',
            p_correction_id, c.status, c.decided_by, c.decided_at
            USING ERRCODE = 'MQ004';
    END IF;

    UPDATE question_corrections
    SET status = p_decision, decided_by = p_decided_by, decision_note = p_note
    WHERE correction_id = p_correction_id;
    RETURN p_decision;
END;
$$;

-- Edit the proposal of a pending correction (V2 allowed a direct UPDATE).
CREATE OR REPLACE FUNCTION revise_correction_proposal(
    p_correction_id    BIGINT,
    p_proposed_changes JSONB)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
    v_status TEXT;
BEGIN
    SELECT status INTO v_status FROM question_corrections
    WHERE correction_id = p_correction_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'correction % does not exist', p_correction_id USING ERRCODE = 'no_data_found';
    END IF;
    IF v_status <> 'pending' THEN
        RAISE EXCEPTION 'correction % is %; proposals can only be edited while pending',
            p_correction_id, v_status USING ERRCODE = 'MQ004';
    END IF;
    UPDATE question_corrections SET proposed_changes = p_proposed_changes
    WHERE correction_id = p_correction_id;
END;
$$;

-- -----------------------------------------------------------------------------
-- apply_question_correction (V3)
-- Runs in the caller's transaction. All of the following commit or roll back
-- together:
--   1. lock the correction and the question
--   2. if the question changed since the validation (or the base is unknown),
--      mark the correction 'superseded'                       -> 'superseded'
--   3. in a subtransaction: write the revision (pre-change snapshot), update
--      the question and its options; if the content is in fact unchanged,
--      roll the subtransaction back and mark 'superseded'     -> 'no_change'
--   4. mark the correction 'applied'; supersede other open corrections made
--      against older content                                  -> 'applied'
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION apply_question_correction(
    p_correction_id BIGINT,
    p_applied_by    TEXT)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
    c            question_corrections%ROWTYPE;
    v_version    INTEGER;
    v_revision   BIGINT;
    v_new        INTEGER;
    v_changes    JSONB;
    v_no_change  BOOLEAN := false;
BEGIN
    IF p_applied_by IS NULL OR btrim(p_applied_by) = '' THEN
        RAISE EXCEPTION 'p_applied_by is required' USING ERRCODE = 'invalid_parameter_value';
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

    IF c.base_content_version IS NULL OR v_version <> c.base_content_version THEN
        UPDATE question_corrections
        SET status = 'superseded',
            superseded_reason = format('question is at version %s, correction was made against %s',
                                       v_version, coalesce(c.base_content_version::text, 'an unknown version'))
        WHERE correction_id = p_correction_id;
        RETURN 'superseded';
    END IF;

    v_changes := c.proposed_changes;

    BEGIN
        PERFORM set_config('mcq.applying_correction', c.correction_id::text, true);
        INSERT INTO question_revisions (question_id, correction_id, change_reason, changed_by)
        VALUES (c.question_id, c.correction_id,
                format('applied correction %s (validation %s)', c.correction_id, c.validation_id),
                p_applied_by)
        RETURNING revision_id INTO v_revision;
        PERFORM set_config('mcq.applying_correction', '', true);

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
        IF v_new = v_version THEN
            RAISE EXCEPTION 'no content change' USING ERRCODE = 'MQ900';  -- internal
        END IF;
    EXCEPTION WHEN SQLSTATE 'MQ900' THEN
        v_no_change := true;   -- subtransaction rolled back: no revision, no edits
    END;

    IF v_no_change THEN
        UPDATE question_corrections
        SET status = 'superseded',
            superseded_reason = 'no change: the question already matches the proposed changes'
        WHERE correction_id = p_correction_id;
        RETURN 'no_change';
    END IF;

    UPDATE question_corrections
    SET status = 'applied',
        applied_revision_id = v_revision,
        applied_by = p_applied_by,
        applied_content_version = v_new
    WHERE correction_id = p_correction_id;

    UPDATE question_corrections
    SET status = 'superseded',
        decided_by = coalesce(decided_by, 'system'),
        superseded_reason = format('superseded by correction %s', p_correction_id)
    WHERE question_id = c.question_id
      AND status IN ('pending', 'approved')
      AND correction_id <> p_correction_id
      AND (base_content_version IS NULL OR base_content_version < v_new);

    RETURN 'applied';
END;
$$;

-- =============================================================================
-- 9. question_embeddings
-- V3: unchanged structure. History is protected by privileges (mcq_app has
-- no DELETE) and by a DELETE guard that admits only owner-level roles,
-- which includes ON DELETE CASCADE from questions.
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

CREATE UNIQUE INDEX question_embeddings_active_key
    ON question_embeddings (question_id, model_name, content_type)
    WHERE is_active;
CREATE INDEX question_embeddings_hnsw_cosine_idx
    ON question_embeddings USING hnsw (embedding vector_cosine_ops)
    WITH (m = 16, ef_construction = 64)
    WHERE is_active;
CREATE INDEX question_embeddings_model_type_idx
    ON question_embeddings (model_name, content_type)
    WHERE is_active;
CREATE INDEX question_embeddings_history_idx
    ON question_embeddings (question_id, model_name, content_type, created_at DESC);

CREATE OR REPLACE FUNCTION question_embeddings_before_insert()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    v_version INTEGER;
    v_hash    CHAR(64);
BEGIN
    IF NOT NEW.is_active THEN
        RETURN NEW;
    END IF;

    SELECT content_version, content_hash INTO v_version, v_hash
    FROM questions WHERE question_id = NEW.question_id
    FOR NO KEY UPDATE;
    IF NOT FOUND THEN
        RETURN NEW;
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

-- V3: only owner-level roles may delete embeddings (retention purges, and
-- ON DELETE CASCADE from questions, which runs as the table owner).
CREATE OR REPLACE FUNCTION question_embeddings_guard_delete()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NOT current_role_owns('question_embeddings'::regclass) THEN
        RAISE EXCEPTION 'embedding % cannot be deleted by role %; history is retained',
            OLD.embedding_id, current_user
            USING ERRCODE = 'MQ003';
    END IF;
    RETURN OLD;
END;
$$;

CREATE TRIGGER question_embeddings_guard_delete
    BEFORE DELETE ON question_embeddings
    FOR EACH ROW EXECUTE FUNCTION question_embeddings_guard_delete();

-- =============================================================================
-- 10. generated_question_references
-- V3: references can only be written in the transaction that created the
-- generated question; source version/hash may be NULL only for legacy rows.
-- =============================================================================
CREATE TABLE generated_question_references (
    reference_id            BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    generated_question_id   BIGINT NOT NULL REFERENCES questions (question_id) ON DELETE RESTRICT,
    source_question_id      BIGINT NOT NULL REFERENCES questions (question_id) ON DELETE RESTRICT,
    source_content_version  INTEGER,
    source_content_hash     CHAR(64),
    similarity_score        REAL,
    retrieval_rank          INTEGER,
    created_at              TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT generated_question_references_not_self
        CHECK (generated_question_id <> source_question_id),
    CONSTRAINT generated_question_references_rank_check
        CHECK (retrieval_rank IS NULL OR retrieval_rank >= 1),
    CONSTRAINT generated_question_references_source_hash_format
        CHECK (source_content_hash ~ '^[0-9a-f]{64}$'),
    CONSTRAINT generated_question_references_source_ref_check          -- V3
        CHECK ((source_content_version IS NULL) = (source_content_hash IS NULL)),
    CONSTRAINT generated_question_references_pair_key
        UNIQUE (generated_question_id, source_question_id),
    CONSTRAINT generated_question_references_rank_key
        UNIQUE (generated_question_id, retrieval_rank)
);

CREATE INDEX generated_question_references_source_idx
    ON generated_question_references (source_question_id);

CREATE OR REPLACE FUNCTION generated_question_references_before_insert()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    v_generated_type TEXT;
    v_generated_ver  INTEGER;
    v_generated_xact XID8;
    v_source_type    TEXT;
BEGIN
    SELECT source_type, content_version, content_xact_id
    INTO v_generated_type, v_generated_ver, v_generated_xact
    FROM questions WHERE question_id = NEW.generated_question_id;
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

    -- V3: provenance is recorded when the question is generated, not later.
    -- (version 1 + last content change in this transaction <=> the generated
    --  question was created in this transaction.)
    IF v_generated_ver <> 1 OR v_generated_xact <> pg_current_xact_id() THEN
        RAISE EXCEPTION 'references for generated question % must be written in the transaction that created it',
            NEW.generated_question_id USING ERRCODE = 'MQ004';
    END IF;

    IF NEW.source_content_version IS NULL OR NEW.source_content_hash IS NULL THEN
        RAISE EXCEPTION 'source_content_version and source_content_hash are required'
            USING ERRCODE = 'not_null_violation';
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
-- 11. background_jobs  (columns unchanged from V2)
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
    locked_by              TEXT,
    locked_at              TIMESTAMPTZ,
    lease_token            UUID,
    lease_expires_at       TIMESTAMPTZ,
    heartbeat_at           TIMESTAMPTZ,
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
    CONSTRAINT background_jobs_queued_attempts_check
        CHECK (status <> 'queued' OR attempts < max_attempts),
    CONSTRAINT background_jobs_lock_check
        CHECK ((status = 'running') = (locked_by IS NOT NULL AND locked_at IS NOT NULL
                                       AND lease_token IS NOT NULL
                                       AND lease_expires_at IS NOT NULL
                                       AND heartbeat_at IS NOT NULL)),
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

-- V3: new jobs always start queued with a clean lease and no outcome.
CREATE OR REPLACE FUNCTION background_jobs_insert_check()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.status <> 'queued' OR NEW.attempts <> 0
       OR NEW.locked_by IS NOT NULL OR NEW.lease_token IS NOT NULL
       OR NEW.result IS NOT NULL OR NEW.finished_at IS NOT NULL OR NEW.last_error IS NOT NULL THEN
        RAISE EXCEPTION 'new jobs must be queued with no attempts, lease or outcome'
            USING ERRCODE = 'MQ004';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER background_jobs_insert_check
    BEFORE INSERT ON background_jobs
    FOR EACH ROW EXECUTE FUNCTION background_jobs_insert_check();

-- Lease guard (V3). Applies to every UPDATE by every role. Lease checks use
-- clock_timestamp() (wall clock at the moment of the check), never now()
-- (transaction start), so a long-running transaction cannot act on a lease
-- that has expired since it began.
--   * only FK columns changed (ON DELETE SET NULL): allowed
--   * terminal jobs: frozen
--   * queued  -> running (claim: attempts + 1, live lease) | queued | cancelled
--   * running, caller presents the token AND lease not expired: allowed;
--       running -> running may only touch heartbeat_at / lease_expires_at
--   * running, lease expired, -> queued | failed: allowed (recovery)
--   * anything else on a running job: MQ002
CREATE OR REPLACE FUNCTION background_jobs_guard()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    v_ignore  CONSTANT TEXT[] := ARRAY['question_id', 'generation_request_id', 'updated_at'];
    v_now     TIMESTAMPTZ := clock_timestamp();
    v_owner   BOOLEAN;
    v_live    BOOLEAN;
    v_changed TEXT[];
BEGIN
    IF (to_jsonb(NEW) - v_ignore) = (to_jsonb(OLD) - v_ignore) THEN
        RETURN NEW;
    END IF;

    IF OLD.status IN ('succeeded', 'failed', 'cancelled') THEN
        RAISE EXCEPTION 'job % is % and cannot change', OLD.job_id, OLD.status
            USING ERRCODE = 'MQ004';
    END IF;

    IF OLD.status = 'queued' THEN
        IF NEW.status = 'running' THEN
            IF NEW.attempts <> OLD.attempts + 1 OR NEW.lease_expires_at <= v_now THEN
                RAISE EXCEPTION 'invalid claim of job %', OLD.job_id USING ERRCODE = 'MQ004';
            END IF;
            RETURN NEW;
        END IF;
        IF NEW.status IN ('queued', 'cancelled') THEN
            RETURN NEW;
        END IF;
        RAISE EXCEPTION 'job % cannot go from queued to %', OLD.job_id, NEW.status
            USING ERRCODE = 'MQ004';
    END IF;

    -- OLD.status = 'running'
    v_owner := current_setting('mcq.lease_token', true) = OLD.lease_token::text;
    v_live  := OLD.lease_expires_at > v_now;

    IF v_owner AND v_live THEN
        IF NEW.status = 'running' THEN
            v_changed := jsonb_changed_keys(to_jsonb(NEW) - v_ignore, to_jsonb(OLD) - v_ignore);
            IF NOT (v_changed <@ ARRAY['heartbeat_at', 'lease_expires_at']) THEN
                RAISE EXCEPTION 'lease of job % cannot be transferred or altered in place (%)',
                    OLD.job_id, v_changed USING ERRCODE = 'MQ002';
            END IF;
        END IF;
        RETURN NEW;
    END IF;

    IF NOT v_live AND NEW.status IN ('queued', 'failed') THEN
        RETURN NEW;  -- recovery of an expired lease
    END IF;

    IF v_owner THEN
        RAISE EXCEPTION 'lease on job % expired at %', OLD.job_id, OLD.lease_expires_at
            USING ERRCODE = 'MQ002';
    END IF;
    RAISE EXCEPTION 'job % is leased to % (token not presented)', OLD.job_id, OLD.locked_by
        USING ERRCODE = 'MQ002';
END;
$$;

CREATE TRIGGER background_jobs_guard
    BEFORE UPDATE ON background_jobs
    FOR EACH ROW EXECUTE FUNCTION background_jobs_guard();

-- -----------------------------------------------------------------------------
-- Job lifecycle API (V3: SECURITY DEFINER, fixed search_path, EXECUTE
-- granted to mcq_app only; mcq_app has no UPDATE on background_jobs).
--
-- Call claim / heartbeat / recover each in their own short transaction.
-- Call complete / fail inside the transaction that writes the job's results.
-- Use READ COMMITTED.
-- -----------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION validate_lease_duration(p INTERVAL)
RETURNS void
LANGUAGE plpgsql
IMMUTABLE
AS $$
BEGIN
    IF p IS NULL OR p <= interval '0' OR p > interval '1 hour' THEN
        RAISE EXCEPTION 'lease duration must be > 0 and <= 1 hour, got %', p
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
END;
$$;

-- Lock the job row (waiting if another transaction holds it), then verify
-- the caller's lease: status running, token matches, lease not expired at
-- the moment of the check. Sets mcq.lease_token for the guard trigger.
-- Internal: EXECUTE is revoked from PUBLIC.
CREATE OR REPLACE FUNCTION lock_leased_job(p_job_id BIGINT, p_lease_token UUID)
RETURNS background_jobs
LANGUAGE plpgsql
AS $$
DECLARE
    j background_jobs%ROWTYPE;
BEGIN
    SELECT * INTO j FROM background_jobs WHERE job_id = p_job_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'job % does not exist', p_job_id USING ERRCODE = 'no_data_found';
    END IF;
    IF j.status <> 'running' OR p_lease_token IS NULL OR j.lease_token IS DISTINCT FROM p_lease_token THEN
        RAISE EXCEPTION 'lease on job % lost: job is % and the token does not match', p_job_id, j.status
            USING ERRCODE = 'MQ002';
    END IF;
    IF j.lease_expires_at <= clock_timestamp() THEN
        RAISE EXCEPTION 'lease on job % expired at %', p_job_id, j.lease_expires_at
            USING ERRCODE = 'MQ002';
    END IF;
    PERFORM set_config('mcq.lease_token', p_lease_token::text, true);
    RETURN j;
END;
$$;

CREATE OR REPLACE FUNCTION claim_background_job(
    p_worker_id      TEXT,
    p_lease_duration INTERVAL DEFAULT interval '5 minutes',
    p_job_types      TEXT[]   DEFAULT NULL)
RETURNS SETOF background_jobs
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
    v_now TIMESTAMPTZ;
BEGIN
    IF p_worker_id IS NULL OR btrim(p_worker_id) = '' THEN
        RAISE EXCEPTION 'worker id is required' USING ERRCODE = 'invalid_parameter_value';
    END IF;
    PERFORM validate_lease_duration(p_lease_duration);
    v_now := clock_timestamp();

    RETURN QUERY
    WITH next_job AS (
        SELECT b.job_id
        FROM background_jobs b
        WHERE b.status = 'queued'
          AND b.run_after <= v_now
          AND (p_job_types IS NULL OR b.job_type = ANY (p_job_types))
        ORDER BY b.priority DESC, b.run_after, b.job_id
        LIMIT 1
        FOR UPDATE SKIP LOCKED
    )
    UPDATE background_jobs j
    SET status           = 'running',
        locked_by        = p_worker_id,
        locked_at        = v_now,
        heartbeat_at     = v_now,
        lease_token      = gen_random_uuid(),
        lease_expires_at = v_now + p_lease_duration,
        attempts         = j.attempts + 1
    FROM next_job
    WHERE j.job_id = next_job.job_id
    RETURNING j.*;
END;
$$;

CREATE OR REPLACE FUNCTION heartbeat_background_job(
    p_job_id         BIGINT,
    p_lease_token    UUID,
    p_lease_duration INTERVAL DEFAULT interval '5 minutes')
RETURNS TIMESTAMPTZ
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
    v_now     TIMESTAMPTZ;
    v_expires TIMESTAMPTZ;
BEGIN
    PERFORM validate_lease_duration(p_lease_duration);
    PERFORM lock_leased_job(p_job_id, p_lease_token);
    v_now := clock_timestamp();
    UPDATE background_jobs
    SET heartbeat_at = v_now, lease_expires_at = v_now + p_lease_duration
    WHERE job_id = p_job_id
    RETURNING lease_expires_at INTO v_expires;
    RETURN v_expires;
END;
$$;

CREATE OR REPLACE FUNCTION complete_background_job(
    p_job_id      BIGINT,
    p_lease_token UUID,
    p_result      JSONB DEFAULT NULL)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
BEGIN
    PERFORM lock_leased_job(p_job_id, p_lease_token);
    UPDATE background_jobs
    SET status = 'succeeded', result = p_result, finished_at = clock_timestamp(), last_error = NULL,
        locked_by = NULL, locked_at = NULL, heartbeat_at = NULL,
        lease_token = NULL, lease_expires_at = NULL
    WHERE job_id = p_job_id;
END;
$$;

CREATE OR REPLACE FUNCTION fail_background_job(
    p_job_id      BIGINT,
    p_lease_token UUID,
    p_error       TEXT,
    p_retryable   BOOLEAN  DEFAULT true,
    p_retry_delay INTERVAL DEFAULT NULL)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
    j        background_jobs%ROWTYPE;
    v_now    TIMESTAMPTZ;
    v_retry  BOOLEAN;
    v_status TEXT;
BEGIN
    IF p_retry_delay IS NOT NULL AND p_retry_delay < interval '0' THEN
        RAISE EXCEPTION 'retry delay cannot be negative' USING ERRCODE = 'invalid_parameter_value';
    END IF;
    j := lock_leased_job(p_job_id, p_lease_token);
    v_now := clock_timestamp();
    v_retry := coalesce(p_retryable, true) AND j.attempts < j.max_attempts;

    UPDATE background_jobs
    SET status      = CASE WHEN v_retry THEN 'queued' ELSE 'failed' END,
        run_after   = CASE WHEN v_retry
                           THEN v_now + coalesce(p_retry_delay,
                                    least(interval '1 hour',
                                          interval '30 seconds' * power(2, greatest(j.attempts - 1, 0))))
                           ELSE run_after END,
        finished_at = CASE WHEN v_retry THEN NULL ELSE v_now END,
        last_error  = p_error,
        locked_by = NULL, locked_at = NULL, heartbeat_at = NULL,
        lease_token = NULL, lease_expires_at = NULL
    WHERE job_id = p_job_id
    RETURNING status INTO v_status;
    RETURN v_status;
END;
$$;

-- V3: cancellation through the API (mcq_app has no UPDATE). A queued job can
-- be cancelled by anyone with EXECUTE; a running job only by its lease holder.
CREATE OR REPLACE FUNCTION cancel_background_job(
    p_job_id      BIGINT,
    p_reason      TEXT,
    p_lease_token UUID DEFAULT NULL)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
    v_status TEXT;
BEGIN
    SELECT status INTO v_status FROM background_jobs WHERE job_id = p_job_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'job % does not exist', p_job_id USING ERRCODE = 'no_data_found';
    END IF;
    IF v_status = 'running' THEN
        PERFORM lock_leased_job(p_job_id, p_lease_token);
    ELSIF v_status <> 'queued' THEN
        RAISE EXCEPTION 'job % is % and cannot be cancelled', p_job_id, v_status
            USING ERRCODE = 'MQ004';
    END IF;

    UPDATE background_jobs
    SET status = 'cancelled', finished_at = clock_timestamp(),
        last_error = 'cancelled: ' || coalesce(p_reason, 'no reason given'),
        locked_by = NULL, locked_at = NULL, heartbeat_at = NULL,
        lease_token = NULL, lease_expires_at = NULL
    WHERE job_id = p_job_id;
END;
$$;

-- Reclaim jobs whose lease has expired. Attempts left -> queued; otherwise
-- terminally failed. Safe to run from several workers at once (SKIP LOCKED).
CREATE OR REPLACE FUNCTION recover_expired_background_jobs(p_limit INTEGER DEFAULT 100)
RETURNS TABLE (recovered_job_id BIGINT, new_status TEXT)
LANGUAGE sql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
    WITH expired AS (
        SELECT b.job_id
        FROM background_jobs b
        WHERE b.status = 'running' AND b.lease_expires_at <= clock_timestamp()
        ORDER BY b.lease_expires_at
        LIMIT least(greatest(coalesce(p_limit, 100), 1), 1000)
        FOR UPDATE SKIP LOCKED
    )
    UPDATE background_jobs j
    SET status      = CASE WHEN j.attempts < j.max_attempts THEN 'queued' ELSE 'failed' END,
        finished_at = CASE WHEN j.attempts < j.max_attempts THEN NULL ELSE clock_timestamp() END,
        run_after   = clock_timestamp(),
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
-- (unchanged from V2)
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
-- Privileges (V3: executed, not suggested)
--
-- mcq_app may read everything, write content through ordinary DML, and use
-- the workflow functions. It has no UPDATE/DELETE on audit tables, no direct
-- UPDATE/DELETE on question_corrections or background_jobs, no DELETE on
-- question_embeddings, and no TRUNCATE/REFERENCES/TRIGGER anywhere.
-- =============================================================================
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM mcq_app;

GRANT SELECT ON ALL TABLES IN SCHEMA public TO mcq_app;

-- Reference data, generation runs, content: ordinary DML. Content changes
-- are still constrained by the hash, revision and option-set triggers.
GRANT INSERT, UPDATE, DELETE ON subjects, topics, generation_requests,
                                questions, question_options TO mcq_app;

-- Insert-only audit and provenance tables.
GRANT INSERT ON validation_results, question_revisions,
                generated_question_references TO mcq_app;

-- Embeddings: insert, and retire (the only UPDATE the guard allows).
-- No DELETE: history is kept.
GRANT INSERT ON question_embeddings TO mcq_app;
GRANT UPDATE (is_active, deactivated_at, deactivation_reason) ON question_embeddings TO mcq_app;

-- Jobs: enqueue only, and only the input columns. Lifecycle via functions.
GRANT INSERT (job_type, priority, payload, question_id, generation_request_id,
              max_attempts, run_after) ON background_jobs TO mcq_app;

-- question_corrections: no direct privileges beyond SELECT. Rows are created
-- by validation_results_open_correction() and changed by the functions below.

-- Workflow functions: SECURITY DEFINER, callable by mcq_app only.
REVOKE ALL ON FUNCTION
    claim_background_job(TEXT, INTERVAL, TEXT[]),
    heartbeat_background_job(BIGINT, UUID, INTERVAL),
    complete_background_job(BIGINT, UUID, JSONB),
    fail_background_job(BIGINT, UUID, TEXT, BOOLEAN, INTERVAL),
    cancel_background_job(BIGINT, TEXT, UUID),
    recover_expired_background_jobs(INTEGER),
    decide_question_correction(BIGINT, TEXT, TEXT, TEXT),
    revise_correction_proposal(BIGINT, JSONB),
    apply_question_correction(BIGINT, TEXT),
    validation_results_open_correction(),
    lock_leased_job(BIGINT, UUID)
FROM PUBLIC;

GRANT EXECUTE ON FUNCTION
    claim_background_job(TEXT, INTERVAL, TEXT[]),
    heartbeat_background_job(BIGINT, UUID, INTERVAL),
    complete_background_job(BIGINT, UUID, JSONB),
    fail_background_job(BIGINT, UUID, TEXT, BOOLEAN, INTERVAL),
    cancel_background_job(BIGINT, TEXT, UUID),
    recover_expired_background_jobs(INTEGER),
    decide_question_correction(BIGINT, TEXT, TEXT, TEXT),
    revise_correction_proposal(BIGINT, JSONB),
    apply_question_correction(BIGINT, TEXT)
TO mcq_app;

-- Verify the result instead of trusting the statements above.
DO $$
DECLARE
    v_bad TEXT;
BEGIN
    SELECT string_agg(format('%s %s', p.privilege, p.tbl), ', ') INTO v_bad
    FROM (VALUES
        ('UPDATE', 'background_jobs'), ('DELETE', 'background_jobs'),
        ('UPDATE', 'question_corrections'), ('DELETE', 'question_corrections'),
        ('INSERT', 'question_corrections'),
        ('UPDATE', 'validation_results'), ('DELETE', 'validation_results'),
        ('UPDATE', 'question_revisions'), ('DELETE', 'question_revisions'),
        ('UPDATE', 'generated_question_references'), ('DELETE', 'generated_question_references'),
        ('DELETE', 'question_embeddings'),
        ('TRUNCATE', 'questions'), ('TRUNCATE', 'question_embeddings'),
        ('TRUNCATE', 'background_jobs'), ('TRIGGER', 'questions')
    ) AS p(privilege, tbl)
    WHERE has_table_privilege('mcq_app', p.tbl, p.privilege);
    IF v_bad IS NOT NULL THEN
        RAISE EXCEPTION 'mcq_app has privileges it must not have: %', v_bad;
    END IF;
    IF has_column_privilege('mcq_app', 'background_jobs', 'status', 'UPDATE')
       OR has_column_privilege('mcq_app', 'background_jobs', 'status', 'INSERT') THEN
        RAISE EXCEPTION 'mcq_app must not write background_jobs.status directly';
    END IF;
    IF has_function_privilege('public', 'complete_background_job(bigint, uuid, jsonb)', 'EXECUTE') THEN
        RAISE EXCEPTION 'job functions must not be executable by PUBLIC';
    END IF;
END;
$$;

RESET ROLE;
