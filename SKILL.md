---
name: sqlopt
description: Use the pure-MoonBit `XinOrigin/sqlopt` Cost-Based SQL Query Optimizer (Cascades Memo, DPhyp hypergraph bushy join enumeration, MCV + equi-depth histograms, ColIndex PK/UnclusteredCSR, 64-row ZoneMaps, ClusteredCSR, Whole-Stage Push Fusion, O8 flat compiled pipeline, 75/75 Z3 moon prove goals, and 64-bit SWAR columnar vectorized engine) to embed analytical SQL, inspect multi-level query plans (`O0_Baseline` through `O8_CompiledPipeline`), run differential SQL testing, or extend optimizer rules.
---

# `XinOrigin/sqlopt` — MoonBit Agent Skill Guide (`v1.4.0`)

`XinOrigin/sqlopt` is a zero-dependency, pure-MoonBit analytical SQL query optimizer and vectorized execution engine supporting all 4 MoonBit backends (`wasm-gc`, `wasm`, `js`, `native`), `moon prove` formal verification (**`75/75` Z3 goals across `27` live-wired theorems**, `prelude_proof_machine_int`: 99/108 proved, 9 nonlinear goals timeout), and independent `SQLite 3.45.1` differential conformance (**`108/108` PASS**).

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

### 1. Create Tables, Insert Data, `ANALYZE`, and Query with `O7_HolisticFusion`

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

### 2. Inspect Logical & Physical Plans with `EXPLAIN ANALYZE`

Compare plans across any of the 8 optimization tiers (`O0_Baseline`, `O1_Rewrite`, `O2_Physical`, `O3_DPhypCBO`, `O4_Cascades`, `O5_Vectorized`, `O6_LateMat`, `O7_HolisticFusion`):

```moonbit
let db = @sqlopt.Database::tpch(scale=2, level=O7_HolisticFusion)
let plan_report = db.explain(
  "SELECT o.o_orderkey, COUNT(*) FROM orders o JOIN lineitem l ON o.o_orderkey = l.l_orderkey WHERE o.o_orderkey <= 50 GROUP BY o.o_orderkey ORDER BY o.o_orderkey ASC LIMIT 10",
  level=O7_HolisticFusion,
  analyze=true,
)
```

### 3. Differential Oracle Verification (`SQLite 3.45.1 === O0_Baseline === O7_HolisticFusion`)

When adding new rewrite, IR lowering, or physical implementation rules in `optimizer/` or `exec/`, always verify bit-exact result equivalence against both `O0_Baseline` and external SQLite 3.45.1:

```bash
moon check --deny-warn --target all
moon test --deny-warn --target all
moon prove --deny-warn verified
moon build cmd/main --target native --release && python3 scripts/sqlite_conformance.py
```

## Package Architecture

- `XinOrigin/sqlopt/types`: `Value` (ANSI 3VL), `Catalog`, `Table`, `ColTable` / `ColVec` (64-bit SWAR bitmaps, lexicographically sorted `StrCol` with `data = []`, 64-row block `ColSynopsis` ZoneMaps/Bloom filters, per-column `ColIndex`, $O(1)$ `ClusteredCSR`, adaptive on-demand `UnclusteredCSR`, and dual `ExecStats` [`total_work()` & `logical_work()`]).
- `XinOrigin/sqlopt/sql`: Zero-dependency streaming LL(1) SQL lexer, Pratt expression parser, and DDL/DML/`SELECT` parser.
- `XinOrigin/sqlopt/plan`: `#valtype` `ColId` & `RelSet` bitsets, binder, `LogicalPlan`, `PhysicalPlan`, data-free Whole-Stage Pipeline IR (`holistic_ir.mbt` incl. `PStrCmp`), and `EXPLAIN` formatters.
- `XinOrigin/sqlopt/stats`: Zero-sorting columnar `ANALYZE` statistics collector, Top-K MCV + 16-bucket equi-depth histogram selectivity & Z3-bounded join containment estimator.
- `XinOrigin/sqlopt/optimizer`:
  - `O0_Baseline` (`baseline.mbt`): Reference unoptimized planner.
  - `O1_Rewrite` (`rewrite.mbt`): Constant folding, `EXISTS`/`IN`/`NOT EXISTS`/safe-`NOT IN` (`NaN`-guarded) subquery unnesting, 6-state Z3-proved `NullAbs` outer-to-inner join promotion, transitive predicate inference, pushdown, and dead-column pruning.
  - `O2_Physical` (`physical.mbt`): Smaller-build `PHashJoin` & streaming `Semi`/`Anti` hash joins.
  - `O3_DPhypCBO` (`dphyp.mbt`): Moerkotte-Neumann `DPhyp` hypergraph bushy join enumerator + dynamic Bloom/min-max runtime filters.
  - `O4_Cascades` (`cascades.mbt`): Columbia/Cascades top-down `Memo`, `OrderSpec` propagation (`RangeScan` -> `PMergeJoin` -> `PStreamAggregate` -> `PSort` elision), Top-K `limit_hint` demand pushdown, and Z3-backed Branch-and-Bound pruning.
  - `O5_Vectorized` (`vectorized.mbt`): `#valtype` flat-array Memo Arena + carry-rippling bitmask `DPhyp` + 64-bit SWAR columnar plan lowering.
  - `O6_LateMat` (`vectorized.mbt`): Selection-vector late materialization, 64-row ZoneMap pruning, `ClusteredCSR` $O(1)$ index joins, `FAffineMul`, and direct-address hashing.
  - `O7_HolisticFusion` (`rewrite.mbt`, `vectorized.mbt`): Structural-sharing `UInt64` bitmask pushdown, zero-boxing Cascades arena, and data-free `HolisticProgram` pipeline IR compilation (`LProbePK`, adaptive `UnclusteredCSR`, sorted-dict `PStrCmp`).
- `XinOrigin/sqlopt/exec`: Reference row executor (`executor.mbt`), 64-bit SWAR columnar engine (`columnar.mbt`), selection-vector late-materialization engine (`latemat.mbt`), and compiled Whole-Stage Push Fusion engine (`holistic.mbt`).
- `XinOrigin/sqlopt/verified`: 27 live-wired formally proved optimizer, 6-state `NullAbs`, 6-op `IntZoneMap`, loop-invariant `lower_bound`/`upper_bound`, `DenseIdentityPK`, `ClusteredCSR`, sorted-dict, Top-K, and SWAR theorems across `invariants.mbt` + `specs.mbtp` (**`75/75` goals proved** via `moon prove` + Z3, `prelude_proof_machine_int`: 99/108 proved, 9 nonlinear goals timeout).
