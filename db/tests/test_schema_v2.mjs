import { PGlite } from '@electric-sql/pglite';
import { vector } from '@electric-sql/pglite/vector';
import { pgcrypto } from '@electric-sql/pglite/contrib/pgcrypto';
import { readFileSync } from 'node:fs';
import { createHash } from 'node:crypto';

const db = new PGlite({ extensions: { vector, pgcrypto } });
if (process.argv[3]) await db.exec(readFileSync(process.argv[3], 'utf8'));  // optional prelude, e.g. roles_v3.sql
await db.exec('BEGIN;' + readFileSync(process.argv[2] ?? new URL('../archive/schema_v2.sql', import.meta.url), 'utf8') + 'COMMIT;');
console.log('schema loaded, tables =',
  (await db.query(`select count(*)::int n from information_schema.tables where table_schema='public'`)).rows[0].n);

let pass = 0, fail = 0;
const ok = (name, cond, extra = '') => { cond ? pass++ : fail++; console.log(cond ? 'PASS' : 'FAIL', name, extra); };
const one = async (sql) => (await db.query(sql)).rows[0];
async function expectOk(name, sql) {
  try { await db.exec(sql); ok(name, true); }
  catch (e) { ok(name, false, '-> ' + e.message); try { await db.exec('ROLLBACK'); } catch {} }
}
async function expectErr(name, sql, code) {
  try { await db.exec(sql); ok(name, false, '(no error)'); }
  catch (e) {
    try { await db.exec('ROLLBACK'); } catch {}
    ok(name, e.code === code || e.message.includes(code), `-> [${e.code}] ${e.message}`);
  }
}

// Reference implementation of the canonical serialisation (what Python would do).
const field = (n, v) => v === null ? `${n}:-1:\n` : `${n}:${Buffer.byteLength(v, 'utf8')}:${v}\n`;
async function refHash(qid) {
  const q = await one(`select question_text, explanation, choice_type from questions where question_id=${qid}`);
  const opts = (await db.query(`select option_label, option_text, is_correct from question_options where question_id=${qid} order by option_label`)).rows;
  let s = 'mcq-content/v1\n' + field('question_text', q.question_text) + field('explanation', q.explanation) + field('choice_type', q.choice_type);
  for (const o of opts) s += field(`option.${o.option_label}.text`, o.option_text) + field(`option.${o.option_label}.is_correct`, String(o.is_correct));
  return createHash('sha256').update(s, 'utf8').digest('hex');
}
const vec = (x) => '[' + Array.from({ length: 768 }, (_, i) => (i === 0 ? x : 0.001)).join(',') + ']';
const opts = (q, correct = 'A', prefix = 'opt') => `INSERT INTO question_options (question_id, option_label, option_text, is_correct) VALUES ` +
  ['A', 'B', 'C', 'D'].map(l => `(${q}, '${l}', '${prefix} ${l} — ü', ${l === correct})`).join(',') + ';';
const Q = (ext) => `(SELECT question_id FROM questions WHERE external_id='${ext}')`;
const cur = async (qid) => one(`select content_version v, content_hash h from questions where question_id=${qid}`);

await db.exec(`INSERT INTO subjects (name) VALUES ('Anatomy'); INSERT INTO topics (subject_id, name) VALUES (1, 'Upper limb');
  INSERT INTO generation_requests (subject_id, model_name, embedding_model_name) VALUES (1, 'llm', 'emb');`);

console.log('\n--- 1. content hash and version');
await expectOk('insert question + options (app passes a bogus hash)', `BEGIN;
  INSERT INTO questions (source_type, external_id, question_text, explanation, subject_id, content_hash, content_version)
  VALUES ('medmcqa', 'm1', 'Nerve supply of deltoid?', NULL, 1, '${'f'.repeat(64)}', 99);
  ${opts(Q('m1'))} COMMIT;`);
let s = await cur(1);
ok('version starts at 1 regardless of app value', s.v === 1, `v=${s.v}`);
ok('DB hash matches independent reference implementation', s.h === await refHash(1));
ok('bogus app-supplied hash was overwritten', s.h !== 'f'.repeat(64));

await expectErr('content change without revision rejected at COMMIT', `BEGIN;
  UPDATE question_options SET option_text = 'changed' WHERE question_id = 1 AND option_label = 'B'; COMMIT;`, 'MQ004');
