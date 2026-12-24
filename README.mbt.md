# `sqlopt` — Pure-MoonBit Cost-Based SQL Query Optimizer & Holistic Push Engine

[![CI](https://github.com/XinOrigin/sqlopt/actions/workflows/ci.yml/badge.svg)](https://github.com/XinOrigin/sqlopt/actions/workflows/ci.yml)
[![License: Apache-2.0](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)
[![Targets: wasm-gc | wasm | js | native](https://img.shields.io/badge/MoonBit_1.0-wasm--gc_%7C_wasm_%7C_js_%7C_native-10b981)](moon.mod)
[![Formal Verification: moon prove 75/75 Z3](https://img.shields.io/badge/moon_prove-75%2F75_Proved_(Why3_%2B_Z3)-6366f1)](verified/invariants.mbt)
[![SQLite 3.45.1 Conformance: 108/108](https://img.shields.io/badge/SQLite_3.45.1_Oracle-108%2F108_PASS-0ea5e9)](CONFORMANCE.md)
[![mooncakes.io](https://img.shields.io/badge/mooncakes.io-XinOrigin%2Fsqlopt-f59e0b.svg)](https://mooncakes.io/docs/XinOrigin/sqlopt)
[![Live Demo](https://img.shields.io/badge/Live_Demo-GitHub_Pages-22c55e.svg)](https://xinorigin.github.io/sqlopt/)

`sqlopt` (`v1.4.0`) is a **zero-dependency, pure-MoonBit** analytical SQL query optimizer and columnar vectorized execution engine built for embedded browser OLAP (**`515 KB`** `wasm-gc` / **`183 KB`** gzipped, loaded directly via WasmGC `js-string` builtins with zero JS glue), edge analytics, and database compiler research.

## Install

```bash
moon add XinOrigin/sqlopt
```

Import `"XinOrigin/sqlopt"` (and optionally `"XinOrigin/sqlopt/plan"` or `"XinOrigin/sqlopt/types"`) in your `moon.pkg`. Try the live browser workbench at **https://xinorigin.github.io/sqlopt/**.

> **Version note**: mooncakes.io only accepts `0.x` versions before MoonBit 1.0 GA, so the registry package is published as **`0.14.0`** — the same content as GitHub release **`v1.4.0`**.

It implements a complete **8-tier optimization hierarchy (`O0_Baseline` → `O7_HolisticFusion`) plus the `O8_CompiledPipeline` flat compiled-pipeline tier** combining **6-state `NullAbs` algebraic rewrites**, **correlated subquery unnesting**, **zero-sorting columnar `ANALYZE` (Top-K MCV + 16-bucket equi-depth histograms)**, **Moerkotte-Neumann `DPhyp` hypergraph bushy join enumeration**, **Columbia/Cascades top-down property-driven `Memo` search**, **64-bit SWAR validity-bitmap columnar execution**, **64-row ZoneMaps + $O(1)$ `ClusteredCSR` / `ColIndex` (`DenseIdentityPK`, `UniqueDirect`, `MultiCSR`) / lazy `UnclusteredCSR` + sorted `StrCol` dictionaries**, **data-free `HolisticProgram` Whole-Stage Push Fusion**, **`moon prove` (`Why3` + `Z3`) formally verified invariants (`75/75` goals across `27` live-wired theorems, 0 timeouts; `prelude_proof_machine_int`: 99/108 proved, 9 nonlinear goals timeout)**, and **independent `SQLite 3.45.1` differential conformance (`108/108` passed)**.

---

## Verified 8-Tier Optimization Progression (Every Round ≥ 30% Faster)

Measured on the 12-query skewed TPC-H analytical suite (`scale=1`: `1,040` rows for `moon bench` 10-batch `mean ± σ`; `scale=2`: `2,050` rows for `Work` & `Logical Work`; bit-exact equivalence verified against `O0_Baseline` across `73/73` tests × `4` backends = `292/292` executions plus `108/108` external `SQLite 3.45.1` oracle queries):

| Round | Level | Core Optimization Added | `native` (`moon bench`) | Round Δ (`native`) | `wasm-gc` (`moon bench`) | Round Δ (`wasm-gc`) | `scale=2` Work |
| :---: | :--- | :--- | ---: | :---: | ---: | :---: | ---: |
| **0** | `O0_Baseline` | Lexical `NestedLoopJoin` reference oracle | `247.19 ms` | baseline | `261.18 ms` | baseline | `9,784,105` |
| **1** | `O1_Rewrite` | 6-state `NullAbs` `LEFT->INNER`, `EXISTS`/`IN`/`NOT EXISTS` unnest, pushdown & pruning | `48.54 ms` | **-80.4%** | `45.23 ms` | **-82.7%** | `2,944,038` (**-69.9%**) |
| **2** | `O2_Physical` | Canonical `Int`/`Float` key hashing, smaller-build `PHashJoin`, streaming `Semi`/`Anti` | `2.59 ms` | **-94.7%** | `2.18 ms` | **-95.2%** | `68,401` (**-97.7%**) |
| **3** | `O3_DPhypCBO` | MCV + 16-bucket histograms, `DPhyp` hypergraph bushy joins, Bloom64 runtime filters | `1.23 ms` | **-52.5%** | `1.11 ms` | **-49.1%** | `36,254` (**-47.0%**) |
| **4** | `O4_Cascades` | Top-down `Memo`, `OrderSpec` (`RangeScan` → `PMergeJoin` → Top-K `StreamAgg`), B&B pruning | `794.59 µs` | **-35.4%** | `718.62 µs` | **-35.3%** | `21,536` (**-40.6%**) |
| **5** | `O5_Vectorized` | `#valtype` Arena (`-54.5%` / `-54.1%` plan time) + carry-rippling `DPhyp` + 64-bit SWAR | `222.46 µs` | **-72.0%** | `215.11 µs` | **-70.1%** | `520` (**-97.6%**) |
| **6** | `O6_LateMat` | `SelBatch` late mat, 64-row ZoneMaps, `ClusteredCSR`, `FAffineMul`, dead-slot pruning | `154.91 µs` | **-30.4%** | `123.26 µs` | **-42.7%** | `359` (**-31.0%**) |
| **7–8** | `O7_HolisticFusion` | Data-free `HolisticProgram` IR, `ColIndex` `LProbePK`, lazy `UnclusteredCSR`, sorted `StrCol` `PStrCmp`, bitmask rewrite (`-40.6%` / `-42.9%` plan vs `O5`) | **`87.59 µs`** | **-43.5%** | **`78.61 µs`** | **-36.2%** | **`101` (-71.9%)** |
| **Total** | **`O0` → `O7`** | **Cumulative Verified Speedup** | **`2,822.1×`** | **All ≥ 30%** | **`3,322.5×`** | **All ≥ 30%** | **`96,872.3×` less work** |

At `scale=2` (`2,050` base rows, `moon run cmd/main --target native --release`), 12-query execution latency drops from **`967,394.9 µs` (`O0`) to `126.1 µs` (`O7` — `7,669.3×` faster)**, operator work drops to **`101`** (`-71.9%` vs `O6`, `-49.2%` vs Round 7), uniform tuple-level `Logical Work` drops to **`4,576`** (`-66.5%` vs `O6`), and planner latency drops **`-78.0%`** (`O4` `1,740.1 µs` → `O7` `382.9 µs`, **`-48.1%` vs `O6`**). At larger scale factors (`SF=20` / `SF=50`), `O7` outperforms `O6` by **`-36.5%`** (`914.7 µs` vs `1.44 ms`) and **`-36.0%`** (`2.24 ms` vs `3.50 ms`), and end-to-end `parse + bind + plan + exec` drops **`-30.5%`** (`1.64 ms` → `1.14 ms`). Full details in [`BENCHMARK.md`](BENCHMARK.md), [`CONFORMANCE.md`](CONFORMANCE.md), and [`docs/audits/`](docs/audits/).

---

## Runnable Quickstart (`moon test` Doctest Verified)

Every `mbt check` block below is compiled and executed across `wasm`, `wasm-gc`, `js`, and `native` during `moon test`:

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
  Fusion --> Result["Bit-Exact QueryResult"]
  Prove["verified/: moon prove (75/75 Z3 Goals, 27 Theorems)"] -.-> Rewrite
  Prove -.-> DPhyp
  Prove -.-> Cascades
  Prove -.-> Arena
  Prove -.-> Fusion
```

| Package | Responsibility |
| :--- | :--- |
| [`types/`](types/) | ANSI 3-valued `Value`, `Catalog`, `ColTable` / `ColVec` (64-bit SWAR bitmaps, lexicographically sorted `StrCol` with `data = []`, 64-row ZoneMap/Bloom synopses, `ColIndex` [`DenseIdentityPK` / `UniqueDirect` / `MultiCSR`], $O(1)$ `ClusteredCSR`, adaptive on-demand `UnclusteredCSR`, and dual `ExecStats` [`total_work()` & `logical_work()`]). |
| [`sql/`](sql/) | Zero-dependency streaming LL(1) SQL lexer, Pratt expression parser (`CASE WHEN`, `COALESCE`, `BETWEEN`, `IN`, `EXISTS`), and `SELECT`/`CREATE`/`INSERT`/`ANALYZE`/`EXPLAIN` parser. |
| [`plan/`](plan/) | `#valtype` `ColId` & 64-bit `RelSet`, name binder, `LogicalPlan`, `PhysicalPlan`, data-free `HolisticProgram` IR (`holistic_ir.mbt` incl. `PStrCmp`), and `EXPLAIN` formatters. |
| [`stats/`](stats/) | Zero-sorting columnar `ANALYZE` (`ndv`, `is_sorted_asc`, Top-K `mcv`, 16-bucket equi-depth `histogram`), interval-fused range selectivity, and Z3-bounded join cardinality (`containment_join_card`, `semi_join_card_bound`). |
| [`optimizer/`](optimizer/) | Eight progressive optimizer tiers (`O0_Baseline` → `O7_HolisticFusion`): 6-state `NullAbs` & `UInt64` bitmask rewrite (`rewrite.mbt`), `DPhyp` hypergraph bushy joins (`dphyp.mbt`), Columbia/Cascades `Memo` (`cascades.mbt`), and `#valtype` flat-array arena + holistic optimization (`vectorized.mbt`). |
| [`exec/`](exec/) | Reference row executor (`executor.mbt`), 64-bit SWAR columnar engine (`columnar.mbt`), late-materialization `ClusteredCSR` + `FAffineMul` engine (`latemat.mbt`), and fused push pipeline with `LProbePK`, `LProbeUnclusteredCSR`, `BPStrCmp`, and unboxed `HAVING`/Top-K (`holistic.mbt`). |
| [`verified/`](verified/) | 27 live-wired optimizer, 6-state `NullAbs`, 6-op `IntZoneMap`, loop-invariant binary search, `DenseIdentityPK`, `ClusteredCSR`, sorted-dict, and Top-K theorems across `invariants.mbt` + `specs.mbtp` (**`75/75` goals proved** via `moon prove --deny-warn verified`, `prelude_proof_machine_int`: 99/108 proved, 9 nonlinear goals timeout). |
| [`bench_suite/`](bench_suite/) | Deterministic skewed 7-table TPC-H workload (`Q01`–`Q12`, `30 + 1,010 * s` rows) + 315-row adversarial SQL generator (`diff_fuzzer.mbt`) for QuickCheck differential fuzzing. |
| [`web_api/`](web_api/) & [`web/`](web/) | `#export_name` WasmGC `js-string` foreign-library bridge (**`515 KB`** `.wasm` / **`183 KB`** gz, zero JS glue) + self-contained browser SQL plan explorer (`web/index.html`). |

---

## Build, Test, Benchmark, Verify & Conform

```bash
# 1. Check formatting, interfaces, and zero-warning compilation across all 4 targets
moon fmt --check
moon check --deny-warn --target all

# 2. Run all 73 unit tests, Catalan optimality proofs, README doctests & 315-row QuickCheck fuzz queries
moon test --deny-warn --target all

# 3. Formally verify all 27 live-wired invariants (75/75 Z3 goals) via Why3 + Z3
moon prove --deny-warn verified

# 4. Run full 8-level TPC-H progression CLI & statistical benchmarks (SF=1, SF=20, SF=50, E2E)
moon run cmd/main --target native --release
moon bench --target native --release
moon bench --target wasm-gc --release

# 5. Run independent external differential conformance against SQLite 3.45.1 (108/108 queries)
moon build cmd/main --target native --release
python3 scripts/sqlite_conformance.py

# 6. Launch the live zero-glue WasmGC browser workbench (web/index.html)
python3 -m http.server 8080 -d web
```

## Documentation

- [`README.zh-CN.md`](README.zh-CN.md) — 简体中文 README (installation, quickstart, 8-tier optimization table, verification commands, live demo, and documentation index).
- [`BENCHMARK.md`](BENCHMARK.md) — Full `O0..O7` `native` & `wasm-gc` `moon bench` progression, `SF=20`/`SF=50` scaling, E2E latency, 3-stage planner throughput, and per-query `scale=2` tables.
- [`CONFORMANCE.md`](CONFORMANCE.md) — Automated `SQLite 3.45.1` differential conformance report (`108/108` PASS across 12 TPC-H + 96 adversarial 3VL/NULL queries).
- [`DESIGN.md`](DESIGN.md) — Deep dive into 6-state `NullAbs`, `DPhyp`, Cascades `Memo`, SWAR, `ColIndex`/`ClusteredCSR`/`UnclusteredCSR`, `HolisticProgram` push fusion, `75/75` Z3 goals, and `Audit-0`..`Audit-8`.
- [`SKILL.md`](SKILL.md) — MoonBit AI agent integration guide.
- [`ROADMAP.md`](ROADMAP.md) — `v1.4.0` / `v1.5.0` development roadmap and open work items.
- [`PROPOSAL.md`](PROPOSAL.md) — 2026-12 MoonBit Open-Source Hackathon submission & acceptance checklist.
- [`LICENSE`](LICENSE) — Apache-2.0.

## Roadmap & Contributing

See [`ROADMAP.md`](ROADMAP.md) and the [open issues](https://github.com/XinOrigin/sqlopt/issues) for planned work. Contributions are welcome — before opening a PR, run:

```bash
moon fmt --check
moon check --deny-warn --target all
moon test --deny-warn --target all
moon build cmd/main --target native --release && python3 scripts/sqlite_conformance.py
```