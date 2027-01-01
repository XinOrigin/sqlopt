---
name: sqlopt
description: Use the pure-MoonBit `XinOrigin/sqlopt` Cost-Based SQL Query Optimizer (Cascades Memo, DPhyp hypergraph bushy join enumeration, MCV + equi-depth histograms, ColIndex PK/UnclusteredCSR, 64-row ZoneMaps, ClusteredCSR, Whole-Stage Push Fusion, O8 flat compiled pipeline, RIGHT/FULL/NATURAL JOIN, CREATE VIEW, INSERT ... SELECT, window functions, WITH RECURSIVE, UNION DISTINCT, IN-list hash set, LIKE prefix range, IS NULL probe, Top-K heap, 92/92 Z3 moon prove goals across 44 theorems, 180/180 SQLite conformance, G01–G30 genbench, and 64-bit SWAR columnar vectorized engine) to embed analytical SQL, inspect multi-level query plans (`O0_Baseline` through `O8_CompiledPipeline`), run differential SQL testing, or extend optimizer rules.
---

# `XinOrigin/sqlopt` — MoonBit Agent Skill Guide (`v1.5.0`)

`XinOrigin/sqlopt` is a zero-dependency, pure-MoonBit analytical SQL query optimizer and vectorized execution engine supporting all 4 MoonBit backends (`wasm-gc`, `wasm`, `js`, `native`), `moon prove` formal verification (**`92/92` Z3 goals across `44` live-wired theorems**, `prelude_proof_machine_int`: 116/125 proved, 9 nonlinear goals timeout), independent `SQLite 3.45.1` differential conformance (**`180/180` PASS**, O0/O7/O8), the 30-query generalized anti-overfit suite (**`G01–G30`**), and **248** tests × 4 backends = **992** executions. The WasmGC bundle is **596,650 B** raw / **209,928 B** gzip.

## Installation

```bash
moon add XinOrigin/sqlopt
```

Import `"XinOrigin/sqlopt"` (and optionally `"XinOrigin/sqlopt/plan"` or `"XinOrigin/sqlopt/types"`) in your `moon.pkg`:

```moonbit
import {
  "XinOrigin/sqlopt",
  "XinOrigin/sqlopt/plan",
}
```

## Core Usage Patterns

### 1. Create Tables, Insert Data, `ANALYZE`, and Query with `O7_HolisticFusion` / `O8_CompiledPipeline`

Always run `ANALYZE;` (or `db.analyze_all()`) after bulk inserts so `sqlopt` collects exact NDV, Top-K Most-Common-Values (MCV), 16-bucket equi-depth histograms, clustered sort flags (`is_sorted_asc`), 64-row block ZoneMaps/Bloom synopses, per-column `ColIndex` (`DenseIdentityPK` / `UniqueDirect` / `MultiCSR`), sorted `StrCol` dictionaries, `ClusteredCSR` run-offset directories, and caches zero-boxing `ColTable` columns:

```moonbit
let db = @sqlopt.Database::new(level=O7_HolisticFusion)
let _ = db.exec_script(
  "CREATE TABLE depts (id INT NOT NULL, name TEXT NOT NULL);" +
  "CREATE TABLE users (id INT NOT NULL, dept_id INT, salary FLOAT);" +
  "INSERT INTO depts VALUES (1, 'Compiler'), (2, 'Storage');" +
  "INSERT INTO users VALUES (10, 1, 180.0), (11, 1, 220.0), (12, 2, 195.0);" +
  "ANALYZE;"
)
let res = db.query(
  "SELECT d.name, COUNT(*) AS cnt, SUM(u.salary) AS payroll " +
  "FROM depts d JOIN users u ON d.id = u.dept_id " +
  "GROUP BY d.name ORDER BY payroll DESC"
)
```

### 2. Inspect Logical & Physical Plans Across All 9 Tiers (`O0` → `O8`)

Compare plans across `O0_Baseline`, `O1_Rewrite`, `O2_Physical`, `O3_DPhypCBO`, `O4_Cascades`, `O5_Vectorized`, `O6_LateMat`, `O7_HolisticFusion`, and `O8_CompiledPipeline`:

```moonbit
let db = @sqlopt.Database::tpch(scale=2, level=O8_CompiledPipeline)
let plan_report = db.explain(
  "SELECT o.o_orderkey, COUNT(*) FROM orders o JOIN lineitem l ON o.o_orderkey = l.l_orderkey WHERE o.o_orderkey <= 50 GROUP BY o.o_orderkey ORDER BY o.o_orderkey ASC LIMIT 10",
  level=O8_CompiledPipeline,
  analyze=true,
)
```

### 3. Round 10 SQL Surface: Views, `INSERT ... SELECT`, Window Functions, Outer/Natural Joins, Recursive CTE, `UNION DISTINCT`

