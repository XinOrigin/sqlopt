# `sqlopt` Roadmap

This roadmap tracks the work planned for the 2026–2027 MoonBit Open-Source Hackathon (December 2026 season + Q2 quarterly review) and the longer-term direction of the project. Every item is tracked as a GitHub Issue; PRs are welcome.

## Baseline — `v1.5.0` (published 2026-12-24)

- Pure-MoonBit cost-based SQL optimizer with 9 progressive tiers (`O0_Baseline` → `O8_CompiledPipeline`).
- Round 10 SQL surface: `RIGHT`/`FULL OUTER`/`NATURAL` JOIN, `CREATE VIEW`, `INSERT ... SELECT`, window functions (`ROW_NUMBER`, `RANK`, `SUM`/`AVG`/`COUNT OVER`), `WITH` column aliases, `UNION DISTINCT`, and `WITH RECURSIVE`.
- Round 10 optimizer rules: IN-list hash set, `LIKE 'prefix%'` range rewrite, `IS NULL` valid-bitmap probe, and bounded Top-K heap for `ORDER BY ... LIMIT`.
- `moon prove` (Why3 + Z3): 44 live-wired theorems, 92/92 goals, 0 timeouts (`prelude_proof_machine_int`: 116/125 proved, 9 nonlinear goals timeout).
- SQLite 3.45.1 differential conformance: 180/180 (12 TPC-H + 168 adversarial, O0/O7/O8); genbench G01–G30 (30 queries, SF=50 O7 work 694,353 / logical 810,471, 14/30 holistic, O8 parity gate).
- 248 tests × 4 backends = 992 executions; 4-target CI; zero-glue WasmGC browser workbench (596,650 B raw / 209,928 B gzip, 9 tiers, 12 TPC-H + 10 Round 10 feature presets).

## `v1.4.0` — SQL Surface & Developer Experience (December 2026 season)

Goal: close the most visible SQL feature gaps and make `sqlopt` usable as a standalone CLI tool, with every feature verified against SQLite and covered across all 4 backends.

- [x] **CTE (`WITH`)** — non-recursive `WITH name AS (SELECT ...)`, multiple CTEs, CTE references in `FROM`, and `EXPLAIN` support.
- [x] **Set operations** — `UNION`, `UNION ALL`, `INTERSECT`, `EXCEPT` with compound `ORDER BY` / `LIMIT` / `OFFSET`.
- [x] **`JOIN ... USING (col)`** — desugared to an equi-join with coalesced output column.
- [ ] **CLI REPL & CSV** — `sqlopt repl` with `.tables`, `.schema`, `.read`, `.import`, `.mode csv`, `.quit`; non-interactive `--csv` output.
- [x] **Conformance expansion** — add CTE / set-op / `USING` / CSV cases to `scripts/sqlite_conformance.py` (target ≥ 60 differential queries).
- [x] **`O8_CompiledPipeline`** — flat `#valtype` compiled pipeline (`CPred` / `CStep`) with O7 fallback, exposed in the CLI, `EXPLAIN` and the WasmGC browser bridge.
- [x] **Docs** — Chinese README (`README.zh-CN.md`) and a step-by-step quickstart tutorial.
- [x] **Release** — publish `XinOrigin/sqlopt@0.14.0` to mooncakes.io, tag `v1.4.0`, update the browser workbench presets.

## `v1.5.0` — Query Power & Community (January 2027 quarterly review)

Goal: deepen SQL coverage and grow the MoonBit ecosystem footprint.