await expectErr('revision written AFTER the change does not count', `BEGIN;
  UPDATE questions SET question_text = 'x?' WHERE question_id = 1;
  INSERT INTO question_revisions (question_id, change_reason, changed_by) VALUES (1, 'late', 'me'); COMMIT;`, 'MQ004');
await expectOk('revision + stem, option and answer changes in one txn', `BEGIN;
  INSERT INTO question_revisions (question_id, change_reason, changed_by) VALUES (1, 'manual edit', 'editor');
  UPDATE questions SET question_text = 'Nerve supply of the deltoid muscle?' WHERE question_id = 1;
  UPDATE question_options SET option_text = 'Axillary nerve' WHERE question_id = 1 AND option_label = 'B';
  UPDATE question_options SET is_correct = (option_label = 'B') WHERE question_id = 1; COMMIT;`);
s = await cur(1);
ok('several changes in one transaction bump the version once', s.v === 2, `v=${s.v}`);
ok('hash after option edits matches reference', s.h === await refHash(1));
const rev1 = await one(`select previous_content_version v, previous_options o, previous_question_text t from question_revisions where question_id=1`);
ok('revision captured full previous state incl. options', rev1.v === 1 && rev1.t === 'Nerve supply of deltoid?' && rev1.o.find(x => x.label === 'A').is_correct === true, JSON.stringify(rev1.o[0]));
await expectOk('status-only update', `UPDATE questions SET status = 'validated' WHERE question_id = 1;`);
ok('status change does not bump version', (await cur(1)).v === 2);
ok('find_stale_question_hashes() is empty', (await db.query('select * from find_stale_question_hashes()')).rows.length === 0);
await expectErr('TRUNCATE question_options refused', `TRUNCATE question_options;`, 'MQ003');
await expectErr('source_type is immutable', `UPDATE questions SET source_type = 'manual' WHERE question_id = 1;`, 'MQ004');

console.log('\n--- 2. embeddings');
s = await cur(1);
await expectOk('active embedding for current version', `INSERT INTO question_embeddings (question_id, model_name, embedding, content_version, content_hash) VALUES (1, 'emb', '${vec(1)}', ${s.v}, '${s.h}');`);
await expectErr('embedding from old version rejected', `INSERT INTO question_embeddings (question_id, model_name, embedding, content_version, content_hash) VALUES (1, 'emb', '${vec(1)}', 1, '${rev1.v === 1 ? (await one('select previous_content_hash h from question_revisions where question_id=1')).h : ''}');`, 'MQ001');
await expectErr('embedding with right version but wrong hash rejected', `INSERT INTO question_embeddings (question_id, model_name, embedding, content_version, content_hash) VALUES (1, 'emb', '${vec(1)}', ${s.v}, '${'0'.repeat(64)}');`, 'MQ001');
await expectOk('re-embed same version (new model run)', `INSERT INTO question_embeddings (question_id, model_name, embedding, content_version, content_hash) VALUES (1, 'emb', '${vec(0.9)}', ${s.v}, '${s.h}');`);
let e = (await db.query(`select is_active, deactivation_reason from question_embeddings where question_id=1 order by embedding_id`)).rows;
ok('previous vector kept as history, exactly one active', e.length === 2 && e.filter(r => r.is_active).length === 1 && e[0].deactivation_reason === 'superseded');
await expectErr('reactivating historical embedding refused', `UPDATE question_embeddings SET is_active = true, deactivated_at = NULL, deactivation_reason = NULL WHERE embedding_id = 1;`, 'MQ003');
await expectErr('changing a vector in place refused', `UPDATE question_embeddings SET embedding = '${vec(0.1)}' WHERE question_id = 1 AND is_active;`, 'MQ003');
await expectErr('partial unique index blocks a 2nd active row even with the trigger disabled', `BEGIN;
  ALTER TABLE question_embeddings DISABLE TRIGGER question_embeddings_before_insert;
  INSERT INTO question_embeddings (question_id, model_name, embedding, content_version, content_hash) VALUES (1, 'emb', '${vec(1)}', ${s.v}, '${s.h}'); COMMIT;`, 'question_embeddings_active_key');
