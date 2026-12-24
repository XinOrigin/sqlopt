# `sqlopt` Roadmap

This roadmap tracks the work planned for the 2026–2027 MoonBit Open-Source Hackathon (December 2026 season + Q2 quarterly review) and the longer-term direction of the project. Every item is tracked as a GitHub Issue; PRs are welcome.

## Baseline — `v1.3.0` (published 2026-12-23)

- Pure-MoonBit cost-based SQL optimizer with 8 progressive tiers (`O0_Baseline` → `O7_HolisticFusion`).
- 6-state `NullAbs` rewrite, subquery unnesting, `DPhyp` hypergraph joins, Cascades `Memo`, `#valtype` arena, 64-bit SWAR columnar execution, `ColIndex` / `ClusteredCSR` / `UnclusteredCSR`, `HolisticProgram` whole-stage push fusion.
- `moon prove` (Why3 + Z3) formal invariants, SQLite differential conformance (`108/108`), 4-target CI, zero-glue WasmGC browser workbench.

## `v1.4.0` — SQL Surface & Developer Experience (December 2026 season)

Goal: close the most visible SQL feature gaps and make `sqlopt` usable as a standalone CLI tool, with every feature verified against SQLite and covered across all 4 backends.

- [x] **CTE (`WITH`)** — non-recursive `WITH name AS (SELECT ...)`, multiple CTEs, CTE references in `FROM`, and `EXPLAIN` support.
- [x] **Set operations** — `UNION`, `UNION ALL`, `INTERSECT`, `EXCEPT` with compound `ORDER BY` / `LIMIT` / `OFFSET`.
- [x] **`JOIN ... USING (col)`** — desugared to an equi-join with coalesced output column.
- [ ] **CLI REPL & CSV** — `sqlopt repl` with `.tables`, `.schema`, `.read`, `.import`, `.mode csv`, `.quit`; non-interactive `--csv` output.
- [x] **Conformance expansion** — add CTE / set-op / `USING` / CSV cases to `scripts/sqlite_conformance.py` (target ≥ 60 differential queries).
- [x] **`O8_CompiledPipeline`** — flat `#valtype` compiled pipeline (`CPred` / `CStep`) with O7 fallback, exposed in the CLI, `EXPLAIN` and the WasmGC browser bridge.
- [x] **Docs** — Chinese README (`README.zh-CN.md`) and a step-by-step quickstart tutorial.
- [ ] **Release** — publish `XinOrigin/sqlopt@0.14.0` to mooncakes.io, tag `v1.4.0`, update the browser workbench presets.

## `v1.5.0` — Query Power & Community (January 2027 quarterly review)

Goal: deepen SQL coverage and grow the MoonBit ecosystem footprint.

- [ ] **Outer join completeness** — `RIGHT JOIN` and `FULL OUTER JOIN` with ANSI 3VL semantics and SQLite conformance.
- [ ] **Views & DML** — `CREATE VIEW`, `INSERT ... SELECT`.
- [ ] **Optimizer rules** — `IN`-list hash set, `LIKE 'prefix%'` range rewrite, `IS NULL` index probe, Top-K heap for `ORDER BY ... LIMIT`.
- [ ] **Window functions (stretch)** — `ROW_NUMBER`, `RANK`, `SUM/AVG/COUNT OVER (PARTITION BY ... ORDER BY ...)`.
- [ ] **Formal verification** — `moon prove` theorems for the new rewrite rules and set-operation invariants.
- [ ] **Community** — contribute the `sqlopt` agent skill to `moonbitlang/skills`, publish a technical walkthrough, and curate `good first issue` items.

## Guiding Principles

1. **Bit-exact equivalence** — every optimization tier must produce the same result as `O0_Baseline` and SQLite.
2. **Zero external dependencies** — pure MoonBit across `wasm`, `wasm-gc`, `js`, and `native`.
3. **Evidence over claims** — every feature ships with tests, conformance cases, and reproducible benchmarks.
4. **Small, reviewable commits** — one feature per PR, linked to an issue.
