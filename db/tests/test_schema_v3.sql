-- =============================================================================
-- V3 targeted test cases
--
-- Run as a superuser on a FRESH database, after db/roles_v3.sql and
-- db/schema_v3.sql:
--
--   psql -d mcq_test -f db/tests/test_schema_v3.sql
--
-- (or `npm run test:v3` in db/tests, which runs the same file in PGlite).
--
-- Every block between "-- @@" markers is one transaction (psql autocommits
-- each statement; the PGlite runner executes each block separately).
-- Commit-time (deferred) checks are forced inside a test with
-- SET CONSTRAINTS ALL IMMEDIATE so they can be caught and recorded.
-- Most tests run as mcq_app, the real application role, so they also prove
-- that its privileges are sufficient and no larger than intended.
-- =============================================================================

CREATE TEMP TABLE test_results (n SERIAL, name TEXT, passed BOOLEAN, detail TEXT);
CREATE TEMP TABLE ctx (k TEXT PRIMARY KEY, v TEXT);
GRANT ALL ON test_results, ctx TO mcq_app, mcq_owner;
GRANT USAGE ON SEQUENCE test_results_n_seq TO mcq_app, mcq_owner;

CREATE FUNCTION pg_temp.ok(p_name TEXT, p_cond BOOLEAN, p_detail TEXT DEFAULT '')
RETURNS void LANGUAGE sql AS $$
    INSERT INTO test_results (name, passed, detail) VALUES (p_name, coalesce(p_cond, false), p_detail);
$$;

-- Run p_sql (one statement), force deferred constraints, expect SQLSTATE p_code.
CREATE FUNCTION pg_temp.expect_error(p_name TEXT, p_sql TEXT, p_code TEXT)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    BEGIN
        EXECUTE p_sql;
        SET CONSTRAINTS ALL IMMEDIATE;
        INSERT INTO test_results (name, passed, detail) VALUES (p_name, false, 'no error raised');
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO test_results (name, passed, detail)
        VALUES (p_name, SQLSTATE = p_code, format('[%s] %s', SQLSTATE, SQLERRM));
    END;
END;
$$;

CREATE FUNCTION pg_temp.q(p_ext TEXT) RETURNS BIGINT LANGUAGE sql AS $$
    SELECT question_id FROM questions WHERE external_id = p_ext;
$$;
CREATE FUNCTION pg_temp.c(p_key TEXT) RETURNS TEXT LANGUAGE sql AS $$
    SELECT v FROM ctx WHERE k = p_key;
$$;

-- @@ ------------------------------------------------------------------ setup
SET ROLE mcq_app;
-- @@
BEGIN;
INSERT INTO subjects (name) VALUES ('Anatomy');
INSERT INTO generation_requests (subject_id, model_name, embedding_model_name)
SELECT subject_id, 'llm', 'emb' FROM subjects WHERE name = 'Anatomy';
INSERT INTO questions (source_type, external_id, question_text, subject_id)
SELECT 'medmcqa', e, 'Question ' || e || '?', s.subject_id
FROM subjects s, unnest(ARRAY['q1', 'q2', 'q3', 'q4']) e WHERE s.name = 'Anatomy';
INSERT INTO question_options (question_id, option_label, option_text, is_correct)
SELECT q.question_id, l, 'Option ' || l, l = 'A'
FROM questions q, unnest(ARRAY['A', 'B', 'C', 'D']) l;
COMMIT;
-- @@
SELECT pg_temp.ok('setup: four questions at content_version 1 (inserted as mcq_app)',
    (SELECT count(*) = 4 AND bool_and(content_version = 1) FROM questions));

-- @@ ===================================================== FIX 2: revisions
SELECT pg_temp.expect_error('standalone revision insertion is rejected at commit',
    format($s$INSERT INTO question_revisions (question_id, change_reason, changed_by)
              VALUES (%s, 'prepared in advance', 'editor')$s$, pg_temp.q('q1')),
    'MQ004');
-- @@
SELECT pg_temp.ok('standalone revision left nothing behind',
    NOT EXISTS (SELECT 1 FROM question_revisions));
-- @@
SELECT pg_temp.expect_error('content change without a valid revision is rejected at commit',
    format($s$UPDATE question_options SET option_text = 'Changed' WHERE question_id = %s AND option_label = 'B'$s$,
           pg_temp.q('q1')),
    'MQ004');
