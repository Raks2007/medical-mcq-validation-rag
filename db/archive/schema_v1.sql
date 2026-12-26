-- =============================================================================
-- Medical MCQ Validation and RAG Generation System
-- PostgreSQL schema, V1
--
-- Requires: PostgreSQL 14+ and pgvector 0.5+ (for HNSW indexes).
-- Run in a single transaction:  psql -v ON_ERROR_STOP=1 -1 -f db/archive/schema_v1.sql
--
-- Tables (10):
--   1. subjects                       reference data: medical subjects
--   2. topics                         reference data: topics within a subject
--   3. generation_requests            one RAG generation run
--   4. questions                      every MCQ (MedMCQA-ingested or generated)
--   5. question_options               the four answer options, incl. correctness
--   6. validation_results             LLM validation output per question
--   7. question_revisions             history of corrections applied to questions
--   8. question_embeddings            pgvector embeddings for semantic search
--   9. generated_question_references  generated question -> retrieved source questions
--  10. background_jobs                queue for ingestion/validation/embedding/generation
-- =============================================================================

CREATE EXTENSION IF NOT EXISTS vector;

-- -----------------------------------------------------------------------------
-- Shared trigger function: keep updated_at current on mutable tables.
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

-- -----------------------------------------------------------------------------
-- 1. subjects
-- MedMCQA's subject_name (e.g. "Anatomy", "Pharmacology"). Normalised so that
-- RAG retrieval can filter by subject without free-text matching.
-- -----------------------------------------------------------------------------
CREATE TABLE subjects (
    subject_id   BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name         TEXT NOT NULL,
    created_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT subjects_name_not_blank CHECK (btrim(name) <> ''),
    CONSTRAINT subjects_name_key UNIQUE (name)
);

-- -----------------------------------------------------------------------------
-- 2. topics
-- MedMCQA's topic_name, scoped to a subject (the same topic name may exist
-- under two subjects).
-- -----------------------------------------------------------------------------
CREATE TABLE topics (
    topic_id     BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    subject_id   BIGINT NOT NULL REFERENCES subjects (subject_id) ON DELETE RESTRICT,
    name         TEXT NOT NULL,
    created_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT topics_name_not_blank CHECK (btrim(name) <> ''),
    CONSTRAINT topics_subject_name_key UNIQUE (subject_id, name),
    -- Target for the composite FK on questions that guarantees a question's
    -- topic belongs to the question's subject.
    CONSTRAINT topics_topic_subject_key UNIQUE (topic_id, subject_id)
);