```moonbit
let db = @sqlopt.Database::new(level=O8_CompiledPipeline)
let _ = db.exec_script(
  "CREATE TABLE depts (id INT NOT NULL, name TEXT NOT NULL);" +
  "CREATE TABLE staff (id INT NOT NULL, dept_id INT, salary FLOAT);" +
  "INSERT INTO depts VALUES (1, 'Optimizer'), (2, 'Storage'), (3, 'Unstaffed');" +
  "INSERT INTO staff VALUES (10, 1, 210.0), (11, 1, 190.0), (12, 2, 175.0);" +
  "CREATE VIEW staff_view (dept_id, salary) AS SELECT dept_id, salary FROM staff;" +
  "CREATE TABLE staff_copy (id INT NOT NULL, dept_id INT, salary FLOAT);" +
  "INSERT INTO staff_copy (id, dept_id, salary) SELECT id + 100, dept_id, salary FROM staff;" +
  "ANALYZE;",
)
let ranked = db.query(
  "SELECT d.name, s.salary, " +
  "ROW_NUMBER() OVER (PARTITION BY d.name ORDER BY s.salary DESC) AS rn, " +
  "RANK() OVER (PARTITION BY d.name ORDER BY s.salary DESC) AS rk, " +
  "SUM(s.salary) OVER (PARTITION BY d.name ORDER BY s.salary DESC) AS running " +
  "FROM depts d RIGHT JOIN staff s ON d.id = s.dept_id " +
  "ORDER BY d.name ASC, s.salary DESC",
)
let view_count = db.query("SELECT COUNT(*) AS n FROM staff_view")
let recursive = db.query(
  "WITH RECURSIVE seq(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM seq WHERE n < 5) " +
  "SELECT SUM(n) AS total FROM seq",
)
let natural = db.query(
  "WITH a(k, v) AS (SELECT id, name FROM depts), b(k, w) AS (SELECT id, name FROM depts) " +
  "SELECT COUNT(*) AS n FROM a NATURAL JOIN b",
)
let union_distinct = db.query(
  "SELECT dept_id FROM staff UNION DISTINCT SELECT dept_id FROM staff_copy ORDER BY dept_id",
)
```

When working from a source checkout, check `CHANGELOG.md` before using unreleased features. The development branch adds `DENSE_RANK` and explicit aggregate `ROWS` and `RANGE` frames. The published `0.15.0` package uses default frames. Run `moon test README.mbt.md --deny-warn --target all` for the source examples. After building the native release CLI, run `python3 -B scripts/window_frame_gate.py` for frame changes.

Key Round 10 rules to remember:
- `RIGHT`/`FULL OUTER`/`NATURAL` JOIN and `USING` follow ANSI 3VL (`NULL = NULL` never matches; `ON` before `WHERE`; `USING`/`NATURAL` coalesce keys).
- `CREATE VIEW` is live (re-evaluated on every query), supports nested views and column lists, and is read-only for DML.
- `INSERT ... SELECT` materializes the source snapshot (self-insert safe), supports column lists/aggregates/0 rows, and is atomic on constraint violations.
- Window functions are allowed only in SELECT/ORDER BY (and derived-table SELECT); default frame is `RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW` (peers included); NULL ordering is `ASC NULLS LAST` / `DESC NULLS FIRST`.
- `WITH RECURSIVE` supports linear `UNION`/`UNION ALL` with 1,000-iteration / 100,000-row limits; `UNION DISTINCT` is an alias for `UNION`.
- Optimizer rules: IN-list hash set (integer lists ≥ 8), `LIKE 'prefix%'` range rewrite, `IS NULL` valid-bitmap probe, bounded Top-K heap for `ORDER BY ... LIMIT`.

### 4. Differential Oracle Verification (`SQLite 3.45.1 === O0_Baseline === O7_HolisticFusion === O8_CompiledPipeline`)

When adding new rewrite, IR lowering, or physical implementation rules in `optimizer/` or `exec/`, always verify bit-exact result equivalence against both `O0_Baseline` and external SQLite 3.45.1:

```bash
moon check --deny-warn --target all
moon test --deny-warn --target all
moon prove --deny-warn verified
moon build cmd/main --target native --release && python3 scripts/sqlite_conformance.py --levels O0,O7,O8
python3 scripts/genbench_gate.py
```

## Package Architecture

