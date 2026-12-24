# Changelog

All notable changes to `sqlopt` are documented in this file. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project adheres to [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Added

- Non-recursive CTE (`WITH ... AS (...)`): single, chained, self-joined, nested and `EXPLAIN` support.
- Set operations: `UNION`, `UNION ALL`, `INTERSECT`, `EXCEPT` with compound `ORDER BY` / `LIMIT` / `OFFSET`.
- `JOIN ... USING (col, ...)` for `INNER` / `LEFT` / chained joins with coalesced output columns.
- 20-query generalized anti-overfit benchmark (`G01`–`G20`) and `scripts/genbench_gate.py` gate.
- Chinese README (`README.zh-CN.md`) and quickstart tutorial (`docs/quickstart-zh.md`).
- 5 new `moon prove` obligations (75 goals total) and 60 new SQLite differential conformance cases (108 total).

### Fixed

- `LIMIT INT32_MAX + OFFSET` overflow in limit/offset slicing.

### Planned for `v1.4.0`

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

[Unreleased]: https://github.com/XinOrigin/sqlopt/compare/v1.3.0...HEAD
[0.13.0]: https://mooncakes.io/docs/XinOrigin/sqlopt
[1.3.0]: https://github.com/XinOrigin/sqlopt/releases/tag/v1.3.0