await db.exec('SET enable_seqscan = off');
const plan = (await db.query(`EXPLAIN SELECT embedding_id FROM question_embeddings WHERE is_active ORDER BY embedding <=> '${vec(1)}' LIMIT 3`)).rows.map(r => r['QUERY PLAN']).join(' ');
await db.exec('RESET enable_seqscan');
ok('partial HNSW index used for active-only search', plan.includes('hnsw_cosine_idx'));
await expectOk('content change (with revision)', `BEGIN;
  INSERT INTO question_revisions (question_id, change_reason, changed_by) VALUES (1, 'fix explanation', 'editor');
  UPDATE questions SET explanation = 'The axillary nerve (C5, C6) supplies deltoid.' WHERE question_id = 1; COMMIT;`);
e = (await db.query(`select count(*) filter (where is_active)::int a, count(*) filter (where deactivation_reason='content_changed')::int c from question_embeddings where question_id=1`)).rows[0];
ok('content change retired the active embedding', e.a === 0 && e.c === 1);
const job = await one(`select job_type, payload from background_jobs where question_id = 1`);
ok('content change enqueued one re-embed job with targets', job?.job_type === 'embed_question' && job.payload.content_version === 3 && job.payload.targets[0].model_name === 'emb', JSON.stringify(job?.payload));

console.log('\n--- 3. validation and corrections');
s = await cur(1);
await expectErr('validation with wrong hash rejected', `INSERT INTO validation_results (question_id, validated_content_version, validated_content_hash, model_name, prompt_version, validation_status) VALUES (1, ${s.v}, '${'0'.repeat(64)}', 'llm', 'p1', 'valid');`, 'MQ001');
const oldHash = (await one(`select previous_content_hash h from question_revisions where question_id=1 and previous_content_version=1`)).h;
await expectOk('late validation of an older recorded version accepted', `INSERT INTO validation_results (question_id, validated_content_version, validated_content_hash, model_name, prompt_version, validation_status) VALUES (1, 1, '${oldHash}', 'llm', 'p1', 'valid');`);
await expectOk('two validations of current version suggesting corrections', `
  INSERT INTO validation_results (question_id, validated_content_version, validated_content_hash, model_name, prompt_version, validation_status, is_answer_correct, suggested_correct_option, suggested_corrections)
  VALUES (1, ${s.v}, '${s.h}', 'llm', 'p1', 'invalid', false, 'C', '{"options": {"D": "Radial nerve"}, "junk_key": 1}'),
         (1, ${s.v}, '${s.h}', 'llm', 'p2', 'needs_review', null, null, '{"explanation": "Alt explanation"}');`);
const corr = (await db.query(`select correction_id, status, proposed_changes, base_content_version from question_corrections order by correction_id`)).rows;
ok('pending corrections auto-created, unknown keys dropped', corr.length === 2 && corr[0].status === 'pending' && !('junk_key' in corr[0].proposed_changes) && corr[0].proposed_changes.correct_option === 'C', JSON.stringify(corr[0].proposed_changes));
await expectErr('UPDATE validation_results refused', `UPDATE validation_results SET validation_status = 'valid';`, 'MQ003');
await expectErr('DELETE validation_results refused', `DELETE FROM validation_results;`, 'MQ003');
await expectErr('apply before approval refused', `SELECT apply_question_correction(1, 'reviewer');`, 'MQ004');
await expectErr('pending -> applied directly refused', `UPDATE question_corrections SET status='applied' WHERE correction_id=1;`, 'MQ004');
await expectOk('approve both', `UPDATE question_corrections SET status = 'approved', decided_by = 'dr_a', decided_at = now();`);
const r1 = await one(`SELECT apply_question_correction(1, 'dr_a') AS r`);
ok('apply returns applied', r1.r === 'applied');
const qa = await one(`select q.content_version v, q.status, (select option_label from question_options where question_id=1 and is_correct) c, (select option_text from question_options where question_id=1 and option_label='D') d from questions q where question_id=1`);
ok('question, options and answer updated; version bumped once', qa.v === s.v + 1 && qa.status === 'corrected' && qa.c === 'C' && qa.d === 'Radial nerve', JSON.stringify(qa));
const rv = await one(`select r.previous_content_version v, r.correction_id, r.validation_id, (r.previous_options->1->>'is_correct') b from question_revisions r where correction_id = 1`);
ok('revision linked to correction+validation with pre-change snapshot', rv.v === s.v && rv.validation_id !== null && rv.b === 'true', JSON.stringify(rv));
const c2 = await one(`select status, decision_note from question_corrections where correction_id = 2`);
ok('other approved correction on old version auto-superseded', c2.status === 'superseded', c2.decision_note);
await expectErr('superseded correction cannot be applied', `SELECT apply_question_correction(2, 'dr_a');`, 'MQ004');
await expectErr('applied correction is final', `UPDATE question_corrections SET decision_note = 'edit' WHERE correction_id = 1;`, 'MQ003');
await expectErr('revisions are immutable', `UPDATE question_revisions SET changed_by = 'x';`, 'MQ003');
await expectErr('corrections cannot be deleted', `DELETE FROM question_corrections WHERE correction_id = 2;`, 'MQ003');
await expectErr('question with audit history cannot be hard-deleted', `DELETE FROM questions WHERE question_id = 1;`, '23503');
ok('hashes still consistent', (await db.query('select * from find_stale_question_hashes()')).rows.length === 0);

