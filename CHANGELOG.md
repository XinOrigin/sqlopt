# Changelog

All notable changes to `sqlopt` are documented in this file. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project adheres to [Semantic Versioning](https://semver.org/).

## [0.14.0] — 2026-12-24

### Note

- Round 9 release. The registry does not accept major versions greater than `0` before MoonBit 1.0 GA, so the `v1.4.0` content is published as `0.14.0`; the GitHub release is `v1.4.0`.

### Added

- Non-recursive CTE (`WITH ... AS (...)`): single, chained, self-joined, nested and `EXPLAIN` support.
- Set operations: `UNION`, `UNION ALL`, `INTERSECT`, `EXCEPT` with compound `ORDER BY` / `LIMIT` / `OFFSET`.
- `JOIN ... USING (col, ...)` for `INNER` / `LEFT` / chained joins with coalesced output columns.
- 20-query generalized anti-overfit benchmark (`G01`–`G20`) and `scripts/genbench_gate.py` gate.
- Chinese README (`README.zh-CN.md`) and quickstart tutorial (`docs/quickstart-zh.md`).
- 5 new `moon prove` obligations (75 goals total) and 60 new SQLite differential conformance cases (108 total).
- `O8_CompiledPipeline` tier: flat `#valtype` compiled pipeline (`CPred` / `CStep`) with O7 fallback, exposed in the CLI (`--genbench`, `--conformance`), `EXPLAIN` (`CompiledPipeline(tier=O8)`), and the WasmGC browser bridge (9 tiers).

### Fixed

- `LIMIT INT32_MAX + OFFSET` overflow in limit/offset slicing (optimizer `sub_limit` saturation + executor/late-materialization `max_groups > 0` guards).
- `O8_CompiledPipeline`: hoisted-CSR grouping now uses `csr.col_idx` instead of a default `0` base column (wrong aggregate results when grouping by column 0 of a table whose CSR is on another column); O8 falls back to O7 fast paths for `LSemiAnti*` steps and small driving scans (< 256 rows); `hash_probes` telemetry now matches O7; `EXPLAIN` labels tier 8 as `CompiledPipeline(tier=O8)`; bridge no longer aliases O8 to O7.
- `ORDER BY` above `LIMIT` no longer pushed below the limit in `LLimit` (`O4`–`O7` returned wrong rows for `WITH`/`derived table ORDER BY ... LIMIT` + outer `ORDER BY`).
- Parser recursion depth guard (256) and 256-term chain limit for `NOT`/`-`/parenthesized expressions and binary operator chains (prevents stack overflow on adversarial input).
- `WITH` is no longer rejected as an identifier in `SELECT with FROM t`-style queries.
- Single-table `ORDER BY <ordinal>` now resolves to the output column instead of a constant; out-of-range ordinals report `ORDER BY term out of range`.
- CTE binding expansion limits (`cte_depth > 64` / `cte_expansions > 2000` error) prevent exponential blow-up; nested CTE shadowing no longer reports a false circular reference; duplicate CTE names are rejected.
- `web_api` `inspect_query_json` now supports set operations (`UNION`/`INTERSECT`/`EXCEPT`) and was rebuilt into `web/sqlopt_engine.wasm`.
- Nested compound `SELECT` (inside CTE/derived table/`IN`/`EXISTS`) reports a clear `Compound SELECT ... is only supported at the top level` error.
- `scripts/genbench_gate.py`: wall-clock checks are advisory by default (`--time-tol 0`), baseline scale/level and query-id set are validated, and equivalence must cover all 20 queries.
- `scripts/sqlite_conformance.py`: float tolerance tightened from `1e-6` to `1e-9` (max observed drift `3.63e-16`).
- Docs: corrected `moon prove` counts (75/75 goals across 27 theorems; `prelude_proof_machine_int`: 99/108 proved, 9 nonlinear goals timeout), conformance (108/108), tests (73/73 × 4 targets), WasmGC size (492 KB / 176 KB gz), and regenerated `CONFORMANCE.md`.
- CI: added the `G01`–`G20` anti-overfit gate and WasmGC smoke assertions for CTE / `USING` / set operations / `LIMIT` overflow; Pages workflow now builds `web_api` to `web/sqlopt_engine.wasm` before deploying and triggers on engine source changes.
- Packaging: `.moonignore` now keeps docs/scripts/web files linked from `README.mbt.md` in the mooncakes package.

### Planned for `v1.5.0`

- Interactive CLI REPL with CSV import/export.

## [0.13.0] — 2026-12-23

### Note

- First mooncakes.io release. The registry does not accept major versions greater than `0` before MoonBit 1.0 GA, so the `v1.3.0` content is published as `0.13.0`; the GitHub release remains `v1.3.0`.

## [1.3.0] — 2026-12-23

### Added

- Eight-tier cost-based optimizer (`O0_Baseline` → `O7_HolisticFusion`): 6-state `NullAbs` rewrite and subquery unnesting, `DPhyp` hypergraph bushy join enumeration, Columbia/Cascades top-down `Memo` with `OrderSpec` propagation, `#valtype` flat-array arena, 64-bit SWAR columnar execution, `SelBatch` late materialization, 64-row ZoneMaps, `ColIndex` / `ClusteredCSR` / adaptive `UnclusteredCSR`, and data-free `HolisticProgram` whole-stage push fusion.
- Zero-sorting columnar `ANALYZE` with Top-K MCV and 16-bucket equi-depth histograms.
- `moon prove` (Why3 + Z3) formal invariants across 22 live-wired theorems (`70/70` goals).
- Independent SQLite differential conformance suite (`48/48` queries) and 150-seed QuickCheck differential fuzzer.
- Zero-glue WasmGC browser workbench (`web/index.html` + `web/sqlopt_engine.wasm`, `477 KB` / `175 KB` gzip).
- 4-target CI (`wasm`, `wasm-gc`, `js`, `native`) on Ubuntu, macOS, and Windows, plus formal verification, WasmGC smoke test, and SQLite conformance jobs.

[Unreleased]: https://github.com/XinOrigin/sqlopt/compare/v1.4.0...HEAD
[0.14.0]: https://mooncakes.io/docs/XinOrigin/sqlopt
[1.4.0]: https://github.com/XinOrigin/sqlopt/releases/tag/v1.4.0
[0.13.0]: https://mooncakes.io/docs/XinOrigin/sqlopt
[1.3.0]: https://github.com/XinOrigin/sqlopt/releases/tag/v1.3.0