-- @@
DO $t$
BEGIN
    BEGIN
        UPDATE questions SET question_text = 'Changed first?' WHERE question_id = pg_temp.q('q1');
        INSERT INTO question_revisions (question_id, change_reason, changed_by)
        VALUES (pg_temp.q('q1'), 'too late', 'editor');
        PERFORM pg_temp.ok('revision written after the change is rejected', false, 'no error');
    EXCEPTION WHEN OTHERS THEN
        PERFORM pg_temp.ok('revision written after the change is rejected', SQLSTATE = 'MQ004',
                           format('[%s] %s', SQLSTATE, SQLERRM));
    END;
END;
$t$;
-- @@
DO $t$
BEGIN
    BEGIN
        INSERT INTO question_revisions (question_id, change_reason, changed_by)
        VALUES (pg_temp.q('q1'), 'first', 'editor');
        INSERT INTO question_revisions (question_id, change_reason, changed_by)
        VALUES (pg_temp.q('q1'), 'second', 'editor');
        PERFORM pg_temp.ok('two revisions for one change are rejected', false, 'no error');
    EXCEPTION WHEN OTHERS THEN
        PERFORM pg_temp.ok('two revisions for one change are rejected', SQLSTATE = '23505',
                           format('[%s] %s', SQLSTATE, SQLERRM));
    END;
END;
$t$;
-- @@
SELECT pg_temp.expect_error('revision linked to a correction outside apply_question_correction is rejected',
    format($s$INSERT INTO question_revisions (question_id, correction_id, change_reason, changed_by)
              VALUES (%s, 1, 'forged link', 'editor')$s$, pg_temp.q('q1')),
    'MQ004');
-- @@ one logical manual change: revision + stem + option text + answer key, one transaction
BEGIN;
INSERT INTO question_revisions (question_id, change_reason, changed_by)
VALUES (pg_temp.q('q1'), 'editorial fix', 'editor');
UPDATE questions SET question_text = 'Question q1, reworded?' WHERE question_id = pg_temp.q('q1');
UPDATE question_options SET option_text = 'Option B, reworded' WHERE question_id = pg_temp.q('q1') AND option_label = 'B';
UPDATE question_options SET is_correct = (option_label = 'B') WHERE question_id = pg_temp.q('q1');
COMMIT;
-- @@
SELECT pg_temp.ok('one logical change = exactly one version increment and one revision',
    (SELECT content_version = 2 FROM questions WHERE question_id = pg_temp.q('q1'))
    AND (SELECT count(*) = 1 FROM question_revisions WHERE question_id = pg_temp.q('q1')),
    (SELECT format('version %s, revisions %s', content_version,
                   (SELECT count(*) FROM question_revisions WHERE question_id = pg_temp.q('q1')))
     FROM questions WHERE question_id = pg_temp.q('q1')));
-- @@
SELECT pg_temp.ok('revision snapshot is the state immediately before the change',
    (SELECT previous_content_version = 1
            AND previous_question_text = 'Question q1?'
            AND previous_options -> 0 ->> 'is_correct' = 'true'
            AND previous_options -> 1 ->> 'text' = 'Option B'
            AND revision_xact_id IS NOT NULL
     FROM question_revisions WHERE question_id = pg_temp.q('q1')));
-- @@
SELECT pg_temp.ok('hashes consistent after manual change',
    NOT EXISTS (SELECT 1 FROM find_stale_question_hashes()));

-- @@ ================================================= FIX 4: corrections
DO $t$
DECLARE
    v_q1 BIGINT := pg_temp.q('q1');
    v_q2 BIGINT := pg_temp.q('q2');
BEGIN
    -- c_approve: Q1, change the key to C;  c_reject: Q2;  c_noop: Q3 (already matches)
    INSERT INTO validation_results (question_id, validated_content_version, validated_content_hash,
                                    model_name, prompt_version, validation_status,
                                    is_answer_correct, suggested_correct_option, suggested_corrections)
    SELECT question_id, content_version, content_hash, 'llm', 'p1', 'invalid', false, x.opt, x.sug::jsonb
    FROM questions
    JOIN (VALUES ('q1', 'C', '{"options": {"D": "Option D, fixed"}}'),
                 ('q2', 'B', NULL),
                 ('q3', NULL, '{"question_text": "Question q3?"}'),
                 ('q4', NULL, '{"explanation": "Added explanation"}'))
         AS x(ext, opt, sug) ON x.ext = external_id;
    INSERT INTO ctx SELECT 'corr_' || q.external_id, c.correction_id::text
    FROM question_corrections c JOIN questions q USING (question_id);