console.log('\n--- 4. generated question references');
await expectOk('generated question + reference to source version', `BEGIN;
  INSERT INTO questions (source_type, generation_request_id, question_text, subject_id) VALUES ('generated', 1, 'Generated Q?', 1);
  ${opts("(SELECT question_id FROM questions WHERE source_type='generated')", 'B')}
  INSERT INTO generated_question_references (generated_question_id, source_question_id, source_content_version, source_content_hash, similarity_score, retrieval_rank)
  SELECT g.question_id, 1, s.content_version, s.content_hash, 0.93, 1 FROM questions g, questions s WHERE g.source_type='generated' AND s.question_id=1; COMMIT;`);
const gid = (await one(`select question_id id from questions where source_type='generated'`)).id;
await expectErr('generated question without generation request rejected', `BEGIN; INSERT INTO questions (source_type, question_text, subject_id) VALUES ('generated', 'G?', 1); ROLLBACK;`, 'questions_generation_request_check');
await expectErr('generated question as RAG source rejected', `INSERT INTO questions (source_type, external_id, question_text, subject_id) VALUES ('manual', NULL, 'Manual Q?', 1); INSERT INTO generated_question_references (generated_question_id, source_question_id, source_content_version, source_content_hash) SELECT ${gid}, ${gid}, 1, content_hash FROM questions WHERE question_id=${gid};`, 'cannot be a RAG source');
await expectErr('non-generated question as the generated side rejected', `INSERT INTO generated_question_references (generated_question_id, source_question_id, source_content_version, source_content_hash) SELECT 1, ${gid}, 1, content_hash FROM questions WHERE question_id=${gid};`, 'not a generated question');
await expectErr('duplicate reference rejected', `INSERT INTO generated_question_references (generated_question_id, source_question_id, source_content_version, source_content_hash) SELECT ${gid}, 1, content_version, content_hash FROM questions WHERE question_id=1;`, 'pair_key');
await expectErr('reference with fabricated source version rejected', `INSERT INTO generated_question_references (generated_question_id, source_question_id, source_content_version, source_content_hash) VALUES (${gid}, 1, 99, '${'0'.repeat(64)}');`, 'MQ001');
await expectErr('UPDATE reference refused', `UPDATE generated_question_references SET similarity_score = 1;`, 'MQ003');
await expectErr('DELETE reference refused', `DELETE FROM generated_question_references;`, 'MQ003');
await expectErr('deleting the generated question refused (RESTRICT)', `DELETE FROM questions WHERE question_id = ${gid};`, '23503');
await expectErr('deleting the generation request refused (RESTRICT)', `DELETE FROM generation_requests WHERE generation_request_id = 1;`, '23503');

