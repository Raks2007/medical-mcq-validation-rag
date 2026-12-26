import { PGlite } from '@electric-sql/pglite';
import { vector } from '@electric-sql/pglite/vector';
import { readFileSync } from 'node:fs';

const schema = readFileSync(process.argv[2] ?? new URL('../archive/schema_v1.sql', import.meta.url), 'utf8');
const db = new PGlite({ extensions: { vector } });
console.log((await db.query('select version()')).rows[0].version);

await db.exec('BEGIN;' + schema + 'COMMIT;');
const tables = await db.query(`select count(*)::int n from information_schema.tables where table_schema='public'`);
console.log('schema loaded, tables =', tables.rows[0].n);

const H = 'a'.repeat(64);
const vec = (x) => '[' + Array.from({ length: 768 }, (_, i) => (i === 0 ? x : 0.001)).join(',') + ']';
let pass = 0, fail = 0;
async function expectOk(name, sql) {
  try { await db.exec(sql); console.log('PASS', name); pass++; }
  catch (e) { console.log('FAIL', name, '->', e.message); fail++; try { await db.exec('ROLLBACK'); } catch {} }
}
async function expectErr(name, sql, frag) {
  try { await db.exec(sql); console.log('FAIL (no error)', name); fail++; }
  catch (e) {
    try { await db.exec('ROLLBACK'); } catch {}
    if (e.message.includes(frag)) { console.log('PASS', name, '->', e.message); pass++; }
    else { console.log('FAIL (wrong error)', name, '->', e.message); fail++; }
  }
}
const opts = (q, correct = ['A']) => ['A', 'B', 'C', 'D'].map(l =>
  `INSERT INTO question_options (question_id, option_label, option_text, is_correct) VALUES (${q}, '${l}', 'opt ${l}', ${correct.includes(l)});`).join('');

await expectOk('reference data', `
  INSERT INTO subjects (name) VALUES ('Anatomy'), ('Pharmacology');
  INSERT INTO topics (subject_id, name) VALUES (1, 'Upper limb'), (2, 'ANS');`);

await expectOk('question + 4 options in one txn', `BEGIN;
  INSERT INTO questions (source_type, external_id, question_text, subject_id, topic_id, content_hash)
  VALUES ('medmcqa', 'm1', 'Nerve supply of deltoid?', 1, 1, '${H}');
  ${opts(1)} COMMIT;`);

await expectErr('question without options', `BEGIN;
  INSERT INTO questions (source_type, external_id, question_text, subject_id, content_hash)
  VALUES ('medmcqa', 'm2', 'Q?', 1, '${H}'); COMMIT;`, 'exactly 4 options');

await expectErr('single choice with two correct', `BEGIN;
  INSERT INTO questions (source_type, external_id, question_text, subject_id, content_hash)
  VALUES ('medmcqa', 'm3', 'Q?', 1, '${H}'); ${opts('currval(pg_get_serial_sequence(\'questions\',\'question_id\'))', ['A', 'B'])} COMMIT;`, 'exactly 1 correct');

await expectErr('deleting an option', `DELETE FROM question_options WHERE question_id = 1 AND option_label = 'D';`, 'exactly 4 options');

await expectErr('topic from another subject', `BEGIN;
  INSERT INTO questions (source_type, external_id, question_text, subject_id, topic_id, content_hash)
  VALUES ('medmcqa', 'm4', 'Q?', 2, 1, '${H}'); COMMIT;`, 'questions_topic_fk');

await expectErr('duplicate MedMCQA id', `BEGIN;
  INSERT INTO questions (source_type, external_id, question_text, subject_id, content_hash)
  VALUES ('medmcqa', 'm1', 'Q?', 1, '${H}'); COMMIT;`, 'questions_source_external_id_key');