END;
$t$;
-- @@
SELECT pg_temp.ok('validations opened four pending corrections (definer trigger; mcq_app cannot insert corrections)',
    (SELECT count(*) = 4 AND bool_and(status = 'pending') FROM question_corrections));
-- @@
SELECT pg_temp.expect_error('mcq_app cannot UPDATE question_corrections directly',
    format($s$UPDATE question_corrections SET status = 'approved', decided_by = 'me' WHERE correction_id = %s$s$,
           pg_temp.c('corr_q1')), '42501');
-- @@
SELECT decide_question_correction(pg_temp.c('corr_q1')::bigint, 'approved', 'dr_a', 'looks right');
SELECT decide_question_correction(pg_temp.c('corr_q2')::bigint, 'rejected', 'dr_b', 'key is correct');
SELECT decide_question_correction(pg_temp.c('corr_q3')::bigint, 'approved', 'dr_a');
SELECT decide_question_correction(pg_temp.c('corr_q4')::bigint, 'approved', 'dr_a');
-- @@
SELECT pg_temp.expect_error('approved correction cannot be re-approved / re-decided',
    format($s$SELECT decide_question_correction(%s, 'rejected', 'dr_c')$s$, pg_temp.c('corr_q1')), 'MQ004');
-- @@
SELECT pg_temp.expect_error('rejected correction cannot be re-decided',
    format($s$SELECT decide_question_correction(%s, 'approved', 'dr_c')$s$, pg_temp.c('corr_q2')), 'MQ004');
-- @@
SELECT pg_temp.expect_error('pending proposal edit refused once approved',
    format($s$SELECT revise_correction_proposal(%s, '{"explanation": "x"}')$s$, pg_temp.c('corr_q1')), 'MQ004');
-- @@ owner-level attempts (defence in depth behind privileges)
RESET ROLE;
-- @@
SELECT pg_temp.expect_error('approved correction metadata (decided_by) cannot be modified, even by owner',
    format($s$UPDATE question_corrections SET decided_by = 'someone_else' WHERE correction_id = %s$s$,
           pg_temp.c('corr_q1')), 'MQ003');
-- @@
SELECT pg_temp.expect_error('approved correction metadata (decided_at backdating) cannot be modified',
    format($s$UPDATE question_corrections SET decided_at = now() - interval '1 year' WHERE correction_id = %s$s$,
           pg_temp.c('corr_q1')), 'MQ003');
-- @@
SELECT pg_temp.expect_error('approved -> rejected is not a valid transition',
    format($s$UPDATE question_corrections SET status = 'rejected' WHERE correction_id = %s$s$,
           pg_temp.c('corr_q1')), 'MQ004');
-- @@
SELECT pg_temp.expect_error('rejected correction metadata (decision_note) cannot be modified',
    format($s$UPDATE question_corrections SET decision_note = 'rewritten' WHERE correction_id = %s$s$,
           pg_temp.c('corr_q2')), 'MQ003');
-- @@
SELECT pg_temp.expect_error('rejected correction cannot be re-approved',
    format($s$UPDATE question_corrections SET status = 'approved' WHERE correction_id = %s$s$,
           pg_temp.c('corr_q2')), 'MQ003');
-- @@
SELECT pg_temp.expect_error('approved -> applied cannot smuggle a decision change',
    format($s$UPDATE question_corrections SET status = 'applied', decided_by = 'x', applied_revision_id = 1,
                  applied_by = 'x', applied_content_version = 9 WHERE correction_id = %s$s$,
           pg_temp.c('corr_q1')), 'MQ003');
-- @@ cross-question applied revision: Q4's correction pointed at Q1's revision
SELECT pg_temp.expect_error('cross-question applied revision assignment is rejected',
    format($s$UPDATE question_corrections
              SET status = 'applied', applied_by = 'x', applied_content_version = 2,
                  applied_revision_id = (SELECT revision_id FROM question_revisions WHERE question_id = %s LIMIT 1)
              WHERE correction_id = %s$s$, pg_temp.q('q1'), pg_temp.c('corr_q4')),
    '23503');