- `XinOrigin/sqlopt/types`: `Value` (ANSI 3VL), `Catalog` (tables + views), `Table`, `ColTable` / `ColVec` (64-bit SWAR bitmaps, lexicographically sorted `StrCol` with `data = []`, 64-row block `ColSynopsis` ZoneMaps/Bloom filters, per-column `ColIndex`, $O(1)$ `ClusteredCSR`, adaptive on-demand `UnclusteredCSR`, and dual `ExecStats` [`total_work()` & `logical_work()`]).
- `XinOrigin/sqlopt/sql`: Zero-dependency streaming LL(1) SQL lexer, Pratt expression parser, and DDL/DML/`SELECT` parser (incl. `CREATE VIEW`, `INSERT ... SELECT`, `RIGHT`/`FULL`/`NATURAL` JOIN, window `OVER`, `WITH` column aliases, `UNION DISTINCT`, `WITH RECURSIVE`).
- `XinOrigin/sqlopt/plan`: `#valtype` `ColId` & `RelSet` bitsets, binder (view expansion, window placement, NATURAL/USING coalescing), `LogicalPlan` (incl. `LWindow`), `PhysicalPlan`, data-free Whole-Stage Pipeline IR (`holistic_ir.mbt` incl. `PStrCmp`/`PInSet`), and `EXPLAIN` formatters.
- `XinOrigin/sqlopt/stats`: Zero-sorting columnar `ANALYZE` statistics collector, Top-K MCV + 16-bucket equi-depth histogram selectivity & Z3-bounded join containment estimator.
- `XinOrigin/sqlopt/optimizer`:
  - `O0_Baseline` (`baseline.mbt`): Reference unoptimized planner.
  - `O1_Rewrite` (`rewrite.mbt`, `round10_like.mbt`): Constant folding, `EXISTS`/`IN`/`NOT EXISTS`/safe-`NOT IN` (`NaN`-guarded) subquery unnesting, 6-state Z3-proved `NullAbs` outer-to-inner join promotion (incl. `RIGHT`/`FULL`/`NATURAL`), `LIKE 'prefix%'` range rewrite, transitive predicate inference, pushdown, and dead-column pruning.
  - `O2_Physical` (`physical.mbt`): Smaller-build `PHashJoin` & streaming `Semi`/`Anti` hash joins.
  - `O3_DPhypCBO` (`dphyp.mbt`): Moerkotte-Neumann `DPhyp` hypergraph bushy join enumerator + dynamic Bloom/min-max runtime filters.
  - `O4_Cascades` (`cascades.mbt`): Columbia/Cascades top-down `Memo`, `OrderSpec` propagation (`RangeScan` -> `PMergeJoin` -> `PStreamAggregate` -> `PSort` elision), Top-K `limit_hint` demand pushdown, and Z3-backed Branch-and-Bound pruning.
  - `O5_Vectorized` (`vectorized.mbt`): `#valtype` flat-array Memo Arena + carry-rippling bitmask `DPhyp` + 64-bit SWAR columnar plan lowering.
  - `O6_LateMat` (`vectorized.mbt`): Selection-vector late materialization, 64-row ZoneMap pruning, `ClusteredCSR` $O(1)$ index joins, `FAffineMul`, and direct-address hashing.
  - `O7_HolisticFusion` (`rewrite.mbt`, `vectorized.mbt`): Structural-sharing `UInt64` bitmask pushdown, zero-boxing Cascades arena, and data-free `HolisticProgram` pipeline IR compilation (`LProbePK`, adaptive `UnclusteredCSR`, sorted-dict `PStrCmp`, `BPInSet`).
  - `O8_CompiledPipeline` (`holistic_o8.mbt`): Flat compiled `CPred`/`CStep` pipeline with O7 fallback; deterministic `work`/`logical_work` parity with O7.
- `XinOrigin/sqlopt/exec`: Reference row executor (`executor.mbt`), 64-bit SWAR columnar engine (`columnar.mbt`), selection-vector late-materialization engine (`latemat.mbt`), compiled Whole-Stage Push Fusion engine (`holistic.mbt`), and Round 10 helpers (`round10_inlist.mbt`, `round10_isnull.mbt`, `round10_topk.mbt`, `round10_window.mbt`, `round10_setop.mbt`).
- `XinOrigin/sqlopt/verified`: 44 live-wired formally proved optimizer, 6-state `NullAbs`, 6-op `IntZoneMap`, loop-invariant `lower_bound`/`upper_bound`, `DenseIdentityPK`, `ClusteredCSR`, sorted-dict, Top-K, IN-list, `LIKE` prefix, `IS NULL`, set-op, and window theorems across `invariants.mbt` + `specs.mbtp` (**`92/92` goals proved** via `moon prove` + Z3, `prelude_proof_machine_int`: 116/125 proved, 9 nonlinear goals timeout).
- `XinOrigin/sqlopt/bench_suite`: Deterministic 7-table TPC-H workload (`Q01`–`Q12`), 30-query generalized anti-overfit suite (`G01`–`G30`), and 315-row adversarial SQL generator.
