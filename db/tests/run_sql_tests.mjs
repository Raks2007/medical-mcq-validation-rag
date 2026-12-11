// Runs db/roles_v3.sql, db/schema_v3.sql and db/tests/test_schema_v3.sql in
// PGlite (in-process PostgreSQL 17 + pgvector + pgcrypto). Each block of the
// test file between "-- @@" markers runs as its own transaction, as in psql.
import { PGlite } from '@electric-sql/pglite';
import { vector } from '@electric-sql/pglite/vector';
import { pgcrypto } from '@electric-sql/pglite/contrib/pgcrypto';
import { readFileSync } from 'node:fs';

const file = (p) => readFileSync(new URL(p, import.meta.url), 'utf8');
const db = new PGlite({ extensions: { vector, pgcrypto } });
console.log((await db.query('select version()')).rows[0].version.split(' on ')[0]);

await db.exec(file('../roles_v3.sql'));
await db.exec('BEGIN;' + file('../schema_v3.sql') + 'COMMIT;');
console.log('schema_v3 loaded:',
  (await db.query(`select count(*)::int n from pg_tables where schemaname='public' and tableowner='mcq_owner'`)).rows[0].n,
  'tables owned by mcq_owner');

let chunkErrors = 0;
for (const [i, chunk] of file('test_schema_v3.sql').split(/^-- @@.*$/m).entries()) {
  if (!chunk.replace(/--.*$/gm, '').trim()) continue;
  try { await db.exec(chunk); }
  catch (e) {
    if (/V3 tests failed/.test(e.message)) continue;
    chunkErrors++;
    console.log(`BLOCK ${i} ERROR [${e.code}] ${e.message}\n${chunk.trim().slice(0, 300)}\n`);
    try { await db.exec('ROLLBACK'); } catch {}
  }
}
await db.exec('RESET ROLE');
const rows = (await db.query('SELECT n, passed, name, detail FROM test_results ORDER BY n')).rows;
for (const r of rows) console.log(`${r.passed ? 'PASS' : 'FAIL'} ${r.name}${r.detail ? '  -> ' + r.detail.slice(0, 160) : ''}`);
const failed = rows.filter(r => !r.passed).length;
console.log(`\n${rows.length - failed} passed, ${failed} failed, ${chunkErrors} block errors`);
process.exit(failed || chunkErrors ? 1 : 0);