-- @@
SET ROLE mcq_app;
-- @@
SELECT pg_temp.ok('apply_question_correction returns applied',
    apply_question_correction(pg_temp.c('corr_q1')::bigint, 'dr_a') = 'applied');
-- @@
SELECT pg_temp.ok('a logical correction causes exactly one version increment',
    (SELECT content_version = 3 AND status = 'corrected' FROM questions WHERE question_id = pg_temp.q('q1'))
    AND (SELECT option_label = 'C' FROM question_options WHERE question_id = pg_temp.q('q1') AND is_correct)
    AND (SELECT count(*) = 2 FROM question_revisions WHERE question_id = pg_temp.q('q1')),
    (SELECT format('version %s', content_version) FROM questions WHERE question_id = pg_temp.q('q1')));
-- @@
SELECT pg_temp.ok('applied revision belongs to the correction and the same question',
    (SELECT r.question_id = c.question_id AND r.correction_id = c.correction_id
            AND r.previous_content_version = 2 AND c.applied_content_version = 3
     FROM question_corrections c JOIN question_revisions r ON r.revision_id = c.applied_revision_id
     WHERE c.correction_id = pg_temp.c('corr_q1')::bigint));
-- @@
SELECT pg_temp.expect_error('applied correction cannot be applied twice',
    format($s$SELECT apply_question_correction(%s, 'dr_a')$s$, pg_temp.c('corr_q1')), 'MQ004');
-- @@
SELECT pg_temp.ok('correction whose content already matches returns no_change',
    apply_question_correction(pg_temp.c('corr_q3')::bigint, 'dr_a') = 'no_change');
-- @@
SELECT pg_temp.ok('no_change leaves no revision and no version increment',
    (SELECT content_version = 1 FROM questions WHERE question_id = pg_temp.q('q3'))
    AND NOT EXISTS (SELECT 1 FROM question_revisions WHERE question_id = pg_temp.q('q3'))
    AND (SELECT status = 'superseded' FROM question_corrections WHERE correction_id = pg_temp.c('corr_q3')::bigint));

-- @@ ================================================== FIX 5: embeddings
DO $t$
DECLARE
    v_vec vector(768) := array_fill(0.01::real, ARRAY[768])::vector;
BEGIN
    INSERT INTO question_embeddings (question_id, model_name, embedding, content_version, content_hash)
    SELECT question_id, 'emb', v_vec, content_version, content_hash
    FROM questions WHERE external_id IN ('q2', 'q4');
END;
$t$;
-- @@
DO $t$
BEGIN
    INSERT INTO question_embeddings (question_id, model_name, embedding, content_version, content_hash)
    SELECT question_id, 'emb', array_fill(0.02::real, ARRAY[768])::vector, content_version, content_hash
    FROM questions WHERE external_id = 'q2';
END;
$t$;
-- @@
SELECT pg_temp.ok('replacement retires the previous embedding (as mcq_app)',
    (SELECT count(*) = 2 AND count(*) FILTER (WHERE is_active) = 1
            AND count(*) FILTER (WHERE deactivation_reason = 'superseded') = 1
     FROM question_embeddings WHERE question_id = pg_temp.q('q2')));
-- @@
SELECT pg_temp.ok('correction on an embedded question applies (as mcq_app)',
    apply_question_correction(pg_temp.c('corr_q4')::bigint, 'dr_a') = 'applied');
-- @@ (a separate statement: a query does not see changes made by functions it calls)
SELECT pg_temp.ok('content change retires embeddings and enqueues a re-embed job (as mcq_app)',
    (SELECT count(*) = 0 FROM question_embeddings WHERE question_id = pg_temp.q('q4') AND is_active)
    AND (SELECT count(*) = 1 FROM background_jobs WHERE question_id = pg_temp.q('q4') AND job_type = 'embed_question'));
-- @@
SELECT pg_temp.expect_error('mcq_app cannot delete historical embeddings',
    format($s$DELETE FROM question_embeddings WHERE question_id = %s AND NOT is_active$s$, pg_temp.q('q2')),
    '42501');
-- @@
SELECT pg_temp.expect_error('mcq_app cannot reactivate a historical embedding',
    format($s$UPDATE question_embeddings SET is_active = true, deactivated_at = NULL, deactivation_reason = NULL
              WHERE question_id = %s AND NOT is_active$s$, pg_temp.q('q2')),
    'MQ003');