- [x] **Outer join completeness** — `RIGHT JOIN`, `FULL OUTER JOIN`, and `NATURAL JOIN` with ANSI 3VL semantics, `USING` convergence, and SQLite conformance.
- [x] **Views & DML** — `CREATE VIEW` (column lists, nested, live re-evaluation) and `INSERT ... SELECT` (column lists, self-insert snapshot, aggregates, 0-row no-op).
- [x] **Optimizer rules** — IN-list hash set, `LIKE 'prefix%'` range rewrite, `IS NULL` valid-bitmap probe, and bounded Top-K heap for `ORDER BY ... LIMIT`.
- [x] **Window functions** — `ROW_NUMBER`, `RANK`, and `SUM`/`AVG`/`COUNT OVER (PARTITION BY ... ORDER BY ...)` with default `RANGE` peer frames.
- [x] **Formal verification** — 17 new `moon prove` theorems for the new rewrite rules, set operations, and window helpers (44 total, 92/92 goals; `machine_int`: 116/125 proved).
- [x] **Conformance & genbench** — `A97–A168` (180/180 total) and `G21–G30` (30-query genbench with per-query O8 parity gate).
- [x] **Release** — publish `XinOrigin/sqlopt@0.15.0` to mooncakes.io, tag `v1.5.0`, and update the browser workbench version/presets (R10-W4-05).
- [ ] **Community** — local skill draft, technical walkthrough, and Good First Issue curation are ready; the `moonbitlang/skills` upstream PR is still pending (#8).

## `v1.6.0` — Window Depth, CLI & Holistic Coverage (next quarterly cycle)

Goal: close the remaining SQL surface gaps, make the CLI self-sufficient, and extend holistic compilation to the Round 10 shapes.

- [x] **Runnable SQL examples** — [README doctests](README.mbt.md#sql-examples-you-can-run) cover windows, DML, joins, set operations and Top-K (#40).
- [x] **Dense ranking** — `DENSE_RANK()` counts peer groups within each partition across O0–O8 ([#37](https://github.com/XinOrigin/sqlopt/issues/37), unreleased).
- [x] **Aggregate window frames** — explicit `ROWS` and `RANGE`, two verified boundary helpers, [A189–A200](CONFORMANCE.md) and an [896-query frame matrix](scripts/window_frame_gate.py) with [local verification results](docs/audits/window-frames.md) ([#38](https://github.com/xinorigin/sqlopt/issues/38), unreleased).
- [ ] **Window functions** — `NTILE`, `LAG` and `LEAD`.
- [ ] **Views & DML** — `CREATE VIEW IF NOT EXISTS`, `DROP VIEW`, updatable views, `INSERT ... SELECT` with `ON CONFLICT` / `RETURNING`, and multi-table inserts.
- [ ] **Recursive CTE** — `CYCLE`/`SEARCH` clauses and graph-traversal helpers.
- [ ] **LIKE** — full `ESCAPE` clause semantics (with conformance coverage).
- [ ] **CLI REPL & CSV** — interactive `sqlopt repl` with `.tables`, `.schema`, `.read`, `.import`, `.mode csv`, `.quit`; non-interactive `--csv` output (carried from `v1.4.0`).
- [ ] **HolisticProgram coverage** — extend the data-free IR to window functions, `RIGHT`/`FULL OUTER`/`NATURAL` JOIN, `UNION DISTINCT`, and CTE aliases (currently 14/30 genbench queries).
- [ ] **Distinct aggregates** — optimize `COUNT(DISTINCT)` / `SUM(DISTINCT)` (G14 dominates genbench work/exec time).
- [ ] **O8 compiled pipeline** — compile the new shapes (`BPInSet`, windows, outer joins) instead of falling back to O7.
- [x] **SQLite conformance** — [A169–A188](CONFORMANCE.md) cover ranking, outer joins, views, inserts, predicate boundaries and recursive limits ([#39](https://github.com/XinOrigin/sqlopt/issues/39)). A183 uses SQLite `instr` for literal prefix semantics.
- [ ] **Verification** — add genbench queries beyond `G30` and `moon prove` invariants for recursive CTE termination.
- [ ] **Release** — publish `XinOrigin/sqlopt@0.16.0` / `v1.6.0`.

## Guiding Principles

1. **Bit-exact equivalence** — every optimization tier must produce the same result as `O0_Baseline` and SQLite.
2. **Zero external dependencies** — pure MoonBit across `wasm`, `wasm-gc`, `js`, and `native`.
3. **Evidence over claims** — every feature ships with tests, conformance cases, and reproducible benchmarks.
4. **Small, reviewable commits** — one feature per PR, linked to an issue.