-- -----------------------------------------------------------------------------
-- 3. generation_requests
-- One RAG generation run: what was asked for, which model, retrieval
-- parameters, and the run's outcome. Generated questions point back here.
-- -----------------------------------------------------------------------------
CREATE TABLE generation_requests (
    generation_request_id  BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    subject_id             BIGINT REFERENCES subjects (subject_id) ON DELETE RESTRICT,
    topic_id               BIGINT,
    difficulty             TEXT,
    requested_count        INTEGER NOT NULL DEFAULT 1,
    query_text             TEXT,
    model_name             TEXT NOT NULL,
    embedding_model_name   TEXT NOT NULL,
    retrieval_params       JSONB NOT NULL DEFAULT '{}'::jsonb,  -- e.g. {"top_k": 5}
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

-- -----------------------------------------------------------------------------
-- 4. questions
-- Every MCQ, whether ingested from MedMCQA or produced by RAG generation.
-- The stem, explanation and metadata live here; options live in
-- question_options so that correctness is stored per option.
-- -----------------------------------------------------------------------------
CREATE TABLE questions (
    question_id            BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    source_type            TEXT NOT NULL,
    external_id            TEXT,              -- MedMCQA "id" for ingested rows
    dataset_split          TEXT,              -- MedMCQA train / validation / test
    generation_request_id  BIGINT REFERENCES generation_requests (generation_request_id)
                               ON DELETE SET NULL,
    question_text          TEXT NOT NULL,
    explanation            TEXT,
    choice_type            TEXT NOT NULL DEFAULT 'single',
    subject_id             BIGINT NOT NULL REFERENCES subjects (subject_id) ON DELETE RESTRICT,
    topic_id               BIGINT,
    difficulty             TEXT,
    status                 TEXT NOT NULL DEFAULT 'pending_validation',
    -- SHA-256 (hex) of the normalised question content. V1: computed by the
    -- application on insert/update and used to detect stale embeddings.
    content_hash           CHAR(64) NOT NULL,
    created_at             TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at             TIMESTAMPTZ NOT NULL DEFAULT now(),

    CONSTRAINT questions_source_type_check
        CHECK (source_type IN ('medmcqa', 'generated', 'manual')),
    CONSTRAINT questions_external_id_check
        CHECK (source_type <> 'medmcqa' OR external_id IS NOT NULL),
    CONSTRAINT questions_dataset_split_check
        CHECK (dataset_split IS NULL OR dataset_split IN ('train', 'validation', 'test')),
    CONSTRAINT questions_generation_request_check
        CHECK (generation_request_id IS NULL OR source_type = 'generated'),
    CONSTRAINT questions_text_not_blank
        CHECK (btrim(question_text) <> ''),
    CONSTRAINT questions_choice_type_check
        CHECK (choice_type IN ('single', 'multi')),
    CONSTRAINT questions_difficulty_check
        CHECK (difficulty IS NULL OR difficulty IN ('easy', 'medium', 'hard')),
    CONSTRAINT questions_status_check
        CHECK (status IN ('pending_validation', 'validated', 'flagged',
                          'corrected', 'rejected')),
    CONSTRAINT questions_content_hash_format
        CHECK (content_hash ~ '^[0-9a-f]{64}$'),
    -- The topic, when present, must belong to the question's subject.
    CONSTRAINT questions_topic_fk
        FOREIGN KEY (topic_id, subject_id) REFERENCES topics (topic_id, subject_id)
        ON DELETE RESTRICT
);

-- A MedMCQA row is ingested at most once (makes ingestion idempotent).
CREATE UNIQUE INDEX questions_source_external_id_key
    ON questions (source_type, external_id)
    WHERE external_id IS NOT NULL;

-- RAG metadata filters and validation work queues.
CREATE INDEX questions_subject_topic_idx  ON questions (subject_id, topic_id);
CREATE INDEX questions_difficulty_idx     ON questions (difficulty) WHERE difficulty IS NOT NULL;
CREATE INDEX questions_status_idx         ON questions (status);
CREATE INDEX questions_generation_request_idx
    ON questions (generation_request_id) WHERE generation_request_id IS NOT NULL;

CREATE TRIGGER questions_set_updated_at
    BEFORE UPDATE ON questions
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- -----------------------------------------------------------------------------
-- 5. question_options
-- The four answer options (A-D). Correctness is a per-option flag, which
-- covers MedMCQA's single-answer questions and leaves room for 'multi'.
-- -----------------------------------------------------------------------------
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

-- Option-set integrity, checked at COMMIT (deferred) so a question and its
-- options can be written in any order inside one transaction:
--   * exactly four options (A-D)
--   * at least one correct option
--   * a 'single' choice question has exactly one correct option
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
        RETURN;  -- question was deleted in this transaction; nothing to check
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
    IF TG_OP IN ('INSERT', 'UPDATE') AND
       (TG_OP = 'INSERT' OR NEW.question_id IS DISTINCT FROM OLD.question_id) THEN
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

-- Fires for new questions too, so a question cannot be committed without options.
CREATE CONSTRAINT TRIGGER questions_option_set_check
    AFTER INSERT OR UPDATE OF choice_type ON questions
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION trg_check_options_from_question();

-- -----------------------------------------------------------------------------
-- 6. validation_results
-- One row per LLM validation of a question. Holds the verdict, the suggested
-- correction and the raw details, plus the review state of that correction.
-- -----------------------------------------------------------------------------
CREATE TABLE validation_results (
    validation_id             BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    question_id               BIGINT NOT NULL REFERENCES questions (question_id) ON DELETE CASCADE,
    model_name                TEXT NOT NULL,
    prompt_version            TEXT NOT NULL,
    validation_status         TEXT NOT NULL,
    is_answer_correct         BOOLEAN,
    suggested_correct_option  CHAR(1),
    confidence                NUMERIC(4, 3),
    -- Proposed edits, e.g. {"question_text": "...", "explanation": "...",
    --                        "options": {"B": "..."}}
    suggested_corrections     JSONB,
    -- Full LLM output, reasoning, token usage, latency, etc.
    validation_details        JSONB NOT NULL DEFAULT '{}'::jsonb,
    correction_status         TEXT NOT NULL DEFAULT 'none',
    reviewed_by               TEXT,
    reviewed_at               TIMESTAMPTZ,
    created_at                TIMESTAMPTZ NOT NULL DEFAULT now(),

    CONSTRAINT validation_results_status_check
        CHECK (validation_status IN ('valid', 'invalid', 'needs_review', 'error')),
    CONSTRAINT validation_results_suggested_option_check
        CHECK (suggested_correct_option IS NULL
               OR suggested_correct_option IN ('A', 'B', 'C', 'D')),
    CONSTRAINT validation_results_confidence_check
        CHECK (confidence IS NULL OR confidence BETWEEN 0 AND 1),
    CONSTRAINT validation_results_correction_status_check
        CHECK (correction_status IN ('none', 'pending', 'approved', 'rejected', 'applied')),
    -- A correction can only be pending review if something was suggested.
    CONSTRAINT validation_results_correction_present_check
        CHECK (correction_status = 'none'
               OR suggested_corrections IS NOT NULL
               OR suggested_correct_option IS NOT NULL),
    CONSTRAINT validation_results_review_check
        CHECK ((correction_status IN ('approved', 'rejected', 'applied'))
               = (reviewed_at IS NOT NULL))
);

-- Latest validation per question; the review queue.
CREATE INDEX validation_results_question_created_idx
    ON validation_results (question_id, created_at DESC);
CREATE INDEX validation_results_pending_review_idx
    ON validation_results (created_at)
    WHERE correction_status IN ('pending', 'approved');

-- -----------------------------------------------------------------------------
-- 7. question_revisions
-- History of changes to a question. A row stores the state BEFORE a
-- correction was applied, plus why, by whom, and which validation prompted it.
-- -----------------------------------------------------------------------------
CREATE TABLE question_revisions (
    revision_id             BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    question_id             BIGINT NOT NULL REFERENCES questions (question_id) ON DELETE CASCADE,
    revision_number         INTEGER NOT NULL,
    validation_id           BIGINT REFERENCES validation_results (validation_id) ON DELETE SET NULL,
    previous_question_text  TEXT NOT NULL,
    previous_explanation    TEXT,
    -- Previous options, e.g. [{"label":"A","text":"...","is_correct":false}, ...]
    previous_options        JSONB,
    previous_content_hash   CHAR(64),
    change_reason           TEXT NOT NULL,
    changed_by              TEXT NOT NULL,
    created_at              TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT question_revisions_number_check CHECK (revision_number >= 1),
    CONSTRAINT question_revisions_question_number_key UNIQUE (question_id, revision_number)
);

CREATE INDEX question_revisions_validation_idx
    ON question_revisions (validation_id) WHERE validation_id IS NOT NULL;

-- -----------------------------------------------------------------------------
-- 8. question_embeddings
-- Vector embeddings for semantic search. One row per (question, embedding
-- model, content type). content_hash records which version of the question
-- text the vector was computed from, so stale vectors can be found.
--
-- Dimension 768 is an assumption (typical biomedical sentence-embedding
-- models). Change it to match the chosen model before first deployment.
-- -----------------------------------------------------------------------------
CREATE TABLE question_embeddings (
    embedding_id   BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    question_id    BIGINT NOT NULL REFERENCES questions (question_id) ON DELETE CASCADE,
    model_name     TEXT NOT NULL,
    content_type   TEXT NOT NULL DEFAULT 'question_with_options',
    embedding      vector(768) NOT NULL,
    content_hash   CHAR(64) NOT NULL,
    created_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT question_embeddings_content_type_check
        CHECK (content_type IN ('question', 'question_with_options', 'explanation')),
    CONSTRAINT question_embeddings_content_hash_format
        CHECK (content_hash ~ '^[0-9a-f]{64}$'),
    CONSTRAINT question_embeddings_question_model_type_key
        UNIQUE (question_id, model_name, content_type)
);

-- Approximate nearest-neighbour search by cosine distance (operator <=>).
CREATE INDEX question_embeddings_hnsw_cosine_idx
    ON question_embeddings USING hnsw (embedding vector_cosine_ops)
    WITH (m = 16, ef_construction = 64);

-- Restrict a search to one model / content type.
CREATE INDEX question_embeddings_model_type_idx
    ON question_embeddings (model_name, content_type);

-- -----------------------------------------------------------------------------
-- 9. generated_question_references
-- Which retrieved source questions were used as RAG context for each
-- generated question, with the retrieval score and rank.
-- -----------------------------------------------------------------------------
CREATE TABLE generated_question_references (
    reference_id           BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    generated_question_id  BIGINT NOT NULL REFERENCES questions (question_id) ON DELETE CASCADE,
    source_question_id     BIGINT NOT NULL REFERENCES questions (question_id) ON DELETE CASCADE,
    similarity_score       REAL,
    retrieval_rank         INTEGER,
    created_at             TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT generated_question_references_not_self
        CHECK (generated_question_id <> source_question_id),
    CONSTRAINT generated_question_references_rank_check
        CHECK (retrieval_rank IS NULL OR retrieval_rank >= 1),
    CONSTRAINT generated_question_references_pair_key
        UNIQUE (generated_question_id, source_question_id)
);

-- "Which generated questions used this source?" (the pair key covers the
-- generated_question_id direction).
CREATE INDEX generated_question_references_source_idx
    ON generated_question_references (source_question_id);

-- -----------------------------------------------------------------------------
-- 10. background_jobs
-- A PostgreSQL-backed job queue for ingestion, validation, embedding and
-- generation. Workers claim jobs with SELECT ... FOR UPDATE SKIP LOCKED.
-- -----------------------------------------------------------------------------
CREATE TABLE background_jobs (
    job_id                 BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    job_type               TEXT NOT NULL,
    status                 TEXT NOT NULL DEFAULT 'queued',
    priority               SMALLINT NOT NULL DEFAULT 0,      -- higher runs first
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
    CONSTRAINT background_jobs_lock_check
        CHECK ((status = 'running') = (locked_by IS NOT NULL AND locked_at IS NOT NULL)),
    CONSTRAINT background_jobs_finished_check
        CHECK ((status IN ('succeeded', 'failed', 'cancelled')) = (finished_at IS NOT NULL))
);

-- Claim queue: matches the ORDER BY of the claim query below.
CREATE INDEX background_jobs_claim_idx
    ON background_jobs (priority DESC, run_after, job_id)
    WHERE status = 'queued';

-- Find jobs that have been running too long (crashed workers).
CREATE INDEX background_jobs_running_idx
    ON background_jobs (locked_at)
    WHERE status = 'running';

CREATE INDEX background_jobs_question_idx
    ON background_jobs (question_id) WHERE question_id IS NOT NULL;
CREATE INDEX background_jobs_generation_request_idx
    ON background_jobs (generation_request_id) WHERE generation_request_id IS NOT NULL;

CREATE TRIGGER background_jobs_set_updated_at
    BEFORE UPDATE ON background_jobs
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();