-- @@
RESET ROLE;
-- @@
DO $t$
BEGIN
    SET LOCAL ROLE mcq_owner;
    DELETE FROM question_embeddings
    WHERE question_id = pg_temp.q('q4') AND NOT is_active AND deactivated_at < clock_timestamp();
    PERFORM pg_temp.ok('owner (maintenance) can still purge historical embeddings',
        NOT EXISTS (SELECT 1 FROM question_embeddings WHERE question_id = pg_temp.q('q4')));
END;
$t$;
-- @@
SET ROLE mcq_app;

-- @@ ======================================== additional: references
BEGIN;
INSERT INTO questions (source_type, generation_request_id, question_text, subject_id)
SELECT 'generated', g.generation_request_id, 'Generated question?', g.subject_id
FROM generation_requests g;
INSERT INTO question_options (question_id, option_label, option_text, is_correct)
SELECT q.question_id, l, 'Gen option ' || l, l = 'B'
FROM questions q, unnest(ARRAY['A', 'B', 'C', 'D']) l WHERE q.source_type = 'generated';
INSERT INTO generated_question_references (generated_question_id, source_question_id,
                                           source_content_version, source_content_hash, retrieval_rank)
SELECT g.question_id, s.question_id, s.content_version, s.content_hash, 1
FROM questions g, questions s WHERE g.source_type = 'generated' AND s.external_id = 'q1';
COMMIT;
-- @@
SELECT pg_temp.ok('references written in the generating transaction are accepted',
    (SELECT count(*) = 1 FROM generated_question_references));
-- @@
SELECT pg_temp.expect_error('references added in a later transaction are rejected',
    $s$INSERT INTO generated_question_references (generated_question_id, source_question_id,
                                                 source_content_version, source_content_hash, retrieval_rank)
       SELECT g.question_id, s.question_id, s.content_version, s.content_hash, 2
       FROM questions g, questions s WHERE g.source_type = 'generated' AND s.external_id = 'q2'$s$,
    'MQ004');
-- @@
SELECT pg_temp.expect_error('mcq_app cannot delete references',
    'DELETE FROM generated_question_references', '42501');
-- @@
SELECT pg_temp.expect_error('new validation without a content version is rejected',
    format($s$INSERT INTO validation_results (question_id, model_name, prompt_version, validation_status)
              VALUES (%s, 'llm', 'p1', 'valid')$s$, pg_temp.q('q2')),
    '23502');
-- @@
SELECT pg_temp.expect_error('mcq_app cannot TRUNCATE audit tables',
    'TRUNCATE validation_results', '42501');
-- @@
RESET ROLE;
-- @@
SELECT pg_temp.expect_error('even the owner cannot TRUNCATE audit tables (trigger)',
    'TRUNCATE question_revisions CASCADE', 'MQ003');
-- @@
SET ROLE mcq_app;

-- @@ ============================================ FIX 3: job permissions
INSERT INTO background_jobs (job_type, priority, payload) VALUES
    ('validate_question', 9, '{"n": 1}'),
    ('validate_question', 8, '{"n": 2}');
-- @@
SELECT pg_temp.expect_error('mcq_app cannot UPDATE background_jobs directly',
    $s$UPDATE background_jobs SET priority = 1$s$, '42501');
-- @@
SELECT pg_temp.expect_error('mcq_app cannot mark a job succeeded directly',
    $s$UPDATE background_jobs SET status = 'succeeded', finished_at = now() WHERE payload ->> 'n' = '1'$s$, '42501');
-- @@
SELECT pg_temp.expect_error('mcq_app cannot insert a job that is already running',
    $s$INSERT INTO background_jobs (job_type, status) VALUES ('validate_question', 'running')$s$, '42501');
-- @@
SELECT pg_temp.expect_error('mcq_app cannot DELETE jobs',
    'DELETE FROM background_jobs', '42501');