await expectOk('generation request + generated question + reference', `BEGIN;
  INSERT INTO generation_requests (subject_id, topic_id, model_name, embedding_model_name)
  VALUES (1, 1, 'llm-x', 'emb-x');
  INSERT INTO questions (source_type, generation_request_id, question_text, subject_id, topic_id, content_hash)
  VALUES ('generated', 1, 'Generated Q?', 1, 1, '${H}');
  ${opts("(SELECT question_id FROM questions WHERE source_type='generated')", ['C'])}
  INSERT INTO generated_question_references (generated_question_id, source_question_id, similarity_score, retrieval_rank)
  SELECT question_id, 1, 0.91, 1 FROM questions WHERE source_type='generated'; COMMIT;`);

await expectErr('self reference', `INSERT INTO generated_question_references (generated_question_id, source_question_id) VALUES (1, 1);`, 'not_self');

await expectOk('embeddings + HNSW search', `
  INSERT INTO question_embeddings (question_id, model_name, embedding, content_hash) VALUES
    (1, 'emb-x', '${vec(0.9)}', '${H}'), ((SELECT question_id FROM questions WHERE source_type='generated'), 'emb-x', '${vec(-0.9)}', '${H}');`);
const nn = await db.query(`SET enable_seqscan = off;
  SELECT q.question_id, e.embedding <=> '${vec(1)}' AS dist
  FROM question_embeddings e JOIN questions q USING (question_id)
  WHERE e.model_name = 'emb-x' AND e.content_type = 'question_with_options' AND q.subject_id = 1
  ORDER BY e.embedding <=> '${vec(1)}' LIMIT 3;`.split(';').slice(1).join(';'));
await db.exec('SET enable_seqscan = off');
const plan = await db.query(`EXPLAIN SELECT embedding_id FROM question_embeddings ORDER BY embedding <=> '${vec(1)}' LIMIT 3`);
console.log('nearest:', JSON.stringify(nn.rows), '| uses hnsw:', plan.rows.some(r => r['QUERY PLAN'].includes('hnsw')));
await db.exec('RESET enable_seqscan');

await expectErr('duplicate embedding (same q/model/type)', `INSERT INTO question_embeddings (question_id, model_name, embedding, content_hash) VALUES (1, 'emb-x', '${vec(0.5)}', '${H}');`, 'question_model_type_key');

await expectOk('validation result with pending correction', `
  INSERT INTO validation_results (question_id, model_name, prompt_version, validation_status, is_answer_correct, suggested_correct_option, confidence, correction_status)
  VALUES (1, 'llm-x', 'v1', 'invalid', false, 'B', 0.8, 'pending');`);
await expectErr('pending correction with nothing suggested', `
  INSERT INTO validation_results (question_id, model_name, prompt_version, validation_status, correction_status)
  VALUES (1, 'llm-x', 'v1', 'invalid', 'pending');`, 'correction_present_check');

await expectOk('enqueue jobs', `INSERT INTO background_jobs (job_type, question_id, priority) VALUES ('embed_question', 1, 0), ('validate_question', 1, 5);`);
const claimed = await db.query(`
  UPDATE background_jobs j
  SET status = 'running', locked_by = 'worker-1', locked_at = now(), attempts = j.attempts + 1
  WHERE j.job_id = (
    SELECT job_id FROM background_jobs
    WHERE status = 'queued' AND run_after <= now()
    ORDER BY priority DESC, run_after, job_id
    FOR UPDATE SKIP LOCKED LIMIT 1)
  RETURNING j.job_id, j.job_type, j.attempts`);
console.log('claimed:', JSON.stringify(claimed.rows));
if (claimed.rows[0]?.job_type === 'validate_question') pass++; else fail++;

await expectErr('running job without lock owner', `UPDATE background_jobs SET status = 'running' WHERE job_id = 1;`, 'lock_check');

await expectOk('cascade delete of question cleans children', `DELETE FROM questions WHERE source_type = 'generated'; SELECT 1/(1-count(*))::int FROM question_embeddings WHERE question_id <> 1;`);

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
