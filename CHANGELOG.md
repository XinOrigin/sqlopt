# Changelog

All notable changes to `sqlopt` are documented in this file. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project adheres to [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Added

- `optimizer.optimize_all` plans O0–O8 with shared rewrites, vectorized input and a data-free HolisticProgram. Single-level planning remains available through `optimize_bound`.
- Workbench reports now include `reference_level`, `result_level` and a per-tier `comparison` of `reference`, `match`, `mismatch` or `skipped`. The preview uses O7 for both simple and compound queries. Compound plans show each branch and the final sort and limit settings.
- `DENSE_RANK() OVER (...)` assigns consecutive ranks to distinct sets of ordering keys within each partition. Downstream exhaustive matches on `sql.WindowFunc` must handle the new `DenseRank` variant. Window plans keep the existing O8 fallback.
- Aggregate windows now accept `ROWS` and `RANGE` with either `BETWEEN ... AND ...` or an implicit `CURRENT ROW` end. Numeric `RANGE` offsets require one ordering key. Ranking functions reject explicit frames. O8 retains its window fallback.
- SQLite cases A189–A200 bring the report to 212 queries. A separate 896-query matrix covers window boundaries. Two verified helpers clip row offsets and normalize reversed frames.

### Fixed

- The workbench and CLI now use one JSON encoder for query results and errors. Finite floating-point values retain their precision, including values such as `0.0000001` that previously appeared as zero in the workbench. Estimated costs and row counts keep their two-decimal display.
- Compound `EXPLAIN ANALYZE` executes the displayed branch plans without a second bind or optimization pass.
- The workbench now guards costly O0/O1 compound queries, reports `exact_match=false` for skipped tiers and compares O8 against O7 when O0 is skipped. The reference keeps `exact_match=true` for compatibility and is excluded from the comparison count.
- Replacing an analyzed table through `Catalog::register_table` with the same number of rows could drop filters or return rows out of order. Scan planning now checks the replacement's cached column order and uses its own values for range comparisons.

### API migration

- Direct constructors of `sql.Expr::Window` need `frame=None` to retain the default. Add `frame: None` to `plan.WindowSpec` and `plan.PWindowSpec` literals. Match `frame~` or use `..` in window patterns. SQL callers can omit the frame as before.

## [0.15.0] — 2026-12-24

### Note

- Round 10 release. The registry does not accept major versions greater than `0` before MoonBit 1.0 GA, so the `v1.5.0` content is published as `0.15.0`; the GitHub release is `v1.5.0`.

### Added

- **SQL surface (Round 10)**:
  - `RIGHT [OUTER] JOIN` and `FULL [OUTER] JOIN` with ANSI 3VL semantics, `USING` coalescing, empty-table boundaries, and bit-exact `O0..O8` equivalence.
  - `NATURAL [INNER | LEFT [OUTER] | RIGHT [OUTER] | FULL [OUTER]] JOIN` with common-column coalescing and `USING` convergence; `NATURAL JOIN ... USING` is rejected.
  - `CREATE VIEW name [(col, ...)] AS SELECT ...` with nested views, live re-evaluation, column-list validation, circular/duplicate/name-conflict errors, and view expansion limits (depth 64 / 2,000 expansions).
  - `INSERT INTO table [(col, ...)] SELECT ...` with column lists, NULL defaults, self-insert snapshot materialization, aggregate/GROUP BY/UNION ALL sources, 0-row no-op, atomicity on constraint violations, and view-target rejection.
  - Window functions: `ROW_NUMBER()`, `RANK()`, `SUM`/`AVG`/`COUNT`/`COUNT(*) OVER (PARTITION BY ... ORDER BY ...)`; default `RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW` frame (peers included); `ASC NULLS LAST` / `DESC NULLS FIRST` ordering; placement restrictions (SELECT/ORDER BY only; rejected in WHERE/JOIN ON/GROUP BY/HAVING; no GROUP BY/aggregates/nested/DISTINCT windows).
  - `WITH name(c1, ...) AS (...)` column aliases, `UNION DISTINCT` alias, and `WITH RECURSIVE` (linear `UNION`/`UNION ALL`, dedup termination, multi-column state; iteration limit 1,000 and row limit 100,000; non-recursive self-reference rejected).
- **Optimizer & execution rules (Round 10)**:
  - IN-list hash set: integer literal lists with ≥ 8 items use an open-addressing hash set; string lists use a sorted `StrCol` dictionary bitset; float/small-int lists use sorted binary search; ANSI 3VL/NULL/NaN preserved; wired into O5/O6 `InSet` and O7/O8 `BPInSet`.
  - `LIKE 'prefix%'` range rewrite: pure literal prefixes on `TStr` rewrite to `col >= 'prefix' AND col < succ(prefix)`; 3VL/NULL-preserving, `NOT LIKE` unchanged, non-prefix patterns fall back, Unicode max code-unit handling.
  - `IS NULL` / `IS NOT NULL` valid-bitmap index probe with 64-row ZoneMap/synopsis pruning (O5/O6 latemat, O7/O8 holistic).
  - Bounded Top-K heap for `ORDER BY ... LIMIT` with overflow-safe capacity `min(ng, offset + limit)`, stable tie-breakers, and O5/O6/O7/O8 integration.
- **Verification**:
  - 17 new `moon prove` theorems (44 total, 92/92 goals, 0 timeouts; `prelude_proof_machine_int`: 116/125 proved, 9 nonlinear goals timeout).
  - 72 new SQLite differential conformance cases (`A97–A168`; 180/180 total: 12 TPC-H + 168 adversarial, O0/O7/O8).
  - 10 new generalized anti-overfit queries (`G21–G30`; 30 total, SF=50 O7 work 694,353 / logical 810,471, 14/30 HolisticProgram coverage; O8 per-query parity gate).

### Changed

- `O8_CompiledPipeline` remains the 9th tier; O8 falls back to O7 for unsupported steps (e.g., `BPInSet`, window/outer-join shapes) while preserving deterministic `work`/`logical_work` parity.
- WasmGC bundle: **596,650 B** raw (`582.7 KiB`) / **209,928 B** gzip (`205.0 KiB`), 5 exports, 12 presets, 9 tiers, and 19 feature queries verified in Node 22 smoke (including view/INSERT SELECT; `WITH RECURSIVE` is covered by the 4-target test suite).
- `moon.mod` version `0.15.0` and Round 10 description; docs updated across README EN/ZH, DESIGN, SKILL, quickstart, ROADMAP, PROPOSAL, and `web/index.html` (version + 10 Round 10 feature presets).

### Fixed

- Negative `OFFSET`/`LIMIT` are clamped to 0 (`A165`/`A166`).
- Duplicate column names are preserved in `SELECT *` joins; `ORDER BY` aliases resolve to the leftmost column; JSON columns keep duplicates (`A167`).
- CLI JSON escaping aligned with RFC 8259 (quotes, backslash, newline, tab, CR, control characters, UTF-8/emoji; `A168`).
- `UNION ALL` uses linear preallocation/merge instead of quadratic concatenation (`set_op_union_all_len` / `set_op_merge_remaining`).
- `EXPLAIN ANALYZE` executes set operations exactly once (stats match direct execution; no double side effects).
- Composite `ORDER BY` + `SELECT *` + `GROUP BY` binding/ordering fixed.
- Window/outer-join/NATURAL/USING edge cases: NULL partitions, peer frames, empty tables, duplicate keys, and `NULL = NULL` non-matches verified against SQLite.

### Verification

- `moon fmt --check`; `moon check --deny-warn --target all`; `moon test --deny-warn --target all` → **248/248** tests × 4 backends = **992/992** executions.
- `moon prove --deny-warn verified` → **92/92** goals across **44** live-wired theorems, 0 timeouts; `prelude_proof_machine_int` → 116/125 proved, 9 nonlinear goals timeout.
- `python3 scripts/sqlite_conformance.py --levels O0,O7,O8` → **180/180** (12 TPC-H + 168 adversarial, SQLite 3.45.1, max float drift `3.63e-16`).
- `python3 scripts/genbench_gate.py` → **PASS** (`G01–G30`, `O7 === O0`, `O8 === O7` work/logical/rows, per-query O8 parity).
- `moon bench --target native --release` / `--target wasm-gc --release` → 25/25 each; O0→O7 **2,912.5×** native / **3,890.0×** wasm-gc; O0→O8 **2,907.5×** / **3,900.2×**; `scale=2` O7 work **101** / logical **4,576** / exec **40.7 µs**, O8 work **101** / logical **4,576** / exec **37.7 µs**.
- WasmGC Node 22 smoke → PASS (5 exports, 12 presets, 9 tiers, 19 feature queries, view/INSERT SELECT).

### Docs

- README EN/ZH, DESIGN, SKILL, quickstart, ROADMAP, PROPOSAL, `web/index.html` updated; `CONFORMANCE.md` regenerated (180/180); `BENCHMARK.md` and `docs/genbench_baseline.md` updated with Round 10 measurements; `docs/audits/round_10_backend_audit.md` and `docs/audits/round_10_o8_bench.md` added.

### CI

- 4-target matrix (`wasm`, `wasm-gc`, `js`, `native`) on Ubuntu/macOS/Windows, `moon prove`, SQLite conformance (`--levels O0,O7,O8`), genbench `G01–G30` gate, and Node 22 WasmGC smoke test (R10-W4-02).

### Packaging

- `moon package --list` → 132 files; no `_build/`, `.github/`, `.githooks/`, or `AGENTS.md`; README-linked docs/scripts/web files retained.
- `moon publish --dry-run` passed for `0.15.0`; `web/sqlopt_engine.wasm` rebuilt (596,650 B raw / 209,928 B gzip).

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

[Unreleased]: https://github.com/XinOrigin/sqlopt/compare/v1.5.0...HEAD
[0.15.0]: https://mooncakes.io/docs/XinOrigin/sqlopt
[1.5.0]: https://github.com/XinOrigin/sqlopt/releases/tag/v1.5.0
[0.14.0]: https://mooncakes.io/docs/XinOrigin/sqlopt
[1.4.0]: https://github.com/XinOrigin/sqlopt/releases/tag/v1.4.0
[0.13.0]: https://mooncakes.io/docs/XinOrigin/sqlopt
[1.3.0]: https://github.com/XinOrigin/sqlopt/releases/tag/v1.3.0