-- @@ ========================================= FIX 1: lease expiry
INSERT INTO ctx (k, v)
SELECT 'job', job_id::text FROM claim_background_job('worker-1', interval '300 milliseconds', ARRAY['validate_question']);
-- @@
INSERT INTO ctx (k, v) SELECT 'tok1', lease_token::text FROM background_jobs WHERE job_id = pg_temp.c('job')::bigint;
-- @@
SELECT pg_temp.ok('heartbeat within the lease succeeds',
    heartbeat_background_job(pg_temp.c('job')::bigint, pg_temp.c('tok1')::uuid, interval '300 milliseconds') > clock_timestamp());
-- @@
SELECT pg_sleep(0.5);
-- @@
SELECT pg_temp.expect_error('expired worker cannot heartbeat',
    format($s$SELECT heartbeat_background_job(%s, %L)$s$, pg_temp.c('job'), pg_temp.c('tok1')), 'MQ002');
-- @@
SELECT pg_temp.expect_error('expired worker cannot complete',
    format($s$SELECT complete_background_job(%s, %L, '{"by": "worker-1"}')$s$, pg_temp.c('job'), pg_temp.c('tok1')), 'MQ002');
-- @@
SELECT pg_temp.expect_error('expired worker cannot fail the job',
    format($s$SELECT fail_background_job(%s, %L, 'late error')$s$, pg_temp.c('job'), pg_temp.c('tok1')), 'MQ002');
-- @@
SELECT pg_temp.expect_error('expired worker cannot cancel the job',
    format($s$SELECT cancel_background_job(%s, 'late', %L)$s$, pg_temp.c('job'), pg_temp.c('tok1')), 'MQ002');
-- @@
SELECT pg_temp.ok('expired job is still running with its attempt count until recovered',
    (SELECT status = 'running' AND attempts = 1 FROM background_jobs WHERE job_id = pg_temp.c('job')::bigint));
-- @@
SELECT pg_temp.ok('recovery re-queues the expired job',
    (SELECT new_status = 'queued' FROM recover_expired_background_jobs()
     WHERE recovered_job_id = pg_temp.c('job')::bigint));
-- @@
INSERT INTO ctx (k, v)
SELECT 'tok2', lease_token::text FROM claim_background_job('worker-2', interval '5 minutes', ARRAY['validate_question'])
WHERE job_id = pg_temp.c('job')::bigint;
-- @@
SELECT pg_temp.ok('worker-2 reclaimed the same job with a new token and attempt 2',
    (SELECT locked_by = 'worker-2' AND attempts = 2 AND lease_token::text = pg_temp.c('tok2')
     FROM background_jobs WHERE job_id = pg_temp.c('job')::bigint));
-- @@
SELECT pg_temp.expect_error('stale worker-1 cannot heartbeat the reclaimed job',
    format($s$SELECT heartbeat_background_job(%s, %L)$s$, pg_temp.c('job'), pg_temp.c('tok1')), 'MQ002');
-- @@
DO $t$
BEGIN
    BEGIN
        INSERT INTO subjects (name) VALUES ('written by stale worker');
        PERFORM complete_background_job(pg_temp.c('job')::bigint, pg_temp.c('tok1')::uuid, '{"by": "worker-1"}');
        PERFORM pg_temp.ok('stale worker-1 cannot complete the reclaimed job', false, 'no error');
    EXCEPTION WHEN OTHERS THEN
        PERFORM pg_temp.ok('stale worker-1 cannot complete the reclaimed job', SQLSTATE = 'MQ002',
                           format('[%s] %s', SQLSTATE, SQLERRM));
    END;
    PERFORM pg_temp.ok('stale worker-1 side effects rolled back with it',
        NOT EXISTS (SELECT 1 FROM subjects WHERE name = 'written by stale worker'));
END;
$t$;
-- @@
SELECT pg_temp.expect_error('stale worker-1 cannot fail the reclaimed job',
    format($s$SELECT fail_background_job(%s, %L, 'stale')$s$, pg_temp.c('job'), pg_temp.c('tok1')), 'MQ002');
-- @@
RESET ROLE;
-- @@
SELECT pg_temp.expect_error('stale token presented on a direct UPDATE (owner session) is rejected',
    format($s$UPDATE background_jobs SET status = 'succeeded', finished_at = now(), locked_by = NULL,
                  locked_at = NULL, heartbeat_at = NULL, lease_token = NULL, lease_expires_at = NULL
              WHERE job_id = %s AND set_config('mcq.lease_token', %L, true) IS NOT NULL$s$,
           pg_temp.c('job'), pg_temp.c('tok1')), 'MQ002');
