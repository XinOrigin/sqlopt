// Run after building the native release CLI and web/sqlopt_engine.wasm.
// Exercise exactly the JSON protocols used by the CLI and workbench.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

const cli = fileURLToPath(new URL('../_build/native/release/build/cmd/main/main.exe', import.meta.url));
const wasm = readFileSync(new URL('../web/sqlopt_engine.wasm', import.meta.url));
const mod = await WebAssembly.compile(wasm, {
  builtins: ['js-string'],
  importedStringConstants: '_',
});
const { exports: web } = await WebAssembly.instantiate(mod, {
  _: new Proxy({}, { get: (_, k) => typeof k === 'string' ? k : '' }),
  spectest: { print_char() {} },
});
assert.equal(JSON.parse(web.reset_tpch_json(2)).ok, true);

function checkReport(report, skipped = 0) {
  assert.equal(report.ok, true, report.error);
  assert.equal(report.levels.length, 9);
  assert.equal(report.result_level, 'O7_HolisticFusion');
  assert.equal(report.reference_level, skipped ? 'O7_HolisticFusion' : 'O0_Baseline');
  for (const [i, tier] of report.levels.entries()) {
    assert.equal(tier.name.split('_')[0], 'O' + i);
    assert.equal(tier.reference_level, report.reference_level);
    assert.equal(tier.skipped, i < skipped);
    assert.equal(tier.exact_match, !tier.skipped);
    assert.equal(tier.comparison, tier.skipped ? 'skipped' :
      tier.name === report.reference_level ? 'reference' : 'match');
    if (tier.skipped) {
      assert(tier.est_cost > 5e8);
      assert.equal(tier.total_work, 0);
      assert.equal(tier.logical_work, 0);
    }
  }
}

const valid = [
  'SELECT 42 AS answer',
  'SELECT p_partkey AS k FROM part WHERE p_partkey <= 3 ORDER BY k DESC',
  'WITH t(x) AS (SELECT NULL UNION ALL SELECT 2 UNION ALL SELECT NULL) ' +
    'SELECT x AS item FROM t UNION SELECT 1 AS other ORDER BY item ASC LIMIT 2 OFFSET 1',
  'SELECT NULL AS k UNION SELECT NULL INTERSECT SELECT NULL',
  'SELECT 1 AS k UNION ALL SELECT 2 EXCEPT SELECT 1 ORDER BY 1',
  'SELECT 0.0000001 AS small, 1.23456789 AS fractional, -0.0000001 AS negative',
];
const invalid = [
  'SELECT * FROM missing_table',
  'SELECT 1 UNION ALL SELECT 1, 2',
  'SELECT 1 AS k UNION SELECT 2 AS other ORDER BY other',
  'WITH t(x) AS (SELECT 1 UNION SELECT 1, 2) SELECT * FROM t',
  'SELECT 1 / 0',
  'SELECT 1 UNION ALL SELECT 1 / 0',
  'SELECT 1; SELECT 2',
];
const queries = [...valid, ...invalid];
const inspected = queries.map(sql => JSON.parse(web.inspect_query_json(sql)));
for (const [i, report] of inspected.entries()) {
  assert.equal(report.ok, i < valid.length, queries[i]);
  if (report.ok) checkReport(report);
}
assert.deepEqual(inspected[2].columns, ['item']);
assert.deepEqual(inspected[2].rows, [[2], [null]]);
assert.deepEqual(inspected[3].rows, [[null]]);
assert.deepEqual(inspected[5].rows, [[1e-7, 1.23456789, -1e-7]]);
for (const tier of inspected[2].levels) {
  assert.match(tier.logical_plan, /Branch 1:/);
  assert.match(tier.physical_plan, /SetOpExec\(branches=3\)/);
  assert.match(tier.physical_plan, /order_by=1, limit=2, offset=1/);
}
for (let i = 0; i < 9; i++) {
  const output = execFileSync(cli, ['--conformance', '2', 'O' + i, ...queries], { encoding: 'utf8' });
  const results = output.trim().split('\n').map(line => JSON.parse(line));
  assert.equal(results.length, queries.length);
  for (const [j, report] of inspected.entries()) {
    const context = `O${i} ${queries[j]}`;
    if (report.ok) {
      assert.deepEqual(results[j], { ok: true, columns: report.columns, rows: report.rows }, context);
    } else {
      assert.deepEqual(results[j], report, context);
    }
  }
}

const heavy = `SELECT COUNT(*) FROM lineitem l
  JOIN orders o ON l.l_orderkey = o.o_orderkey
  JOIN customer c ON o.o_custkey = c.c_custkey
  JOIN nation n ON c.c_nationkey = n.n_nationkey
  JOIN lineitem l2 ON l.l_orderkey = l2.l_orderkey AND l.l_linenumber = l2.l_linenumber
  JOIN lineitem l3 ON l.l_orderkey = l3.l_orderkey AND l.l_linenumber = l3.l_linenumber`;
for (const sql of [heavy, 'SELECT 0 AS n UNION ALL ' + heavy]) {
  const report = JSON.parse(web.inspect_query_json(sql));
  checkReport(report, 2);
  assert.deepEqual(report.rows, sql === heavy ? [[1200]] : [[0], [1200]]);
}

// One branch fits the cost budget. Doubling it exceeds the budget at O0
// alone, since O1 pushes the filter below the joins.
const filtered = `SELECT COUNT(*) FROM lineitem l
  JOIN orders o ON l.l_orderkey = o.o_orderkey
  JOIN customer c ON o.o_custkey = c.c_custkey
  JOIN orders o2 ON c.c_custkey = o2.o_custkey
  WHERE l.l_orderkey <= 10`;
const single = JSON.parse(web.inspect_query_json(filtered));
checkReport(single);
const doubled = JSON.parse(web.inspect_query_json(filtered + ' UNION ALL ' + filtered));
checkReport(doubled, 1);
assert(doubled.levels[1].total_work > 0);
assert.deepEqual(doubled.rows, [...single.rows, ...single.rows]);

const preview = JSON.parse(web.inspect_query_json('SELECT l_orderkey FROM lineitem'));
checkReport(preview);
assert.equal(preview.rows.length, 100);
assert.equal(preview.total_rows, 1200);
console.log(`CLI and WasmGC agree on ${queries.length} queries at O0–O8. Cost guards and preview passed.`);
