# `sqlopt` — Pure-MoonBit Cost-Based SQL Query Optimizer & Holistic Push Engine

[![CI](https://github.com/XinOrigin/sqlopt/actions/workflows/ci.yml/badge.svg)](https://github.com/XinOrigin/sqlopt/actions/workflows/ci.yml)
[![License: Apache-2.0](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)
[![Targets: wasm-gc | wasm | js | native](https://img.shields.io/badge/MoonBit_1.0-wasm--gc_%7C_wasm_%7C_js_%7C_native-10b981)](moon.mod)
[![Formal Verification: moon prove 92/92 Z3](https://img.shields.io/badge/moon_prove-92%2F92_Proved_(Why3_%2B_Z3)-6366f1)](verified/invariants.mbt)
[![SQLite 3.45.1 Conformance: 180/180](https://img.shields.io/badge/SQLite_3.45.1_Oracle-180%2F180_PASS-0ea5e9)](CONFORMANCE.md)
[![Tests: 248](https://img.shields.io/badge/tests-248%2F248_PASS-22c55e)](sqlopt_test.mbt)
[![WasmGC (source): 603,522 B raw / 214,995 B gzip](https://img.shields.io/badge/WasmGC_(source)-603%2C522_B_raw_%2F_214%2C995_B_gzip-8b5cf6)](web/sqlopt_engine.wasm)
[![mooncakes.io](https://img.shields.io/badge/mooncakes.io-XinOrigin%2Fsqlopt-f59e0b.svg)](https://mooncakes.io/docs/XinOrigin/sqlopt)
[![Live Demo](https://img.shields.io/badge/Live_Demo-GitHub_Pages-22c55e.svg)](https://xinorigin.github.io/sqlopt/)

`sqlopt` (`v1.5.0`, mooncakes.io `0.15.0`) is a **zero-dependency, pure-MoonBit** analytical SQL query optimizer and columnar vectorized execution engine built for embedded browser OLAP (**`596,650 B`** `wasm-gc` / **`209,928 B`** gzipped, loaded directly via WasmGC `js-string` builtins with zero JS glue), edge analytics, and database compiler research.

It implements a complete **9-tier optimization hierarchy (`O0_Baseline` → `O8_CompiledPipeline`)** combining **6-state `NullAbs` algebraic rewrites**, **correlated subquery unnesting**, **zero-sorting columnar `ANALYZE` (Top-K MCV + 16-bucket equi-depth histograms)**, **Moerkotte-Neumann `DPhyp` hypergraph bushy join enumeration**, **Columbia/Cascades top-down property-driven `Memo` search**, **64-bit SWAR validity-bitmap columnar execution**, **64-row ZoneMaps + $O(1)$ `ClusteredCSR` / `ColIndex` (`DenseIdentityPK`, `UniqueDirect`, `MultiCSR`) / lazy `UnclusteredCSR` + sorted `StrCol` dictionaries**, **data-free `HolisticProgram` Whole-Stage Push Fusion**, **Round 10 SQL surface** (`RIGHT`/`FULL OUTER`/`NATURAL` JOIN, `CREATE VIEW`, `INSERT ... SELECT`, window functions, `WITH` column aliases, `UNION DISTINCT`, `WITH RECURSIVE`), **Round 10 optimizer rules** (IN-list hash set, `LIKE 'prefix%'` range rewrite, `IS NULL` valid-bitmap probe, bounded Top-K heap), **`moon prove` (`Why3` + `Z3`) formally verified invariants (`92/92` goals across `44` live-wired theorems, 0 timeouts; `prelude_proof_machine_int`: 116/125 proved, 9 nonlinear goals timeout)**, and **independent `SQLite 3.45.1` differential conformance (`180/180` passed)**.

> **Version note**: mooncakes.io only accepts `0.x` versions before MoonBit 1.0 GA, so the registry package is published as **`0.15.0`** — the same content as GitHub release **`v1.5.0`**.

## What's New in `v1.5.0` (Round 10)

- **SQL surface**: `RIGHT [OUTER] JOIN`, `FULL [OUTER] JOIN`, `NATURAL [INNER | LEFT | RIGHT | FULL] JOIN` with `USING` convergence; `CREATE VIEW name [(col, ...)] AS SELECT ...` (nested, live re-evaluation, column-list validation); `INSERT INTO table [(col, ...)] SELECT ...` (column lists, NULL defaults, self-insert snapshot, aggregates, 0-row no-op, atomicity); window functions `ROW_NUMBER()`, `RANK()`, `SUM`/`AVG`/`COUNT`/`COUNT(*) OVER (PARTITION BY ... ORDER BY ...)` with default `RANGE` peer frames; `WITH name(c1, ...) AS (...)` column aliases; `UNION DISTINCT`; and `WITH RECURSIVE` (linear `UNION`/`UNION ALL`, dedup termination, multi-column state, 1,000-iteration / 100,000-row limits).
- **Optimizer & execution rules**: IN-list hash set (integer lists ≥ 8 use open-addressing hashing; string lists use sorted `StrCol` dictionary bitsets; 3VL/NULL/NaN preserved); `LIKE 'prefix%'` range rewrite (`col >= 'prefix' AND col < succ(prefix)` for pure literal prefixes on `TStr`); `IS NULL` / `IS NOT NULL` valid-bitmap probe with 64-row ZoneMap/synopsis pruning; bounded Top-K heap for `ORDER BY ... LIMIT` with overflow-safe capacity `min(ng, offset + limit)` and stable tie-breakers.
- **Verification**: 17 new `moon prove` theorems (44 total, **92/92** goals, 0 timeouts; `prelude_proof_machine_int`: 116/125 proved, 9 nonlinear goals timeout); 72 new SQLite conformance cases (`A97–A168`, **180/180** total: 12 TPC-H + 168 adversarial, O0/O7/O8); 10 new genbench queries (`G21–G30`, **30** total, SF=50 O7 work `694,353` / logical `810,471`, 14/30 HolisticProgram coverage, O8 per-query parity gate); **248** tests × 4 backends = **992** executions.
- **Fixes**: negative `OFFSET`/`LIMIT` clamped to 0; duplicate column names preserved in `SELECT *` joins; CLI JSON escaping aligned with RFC 8259; `UNION ALL` linear preallocation/merge; `EXPLAIN ANALYZE` single execution for set operations; composite `ORDER BY` + `SELECT *` + `GROUP BY` binding/ordering.
- **WasmGC workbench**: **596,650 B** raw (`582.7 KiB`) / **209,928 B** gzip (`205.0 KiB`), 5 exports, 12 TPC-H presets + 10 Round 10 feature presets, 9 tiers (`O0` → `O8`), Node 22 smoke verified.

> **Source checkout** — The figures above describe the published release. The current checkout adds `DENSE_RANK`, explicit aggregate frames and [32 differential tests](CONFORMANCE.md). The local workbench now shows which tiers ran and which reference they used. The published package and Pages demo still use the release code.

## Install

```bash
moon add XinOrigin/sqlopt
```

Import `"XinOrigin/sqlopt"` (and optionally `"XinOrigin/sqlopt/plan"` or `"XinOrigin/sqlopt/types"`) in your `moon.pkg`. Try the live browser workbench at **https://xinorigin.github.io/sqlopt/**.

---

## Quickstart Example

The standalone program in [`examples/quickstart`](examples/quickstart) creates an in-memory customer and order database, runs `ANALYZE`, and compares the `O0_Baseline` and `O7_HolisticFusion` plans. From the repository root, run:

```bash
moon run examples/quickstart --target js
moon run examples/quickstart --target native --release
```

## Runnable Quickstart (`moon test` Doctest Verified)

Run `moon test --target all` to compile and execute the following `mbt check` block on `wasm`, `wasm-gc`, `js`, and `native`.

```mbt check
///|
test "readme quickstart: DDL, ANALYZE, NullAbs rewrite, and O0 === O7 holistic equivalence" {
  let db = @sqlopt.Database::new(level=O7_HolisticFusion)
  let _ = db.exec_script(
    "CREATE TABLE departments (id INT NOT NULL, name TEXT NOT NULL);" +
    "CREATE TABLE employees (id INT NOT NULL, dept_id INT, salary FLOAT, bonus FLOAT);" +
    "INSERT INTO departments VALUES (1, 'Optimizer'), (2, 'Storage'), (3, 'Unstaffed');" +
    "INSERT INTO employees VALUES " +
    "  (101, 1, 210.0, 30.0)," +
    "  (102, 1, 190.0, NULL)," +
    "  (103, 2, 175.0, 15.0);" +
    "ANALYZE;",
  )
  let sql =
    #|SELECT d.name, COUNT(*) AS staff, SUM(e.salary + COALESCE(e.bonus, 0.0)) AS total_comp
    #|FROM departments d
    #|LEFT JOIN employees e ON d.id = e.dept_id
    #|WHERE e.salary > 100.0
    #|GROUP BY d.name
    #|ORDER BY total_comp DESC
  let r0 = db.query_with_level(sql, O0_Baseline)
  let r7 = db.query_with_level(sql, O7_HolisticFusion)
  assert_eq(r7.rows.length(), 2)
  assert_true(@types.results_equiv(r0, r7, ordered=true))
  let plan_text = db.explain(sql, level=O7_HolisticFusion)
  // 6-state NullAbs promotes LEFT JOIN -> INNER JOIN because `WHERE e.salary > 100.0` rejects NULLs!
  assert_true(plan_text.contains("INNER JOIN"))
  assert_true(plan_text.contains("HolisticPushPipeline"))
}
```

### SQL examples you can run

From the repository root, run `moon test README.mbt.md --deny-warn --target all`. Each example creates its own in-memory database. The ranking and frame examples use **unreleased** window features. The other examples also work with the published `0.15.0` API.

#### Count rows or count groups?

The first two scores tie. `RANK` counts both tied rows and gives the next score rank 3. `DENSE_RANK` gives it rank 2. Only `ROW_NUMBER` uses the ID as a tie-breaker. Adding that key to the ranking windows would split the tie.

```mbt check
///|
test "readme: ties and NULLs in ranking and aggregate windows" {
  let db = @sqlopt.Database::new(level=O8_CompiledPipeline)
  let setup =
    #|CREATE TABLE scores (id INT, team TEXT, score INT, bonus INT);
    #|INSERT INTO scores VALUES
    #|  (1, 'A', 9, 4), (2, 'A', 9, NULL), (3, 'A', 7, 8), (4, 'B', 5, NULL);
  let _ = db.exec_script(setup)
  let sql =
    #|SELECT id,
    #|  ROW_NUMBER() OVER (PARTITION BY team ORDER BY score DESC, id) AS rn,
    #|  RANK() OVER (PARTITION BY team ORDER BY score DESC) AS rk,
    #|  DENSE_RANK() OVER (PARTITION BY team ORDER BY score DESC) AS dr,
    #|  SUM(bonus) OVER (PARTITION BY team ORDER BY score DESC) AS running,
    #|  AVG(bonus) OVER (PARTITION BY team) AS mean_bonus,
    #|  COUNT(bonus) OVER (PARTITION BY team) AS paid
    #|FROM scores ORDER BY id
  let result = db.query(sql)
  let baseline = db.query_with_level(sql, O0_Baseline)
  assert_true(@types.results_equiv(baseline, result, ordered=true))
  assert_eq(result.rows.map(row => row.map(v => v.format())), [
    ["1", "1", "1", "1", "4", "6", "2"],
    ["2", "2", "1", "1", "4", "6", "2"],
    ["3", "3", "3", "2", "12", "6", "2"],
    ["4", "1", "1", "1", "NULL", "NULL", "0"],
  ])
}
```

#### Two rows or two days?

Day 2 has two sales. The first window includes the current sale and the previous sale, with `id` breaking ties. The second includes every sale on the current and previous calendar day. Both day-2 sales see the same total. On day 5 the gap matters.

```mbt check
///|
test "readme: compare a physical ROWS frame with a numeric RANGE frame" {
  let db = @sqlopt.Database::new(level=O8_CompiledPipeline)
  let setup =
    #|CREATE TABLE sales (id INT, day INT, amount INT);
    #|INSERT INTO sales VALUES (1, 1, 5), (2, 2, 7), (3, 2, 3), (4, 5, 8);
  let _ = db.exec_script(setup)
  let sql =
    #|SELECT id,
    #|  SUM(amount) OVER (ORDER BY day, id ROWS BETWEEN 1 PRECEDING AND CURRENT ROW),
    #|  SUM(amount) OVER (ORDER BY day RANGE BETWEEN 1 PRECEDING AND CURRENT ROW)
    #|FROM sales ORDER BY id
  let result = db.query(sql)
  assert_eq(result.rows.map(row => row.map(v => v.format())), [
    ["1", "5", "5"],
    ["2", "12", "15"],
    ["3", "10", "15"],
    ["4", "11", "8"],
  ])
}
```

Use non-negative integer literals for `ROWS`. A numeric `RANGE` offset requires one ordering expression and may be fractional. For text and NULL keys, offset bounds use the current peer group. `ROWS 1 PRECEDING` abbreviates `ROWS BETWEEN 1 PRECEDING AND CURRENT ROW`.

#### A live view and a snapshot

The view exposes two named columns. Rows added later appear in the view. The copy keeps the rows visible when `INSERT ... SELECT` ran.

```mbt check
///|
test "readme: a live view and a copy made with INSERT SELECT" {
  let db = @sqlopt.Database::new()
  let setup =
    #|CREATE TABLE sales (id INT, amount INT);
    #|INSERT INTO sales VALUES (1, 5), (2, 12);
    #|CREATE VIEW large_sales (sale_id, total) AS
    #|  SELECT id, amount FROM sales WHERE amount >= 10;
    #|CREATE TABLE snapshot (amount INT, id INT);
    #|INSERT INTO snapshot (id, amount) SELECT sale_id, total FROM large_sales;
    #|INSERT INTO sales VALUES (3, 20);
  let _ = db.exec_script(setup)
  let live = db.query("SELECT SUM(total) FROM large_sales")
  let copy = db.query("SELECT id, amount FROM snapshot")
  assert_true(live.rows[0][0] is Int(32))
  assert_eq(copy.rows.map(row => row.map(v => v.format())), [["2", "12"]])
}
```

#### Which keys survive a join?

Both tables have a column named `k`. `NATURAL JOIN` matches that column automatically. `USING (k)` makes the choice explicit and returns one key column, including keys from unmatched rows in an outer join.

```mbt check
///|
test "readme: NATURAL, USING and outer joins" {
  let db = @sqlopt.Database::new()
  let setup =
    #|CREATE TABLE stock (k INT, units INT);
    #|CREATE TABLE prices (k INT, price INT);
    #|INSERT INTO stock VALUES (1, 7), (2, 8);
    #|INSERT INTO prices VALUES (2, 20), (3, 30);
  let _ = db.exec_script(setup)
  let inner = db.query("SELECT k FROM stock NATURAL JOIN prices")
  let explicit = db.query("SELECT k FROM stock JOIN prices USING (k)")
  assert_true(@types.results_equiv(inner, explicit, ordered=true))
  assert_eq(inner.rows.map(row => row[0].format()), ["2"])
  let right = db.query(
    "SELECT k FROM stock RIGHT JOIN prices USING (k) ORDER BY k",
  )
  assert_eq(right.rows.map(row => row[0].format()), ["2", "3"])
  let full = db.query(
    "SELECT k, units, price FROM stock FULL OUTER JOIN prices USING (k) ORDER BY k",
  )
  assert_eq(full.rows.map(row => row.map(v => v.format())), [
    ["1", "7", "NULL"],
    ["2", "8", "20"],
    ["3", "NULL", "30"],
  ])
}
```

#### Keep duplicates or remove them

```mbt check
///|
test "readme: CTE column aliases and set operations" {
  let db = @sqlopt.Database::new()
  let prefix = "WITH ids(k) AS (SELECT 1 UNION ALL SELECT 1) SELECT k FROM ids "
  let all_rows = db.query(prefix + "UNION ALL SELECT 2 ORDER BY k")
  let unique_rows = db.query(prefix + "UNION DISTINCT SELECT 2 ORDER BY k")
  assert_eq(all_rows.rows.map(row => row[0].format()), ["1", "1", "2"])
  assert_eq(unique_rows.rows.map(row => row[0].format()), ["1", "2"])
  let recursive_sql =
    #|WITH RECURSIVE seq(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM seq WHERE n < 5)
    #|SELECT SUM(n) FROM seq
  let seq = db.query(recursive_sql)
  assert_true(seq.rows[0][0] is Int(15))
}
```

#### Verify a Top-K query against the baseline

Filter by a list of IDs, a prefix and a missing value. The last sort key makes the two highest-scoring matches deterministic even when scores tie.

```mbt check
///|
test "readme: IN, LIKE, IS NULL and Top-K" {
  let db = @sqlopt.Database::new()
  let setup =
    #|CREATE TABLE tasks (id INT, name TEXT, done INT, score INT);
    #|INSERT INTO tasks VALUES
    #|  (1, 'sql-a', NULL, 8), (2, 'sql-b', NULL, 9), (3, 'sql-c', 1, 10),
    #|  (4, 'web-a', NULL, 12), (5, 'sql-d', NULL, 8), (9, 'sql-e', NULL, 11);
    #|ANALYZE;
  let _ = db.exec_script(setup)
  let sql =
    #|SELECT id FROM tasks
    #|WHERE id IN (1, 2, 3, 4, 5, 6, 7, 8) AND name LIKE 'sql-%' AND done IS NULL
    #|ORDER BY score DESC, id LIMIT 2
  let baseline = db.query_with_level(sql, O0_Baseline)
  let optimized = db.query_with_level(sql, O8_CompiledPipeline)
  assert_true(@types.results_equiv(baseline, optimized, ordered=true))
  assert_eq(optimized.rows.map(row => row[0].format()), ["2", "1"])
}
```

---

## Verified 9-Tier Optimization Progression (`O0_Baseline` → `O8_CompiledPipeline`)

Measured on the 12-query skewed TPC-H analytical suite (`scale=1`: `1,040` rows for `moon bench` 10-batch `mean ± σ`; `scale=2`: `2,050` rows for `Work` & `Logical Work`; bit-exact equivalence verified against `O0_Baseline` across `248/248` tests × `4` backends = `992/992` executions plus `180/180` external `SQLite 3.45.1` oracle queries and the `G01–G30` genbench gate):

| Round | Level | Core Optimization Added | `native` (`moon bench`) | Round Δ (`native`) | `wasm-gc` (`moon bench`) | Round Δ (`wasm-gc`) |
| :---: | :--- | :--- | ---: | :---: | ---: | :---: |
| **0** | `O0_Baseline` | Lexical `NestedLoopJoin` reference oracle | `84.26 ms ± 494.40 µs` | baseline | `88.73 ms ± 4.13 ms` | baseline |
| **1** | `O1_Rewrite` | 6-state `NullAbs` `LEFT->INNER`, `EXISTS`/`IN`/`NOT EXISTS` unnest, pushdown & pruning | `17.71 ms ± 268.63 µs` | **-79.0% (4.76×)** | `15.77 ms ± 694.90 µs` | **-82.2% (5.63×)** |
| **2** | `O2_Physical` | Canonical `Int`/`Float` key hashing, smaller-build `PHashJoin`, streaming `Semi`/`Anti` | `1.10 ms ± 49.14 µs` | **-93.8% (16.10×)** | `811.65 µs ± 26.43 µs` | **-94.9% (19.43×)** |
| **3** | `O3_DPhypCBO` | MCV + 16-bucket histograms, `DPhyp` hypergraph bushy joins, Bloom64 runtime filters | `486.70 µs ± 2.71 µs` | **-55.8% (2.26×)** | `402.99 µs ± 18.16 µs` | **-50.3% (2.01×)** |
| **4** | `O4_Cascades` | Top-down `Memo`, `OrderSpec` (`RangeScan` → `PMergeJoin` → Top-K `StreamAgg`), B&B pruning | `294.56 µs ± 6.90 µs` | **-39.5% (1.65×)** | `248.29 µs ± 5.59 µs` | **-38.4% (1.62×)** |
| **5** | `O5_Vectorized` | `#valtype` Arena + carry-rippling `DPhyp` + 64-bit SWAR | `78.29 µs ± 3.94 µs` | **-73.4% (3.76×)** | `53.53 µs ± 215.55 ns` | **-78.4% (4.64×)** |
| **6** | `O6_LateMat` | `SelBatch` late mat, 64-row ZoneMaps, `ClusteredCSR`, `FAffineMul`, dead-slot pruning | `53.91 µs ± 1.49 µs` | **-31.1% (1.45×)** | `39.42 µs ± 890.37 ns` | **-26.4% (1.36×)** |
| **7** | `O7_HolisticFusion` | Data-free `HolisticProgram` IR, `ColIndex` `LProbePK`, lazy `UnclusteredCSR`, sorted `StrCol` `PStrCmp`, bitmask rewrite | **`28.93 µs ± 796.32 ns`** | **-46.3% (1.86×)** | **`22.81 µs ± 199.25 ns`** | **-42.1% (1.73×)** |
| **8** | `O8_CompiledPipeline` | Flat compiled `CPred`/`CStep` pipeline with `bind_cpred` fallback to O7; same deterministic work as O7 | `28.98 µs ± 70.04 ns` | **+0.2% (1.00×)** | `22.75 µs ± 97.40 ns` | **-0.3% (1.00×)** |
| **Total** | **`O0` → `O7`** | **Cumulative Verified Speedup** | **`84.26 ms` → `28.93 µs`** | **`2,912.5×` faster** | **`88.73 ms` → `22.81 µs`** | **`3,890.0×` faster** |
| **Total** | **`O0` → `O8`** | **Compiled Pipeline Parity (`O8 === O7` work/logical)** | **`84.26 ms` → `28.98 µs`** | **`2,907.5×` faster** | **`88.73 ms` → `22.75 µs`** | **`3,900.2×` faster** |

At `scale=2` (`2,050` base rows, `moon run cmd/main --target native --release`), 12-query execution latency drops from **`315,839.4 µs` (`O0`) to `40.7 µs` (`O7` — `7,768.1×` faster) and `37.7 µs` (`O8`)**, operator work drops to **`101`** (`96,872.4×` less than `O0`), uniform tuple-level `Logical Work` drops to **`4,576`** (`1,022.0×` less), and planner latency drops **`-70.6%`** (`O4` `464.72 µs` → `O7` `136.86 µs`; `O8` `142.29 µs`; `wasm-gc`: `O4` `353.11 µs` → `O7` `100.17 µs`, `-71.6%`). At larger scale factors (`SF=20` / `SF=50`), `O7` improves over `O6` by **`-57.8%` / `-57.2%`** (`native`) and **`-43.1%` / `-41.0%`** (`wasm-gc`), while `O8` improves over `O7` by **`-21.1%` / `-14.0%`** (`native`) and **`-14.6%` / `-10.1%`** (`wasm-gc`); end-to-end `parse + bind + plan + exec` at `scale=1` drops **`-31.5%`** (`native`, `450.91 µs` → `308.84 µs`) and **`-28.0%`** (`wasm-gc`, `384.44 µs` → `276.82 µs`). On the 30-query generalized suite (`G01–G30`, `SF=50`), `O7` work is **`694,353`** / logical **`810,471`** (`14/30` HolisticProgram coverage; `-99.42%` work / `-98.30%` logical vs `O0` at `SF=2`), and `O8` matches `O7` work/logical/rows on every query. Full details in [`BENCHMARK.md`](BENCHMARK.md), [`docs/genbench_baseline.md`](docs/genbench_baseline.md), [`CONFORMANCE.md`](CONFORMANCE.md), and [`docs/audits/`](docs/audits/).

---

## Architecture Overview

```mermaid
flowchart LR
  SQL["SQL Query"] --> Parser["sql/: Zero-Alloc Lexer & Pratt Parser"]
  Parser --> Binder["plan/: Binder & #valtype ColId/RelSet"]
  Binder --> Rewrite["O1: 6-State NullAbs + Unnest + Pushdown"]
  Rewrite --> DPhyp["O3: ColVec ANALYZE + Hypergraph DPhyp"]
  DPhyp --> Cascades["O4: Cascades Memo + OrderSpec + B&B"]
  Cascades --> Arena["O5/O6: #valtype Arena + ZoneMaps + ColIndex"]
  Arena --> Fusion["O7: Bitmask Opt + HolisticProgram Push IR + LProbePK/UCSR"]
  Fusion --> O8["O8: Flat Compiled CPred/CStep Pipeline (O7 fallback)"]
  O8 --> Result["Bit-Exact QueryResult"]
  Prove["verified/: moon prove (92/92 Z3 Goals, 44 Theorems)"] -.-> Rewrite
  Prove -.-> DPhyp
  Prove -.-> Cascades
  Prove -.-> Arena
  Prove -.-> Fusion
```

| Package | Responsibility |
| :--- | :--- |
| [`types/`](types/) | ANSI 3-valued `Value`, `Catalog` (tables + views), `ColTable` / `ColVec` (64-bit SWAR bitmaps, lexicographically sorted `StrCol` with `data = []`, 64-row ZoneMap/Bloom synopses, `ColIndex` [`DenseIdentityPK` / `UniqueDirect` / `MultiCSR`], $O(1)$ `ClusteredCSR`, adaptive on-demand `UnclusteredCSR`, and dual `ExecStats` [`total_work()` & `logical_work()`]). |
| [`sql/`](sql/) | Zero-dependency streaming LL(1) SQL lexer, Pratt expression parser (`CASE WHEN`, `COALESCE`, `BETWEEN`, `IN`, `EXISTS`, window `OVER`), and `SELECT`/`CREATE TABLE`/`CREATE VIEW`/`INSERT VALUES`/`INSERT ... SELECT`/`ANALYZE`/`EXPLAIN` parser (including `RIGHT`/`FULL`/`NATURAL` JOIN, `WITH` column aliases, `UNION DISTINCT`, `WITH RECURSIVE`). |
| [`plan/`](plan/) | `#valtype` `ColId` & 64-bit `RelSet`, name binder (view expansion, window placement, NATURAL/USING coalescing), `LogicalPlan` (incl. `LWindow`), `PhysicalPlan`, data-free `HolisticProgram` IR (`holistic_ir.mbt` incl. `PStrCmp`/`PInSet`), and `EXPLAIN` formatters. |
| [`stats/`](stats/) | Zero-sorting columnar `ANALYZE` (`ndv`, `is_sorted_asc`, Top-K `mcv`, 16-bucket equi-depth `histogram`), interval-fused range selectivity, and Z3-bounded join cardinality (`containment_join_card`, `semi_join_card_bound`). |
| [`optimizer/`](optimizer/) | Nine progressive optimizer tiers (`O0_Baseline` → `O8_CompiledPipeline`): 6-state `NullAbs` & `UInt64` bitmask rewrite (`rewrite.mbt`), Round 10 `LIKE 'prefix%'` range rewrite (`round10_like.mbt`), `DPhyp` hypergraph bushy joins (`dphyp.mbt`), Columbia/Cascades `Memo` (`cascades.mbt`), and `#valtype` flat-array arena + holistic optimization (`vectorized.mbt`). |
| [`exec/`](exec/) | Reference row executor (`executor.mbt`), 64-bit SWAR columnar engine (`columnar.mbt`), late-materialization `ClusteredCSR` + `FAffineMul` engine (`latemat.mbt`), fused push pipeline with `LProbePK`, `LProbeUnclusteredCSR`, `BPStrCmp`, and unboxed `HAVING`/Top-K (`holistic.mbt`), plus Round 10 IN-list hash set (`round10_inlist.mbt`), `IS NULL` bitmap probe (`round10_isnull.mbt`), bounded Top-K heap (`round10_topk.mbt`), window helpers (`round10_window.mbt`), set-op linear merge (`round10_setop.mbt`), and the O8 flat compiled pipeline (`holistic_o8.mbt`). |
| [`verified/`](verified/) | 44 live-wired optimizer, 6-state `NullAbs`, 6-op `IntZoneMap`, loop-invariant binary search, `DenseIdentityPK`, `ClusteredCSR`, sorted-dict, Top-K, IN-list, `LIKE` prefix, `IS NULL`, set-op, and window theorems across `invariants.mbt` + `specs.mbtp` (**`92/92` goals proved** via `moon prove --deny-warn verified`, `prelude_proof_machine_int`: 116/125 proved, 9 nonlinear goals timeout). |
| [`bench_suite/`](bench_suite/) | Deterministic skewed 7-table TPC-H workload (`Q01`–`Q12`, `30 + 1,010 * s` rows), 30-query generalized anti-overfit suite (`G01`–`G30`), and 315-row adversarial SQL generator (`diff_fuzzer.mbt`) for QuickCheck differential fuzzing. |
| [`internal/query/`](internal/query/) | Statement-scoped SELECT preparation, execution, plan formatting and tier comparison for the library, CLI and workbench. |
| [`internal/result_json/`](internal/result_json/) | Shared JSON encoding of column names, SQL values and errors for the CLI and workbench. |
| [`web_api/`](web_api/) & [`web/`](web/) | `#export_name` WasmGC `js-string` foreign-library bridge (**`603,522 B`** `.wasm` / **`214,995 B`** gz, zero JS glue, 5 exports) + self-contained browser SQL plan explorer (`web/index.html`, 12 TPC-H + 10 Round 10 feature presets, 9 tiers `O0` → `O8`). |

---

## Build, Test, Benchmark, Verify & Conform

```bash
# 1. Check formatting, interfaces, and zero-warning compilation across all 4 targets
moon fmt --check
moon info && git diff --exit-code -- '*.mbti'
moon check --deny-warn --target all

# 2. Run the unit tests, Catalan optimality proofs, README doctests & 315-row QuickCheck fuzz queries
moon test --deny-warn --target all

# 3. Verify the invariants with moon prove and Z3
moon prove --deny-warn verified

# 4. Run full 9-level TPC-H progression CLI & statistical benchmarks (SF=1, SF=20, SF=50, E2E)
moon run cmd/main --target native --release
moon bench --target native --release
moon bench --target wasm-gc --release

# 5. Compare the CLI results with the SQLite oracle
moon build cmd/main --target native --release
python3 scripts/sqlite_conformance.py --levels O0,O7,O8
python3 -B scripts/window_frame_gate.py
node scripts/query_gate.mjs  # Node 22+, native CLI + web/sqlopt_engine.wasm

# 6. Run the generalized anti-overfit gate (G01–G30, O7 === O0, O8 === O7 work/logical/rows)
python3 scripts/genbench_gate.py

# 7. Launch the live zero-glue WasmGC browser workbench (web/index.html)
python3 -m http.server 8080 -d web
```

## Known Limitations

`sqlopt` targets analytical SQL (TPC-H-style) and is not a drop-in SQLite replacement:

- **SQL surface**: scalar subqueries in `SELECT`/`WHERE` are not supported; explicit frames are limited to `SUM`, `AVG` and `COUNT` windows with literal offsets. `GROUPS`, `EXCLUDE`, `LAG`, `LEAD` and `NTILE` are unsupported. `LIKE` has no `ESCAPE` clause.
- **Recursive CTEs**: `WITH RECURSIVE` is supported at the top level of a `SELECT` only (not inside derived tables/subqueries); recursive terms must use `UNION` / `UNION ALL`.
- **Views**: a view body may not contain set operations (`UNION`/`INTERSECT`/`EXCEPT`); nested view expansion is capped at 64 levels / 2000 expansions.
- **Persistence & concurrency**: in-memory only — no transactions, WAL, or concurrent writers; DDL/DML are single-process.
- **Optimizer trade-offs**: the `LIKE 'prefix%'` rewrite turns one predicate into two range comparisons; on non-clustered columns this can raise `predicate_evals` (e.g. genbench `G07` +26% vs v1.4.0) even though results are identical. The genbench baseline is refreshed per release.
- **WasmGC bundle**: ~602 KB raw / ~214 KB gzip (grows with each new SQL feature).

## Documentation

- [`README.zh-CN.md`](README.zh-CN.md) — 简体中文 README (installation, quickstart, 9-tier optimization table, verification commands, live demo, and documentation index).
- [`BENCHMARK.md`](BENCHMARK.md) — Full `O0..O8` `native` & `wasm-gc` `moon bench` progression, `SF=20`/`SF=50` scaling, E2E latency, 3-stage planner throughput, and per-query `scale=2` tables.
- [`CONFORMANCE.md`](CONFORMANCE.md) — Automated `SQLite 3.45.1` differential conformance report (`212/212` PASS across 12 TPC-H + 200 adversarial 3VL/NULL/outer-join/window/set-op queries, O0/O7/O8).
- [`docs/genbench_baseline.md`](docs/genbench_baseline.md) — Generalized anti-overfit workload `G01–G30` (30 queries, SF=50 baseline, O8 parity gate).
- [`DESIGN.md`](DESIGN.md) — Deep dive into 6-state `NullAbs`, `DPhyp`, Cascades `Memo`, SWAR, `ColIndex`/`ClusteredCSR`/`UnclusteredCSR`, `HolisticProgram` push fusion, Round 10 SQL/optimizer rules, `92/92` Z3 goals, and `Audit-0`..`Audit-10`.
- [`SKILL.md`](SKILL.md) — MoonBit AI agent integration guide.
- [`ROADMAP.md`](ROADMAP.md) — `v1.5.0` baseline and `v1.6.0` development roadmap.
- [`PROPOSAL.md`](PROPOSAL.md) — 2026-12 MoonBit Open-Source Hackathon submission & acceptance checklist.
- [`CHANGELOG.md`](CHANGELOG.md) — Release history (`0.15.0` / `v1.5.0`).
- [`docs/quickstart-zh.md`](docs/quickstart-zh.md) — 中文逐步教程（含 Round 10 新特性与浏览器工作台说明）。
- [`docs/audits/`](docs/audits/) — Per-round optimization, backend, and benchmark audit reports.
- [`LICENSE`](LICENSE) — Apache-2.0.
- [`NOTICE`](NOTICE) — Third-party notices.
- [`AI_USAGE.md`](AI_USAGE.md) — AI usage and contribution disclosure.
- [`PROJECT_PROPOSAL.md`](PROJECT_PROPOSAL.md) — Project proposal and acceptance criteria.

## Roadmap & Contributing

See the [contributor guide](docs/good-first-issues.md), [toolchain notes](docs/audits/moonbit-native-ice.md), [`ROADMAP.md`](ROADMAP.md) and the [open issues](https://github.com/XinOrigin/sqlopt/issues) for planned work. Contributions are welcome — before opening a PR, run:

```bash
moon fmt --check
moon info && git diff --exit-code -- '*.mbti'
moon check --deny-warn --target all
moon test --deny-warn --target all
moon prove --deny-warn verified
moon build cmd/main --target native --release && python3 scripts/sqlite_conformance.py --levels O0,O7,O8
python3 -B scripts/window_frame_gate.py
node scripts/query_gate.mjs  # Node 22+, native CLI + web/sqlopt_engine.wasm
python3 scripts/genbench_gate.py
```