-- @@
SELECT pg_temp.expect_error('recovery cannot take a live lease',
    format($s$UPDATE background_jobs SET status = 'queued', locked_by = NULL, locked_at = NULL,
                  heartbeat_at = NULL, lease_token = NULL, lease_expires_at = NULL WHERE job_id = %s$s$,
           pg_temp.c('job')), 'MQ002');
-- @@
SET ROLE mcq_app;
-- @@
SELECT complete_background_job(pg_temp.c('job')::bigint, pg_temp.c('tok2')::uuid, '{"by": "worker-2"}');
-- @@
SELECT pg_temp.ok('current lease holder completes the job',
    (SELECT status = 'succeeded' AND result ->> 'by' = 'worker-2' AND lease_token IS NULL
     FROM background_jobs WHERE job_id = pg_temp.c('job')::bigint));
-- @@
SELECT pg_temp.ok('non-retryable failure is terminal',
    (WITH c AS (SELECT job_id, lease_token FROM claim_background_job('worker-3', interval '1 hour'))
     SELECT fail_background_job(c.job_id, c.lease_token, 'boom', false) = 'failed' FROM c));
-- @@
SELECT pg_temp.expect_error('terminal job cannot be cancelled',
    format($s$SELECT cancel_background_job(%s, 'too late')$s$, pg_temp.c('job')), 'MQ004');
-- @@
INSERT INTO background_jobs (job_type) VALUES ('ingest_dataset');
-- @@
SELECT cancel_background_job((SELECT max(job_id) FROM background_jobs WHERE job_type = 'ingest_dataset'), 'not needed');
-- @@
SELECT pg_temp.ok('queued job can be cancelled through the API',
    (SELECT status = 'cancelled' FROM background_jobs WHERE job_type = 'ingest_dataset'));

-- @@ ============ ON DELETE actions still work under the V3 guards (as mcq_app)
BEGIN;
INSERT INTO questions (source_type, external_id, question_text, subject_id)
SELECT 'medmcqa', 'q5', 'Throwaway?', subject_id FROM subjects WHERE name = 'Anatomy';
INSERT INTO question_options (question_id, option_label, option_text, is_correct)
SELECT pg_temp.q('q5'), l, 'Option ' || l, l = 'A' FROM unnest(ARRAY['A', 'B', 'C', 'D']) l;
COMMIT;
-- @@
INSERT INTO question_embeddings (question_id, model_name, embedding, content_version, content_hash)
SELECT question_id, 'emb', array_fill(0.03::real, ARRAY[768])::vector, content_version, content_hash
FROM questions WHERE external_id = 'q5';
INSERT INTO background_jobs (job_type, question_id) VALUES ('validate_question', pg_temp.q('q5'));
-- @@
SELECT cancel_background_job((SELECT job_id FROM background_jobs WHERE question_id = pg_temp.q('q5')), 'cleanup');
-- @@
INSERT INTO ctx VALUES ('q5', pg_temp.q('q5')::text);
DELETE FROM questions WHERE external_id = 'q5';
-- @@
SELECT pg_temp.ok('deleting an unaudited question cascades its embeddings and nulls the terminal job FK',
    NOT EXISTS (SELECT 1 FROM question_embeddings WHERE question_id = pg_temp.c('q5')::bigint)
    AND EXISTS (SELECT 1 FROM background_jobs WHERE status = 'cancelled' AND question_id IS NULL
                AND last_error = 'cancelled: cleanup'));
-- @@
SELECT pg_temp.expect_error('a question with audit history still cannot be deleted',
    format('DELETE FROM questions WHERE question_id = %s', pg_temp.q('q1')), '23503');

-- @@ ======================================================= summary
RESET ROLE;
-- @@
SELECT n, CASE WHEN passed THEN 'PASS' ELSE 'FAIL' END AS result, name, detail
FROM test_results ORDER BY n;
-- @@
DO $$
DECLARE
    v_total INTEGER;
    v_failed INTEGER;
BEGIN
    SELECT count(*), count(*) FILTER (WHERE NOT passed) INTO v_total, v_failed FROM test_results;
    RAISE NOTICE '% tests, % failed', v_total, v_failed;
    IF v_failed > 0 THEN
        RAISE EXCEPTION '% of % V3 tests failed', v_failed, v_total;
    END IF;
END;
$$;