console.log('\n--- 5. background jobs');
await db.exec(`DELETE FROM background_jobs; INSERT INTO background_jobs (job_type, priority, max_attempts) VALUES ('validate_question', 5, 2), ('embed_question', 0, 3);`);
const c1 = await one(`SELECT * FROM claim_background_job('worker-1', interval '5 minutes')`);
ok('claim picks highest priority, issues lease', c1.job_type === 'validate_question' && c1.attempts === 1 && c1.lease_token && c1.status === 'running');
const c1b = await one(`SELECT * FROM claim_background_job('worker-2', interval '5 minutes', ARRAY['validate_question'])`);
ok('running job is not claimable again', c1b === undefined);
const hb = await one(`SELECT heartbeat_background_job(${c1.job_id}, '${c1.lease_token}') AS t`);
ok('heartbeat with token renews lease', !!hb.t);
await expectErr('heartbeat with wrong token', `SELECT heartbeat_background_job(${c1.job_id}, gen_random_uuid());`, 'MQ002');
await expectErr('direct UPDATE to succeeded without token', `UPDATE background_jobs SET status='succeeded', finished_at=now(), locked_by=NULL, locked_at=NULL, heartbeat_at=NULL, lease_token=NULL, lease_expires_at=NULL WHERE job_id=${c1.job_id};`, 'MQ002');
await expectErr('recovery cannot steal a live lease', `UPDATE background_jobs SET status='queued', locked_by=NULL, locked_at=NULL, heartbeat_at=NULL, lease_token=NULL, lease_expires_at=NULL WHERE job_id=${c1.job_id};`, 'MQ002');
// Simulate worker-1 stalling: owner-side expiry in the past.
await db.exec(`BEGIN; SELECT set_config('mcq.lease_token', '${c1.lease_token}', true);
  UPDATE background_jobs SET lease_expires_at = locked_at + interval '1 microsecond' WHERE job_id = ${c1.job_id}; COMMIT;`);
const rec = (await db.query(`SELECT * FROM recover_expired_background_jobs()`)).rows;
ok('expired lease recovered to queued', rec.length === 1 && rec[0].new_status === 'queued', JSON.stringify(rec));
const c2j = await one(`SELECT * FROM claim_background_job('worker-2', interval '5 minutes', ARRAY['validate_question'])`);
ok('worker-2 reclaims, attempts counted', c2j.job_id === c1.job_id && c2j.attempts === 2 && c2j.lease_token !== c1.lease_token);
await expectErr('old worker-1 completing (with its side effects) is rolled back', `BEGIN;
  INSERT INTO subjects (name) VALUES ('written by stale worker');
  SELECT complete_background_job(${c1.job_id}, '${c1.lease_token}', '{"by":"worker-1"}'); COMMIT;`, 'MQ002');
ok("stale worker's side effects rolled back", (await one(`select count(*)::int n from subjects where name='written by stale worker'`)).n === 0);
await expectErr('old worker-1 heartbeat after reassignment', `SELECT heartbeat_background_job(${c1.job_id}, '${c1.lease_token}');`, 'MQ002');
const fr = await one(`SELECT fail_background_job(${c2j.job_id}, '${c2j.lease_token}', 'LLM timeout') AS s`);
ok('failure on last attempt is terminal', fr.s === 'failed');
await expectErr('terminal job is frozen', `UPDATE background_jobs SET status='queued', finished_at=NULL WHERE job_id=${c1.job_id};`, 'MQ004');
const e1 = await one(`SELECT * FROM claim_background_job('worker-3')`);
const fr2 = await one(`SELECT fail_background_job(${e1.job_id}, '${e1.lease_token}', 'rate limited') AS s`);
const back = await one(`select status, run_after > now() + interval '20 seconds' AS delayed from background_jobs where job_id=${e1.job_id}`);
ok('retryable failure re-queued with backoff', fr2.s === 'queued' && back.delayed, JSON.stringify(back));
await expectErr('non-blank worker id required', `SELECT * FROM claim_background_job(' ', interval '5 minutes', NULL);  UPDATE background_jobs SET run_after = now() WHERE job_id = ${e1.job_id}; SELECT * FROM claim_background_job(' ');`, 'worker_not_blank');
await expectOk('FK SET NULL still allowed on terminal job', `BEGIN;
  INSERT INTO questions (source_type, external_id, question_text, subject_id) VALUES ('medmcqa', 'tmp', 'Temp?', 1); ${opts(Q('tmp'))}
  INSERT INTO background_jobs (job_type, question_id, status, finished_at) SELECT 'validate_question', question_id, 'cancelled', now() FROM questions WHERE external_id='tmp'; COMMIT;
  DELETE FROM questions WHERE external_id = 'tmp';`);

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
