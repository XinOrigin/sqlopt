# Round 9 C9 — Generalized Anti-Overfit Workload & `O7_HolisticFusion` Baseline

## 1. Purpose

The canonical 12-query TPC-H suite (`Q01`–`Q12`) is the optimization target for
Rounds 0–8. To prevent Round 9 from overfitting those 12 shapes, this workload
adds a second, independent 20-query suite (`G01`–`G20`) over the same
deterministic 7-table catalog (`build_tpch_catalog`, `SF=20`/`SF=50`).

The suite deliberately covers shapes that are absent or only lightly exercised
in `Q01`–`Q12`: `SELECT DISTINCT`, `LIMIT`/`OFFSET`, multi-key `GROUP BY`,
4-table snowflakes in both orientations, `LEFT JOIN` chains and `IS NULL`
anti-patterns, correlated `EXISTS`/`NOT EXISTS`, `IN`/`NOT IN` subqueries,
lexical string filters (`LIKE`, `<`, `>=`, `<>`, `IN` list, `IS NULL`),
compound `HAVING`, derived tables, comma joins, multi-branch `CASE WHEN`,
`COUNT(DISTINCT)`/`SUM(DISTINCT)`, scalar aggregation, and bounded Top-K.

## 2. Files Added / Changed

- `bench_suite/gen_workload.mbt` — `generic_queries()` (`G01`–`G20`) and
  `evaluate_generic_suite(...)`.
- `bench_suite/tpch_workload.mbt` — factored `evaluate_queries(...)` out of
  `evaluate_suite(...)`; canonical 12 queries and behavior unchanged.
- `sqlopt_genbench_test.mbt` — `O7 === O0_Baseline` equivalence test at
  `scale=1`, plus `moon bench` baselines for `O7` exec (`scale=20`, `scale=50`)
  and `O7` planner (`scale=50`).
- `cmd/main/main.mbt` — additive CLI modes:
  - `--genbench <scale> [level]` prints the per-query work/logical/exec/plan
    table, HolisticProgram coverage, and a `GENBENCH_JSON:` line.
  - `--genbench-check <scale>` verifies `O7 === O0_Baseline` on all 20 queries
    and prints `GENBENCH_EQ:PASS|FAIL`.
- `scripts/genbench_gate.py` — automated anti-overfit gate against
  `bench_suite/genbench_baseline.json`.
- `bench_suite/genbench_baseline.json` — checked-in `O7` baseline at `SF=50`
  (min wall-clock over 10 runs; deterministic work/logical work).

## 3. Workload Coverage (`G01`–`G20`)

| Query | Shape | Primary Coverage |
| :--- | :--- | :--- |
| G01 | `SELECT DISTINCT` + multi-key `ORDER BY` + `LIMIT/OFFSET` | DISTINCT, paging |
| G02 | 2-key `GROUP BY` + `HAVING AND` + `SUM` | multi-key grouping, HAVING |
| G03 | 4-table snowflake (`region-nation-customer-orders`) + `IN` list | 4-table snowflake |
| G04 | `LEFT JOIN` with `ON <>` + `COUNT(col)` + `COALESCE` | outer join, 3VL |
| G05 | Two-level `LEFT JOIN` chain + nullable aggregates | chained outer joins |
| G06 | Correlated `EXISTS` + string equality + `HAVING` | EXISTS, string filter |
| G07 | Correlated `NOT EXISTS` + `LIKE` prefix + Top-K `OFFSET` | NOT EXISTS, LIKE |
| G08 | Uncorrelated `IN` subquery + `AVG` | IN decorrelation |
| G09 | `NOT IN` subquery + `MIN`/`MAX` lexical strings | anti-join, string agg |
| G10 | String `OR` / `IS NULL` / lexical range filter | string 3VL |
| G11 | Nullable group key + `HAVING OR` / `IS NOT NULL` | nullable grouping |
| G12 | Derived table in `FROM` + `GROUP BY` + `HAVING` | derived table |
| G13 | Comma cross-join + multi-branch `CASE WHEN` | comma join rewrite |
| G14 | Ungrouped scalar agg + `COUNT(DISTINCT)` + string `MIN`/`MAX` | DISTINCT aggregates |
| G15 | Join + `GROUP BY` + Top-K `OFFSET` + tie-breaker | bounded Top-K |
| G16 | `DISTINCT` over join + string range + `LIMIT/OFFSET` | DISTINCT join |
| G17 | `LEFT JOIN` + `WHERE IS NULL` anti-pattern | outer-join promotion |
| G18 | Correlated `EXISTS` with `OR` + `LIKE` + Top-K | EXISTS with OR |
| G19 | 4-table snowflake (`lineitem-supplier-nation-region`) + `HAVING` | 4-table snowflake |
| G20 | `LEFT JOIN BETWEEN ON` + `IN` list + `CASE` + `HAVING` + `OFFSET` | mixed outer join |

## 4. `O7_HolisticFusion` Baseline

### 4.1 Deterministic Work (`--genbench`, native `--release`)

| Scale | Total Work | Logical Work | HolisticProgram Coverage |
| ---: | ---: | ---: | :---: |
| `SF=2` | `8,016` | `26,729` | 12/20 |
| `SF=20` | `81,644` | `208,884` | 12/20 |
| `SF=50` | **`204,356`** | **`507,461`** | **12/20** |

`O0_Baseline` at `SF=2`: Work `4,429,581`, Logical Work `2,063,686`
(`O7` is `-99.82%` work / `-98.71%` logical work vs `O0` on the generalized
suite).

### 4.2 Per-Query `SF=50` Baseline (`O7_HolisticFusion`)

| Query | Rows Out | Work | Logical | Exec (µs) | Plan (µs) | Holistic |
| :--- | ---: | ---: | ---: | ---: | ---: | :---: |
| G01 | 12 | 49,441 | 39,024 | 855.8 | 3.2 | no |
| G02 | 15 | 330 | 20,909 | 396.9 | 3.7 | yes |
| G03 | 10 | 10,383 | 46,445 | 898.8 | 10.0 | yes |
| G04 | 5 | 443 | 36,060 | 230.2 | 7.8 | yes |
| G05 | 25 | 100 | 6,482 | 131.3 | 13.3 | yes |
| G06 | 3 | 64 | 4,426 | 43.7 | 8.2 | yes |
| G07 | 10 | 4,342 | 21,626 | 323.3 | 3.5 | no |
| G08 | 4 | 57 | 3,337 | 6.4 | 6.2 | yes |
| G09 | 5 | 118 | 10,372 | 110.7 | 6.0 | yes |
| G10 | 2 | 12,214 | 13,600 | 879.4 | 3.2 | yes |
| G11 | 10 | 129 | 8,020 | 142.1 | 2.3 | yes |
| G12 | 5 | 379 | 27,842 | 130.4 | 7.7 | no |
| G13 | 5 | 3,076 | 5,246 | 65.4 | 6.1 | no |
| G14 | 1 | 83,617 | 30,000 | 43,814.7 | 1.8 | no |
| G15 | 15 | 500 | 31,911 | 332.1 | 7.9 | yes |
| G16 | 20 | 17,773 | 13,339 | 373.6 | 4.4 | no |
| G17 | 5 | 10,189 | 31,929 | 623.8 | 7.4 | no |
| G18 | 12 | 6,401 | 60,649 | 590.4 | 5.5 | no |
| G19 | 16 | 658 | 85,835 | 932.2 | 11.4 | yes |
| G20 | 10 | 4,142 | 10,409 | 366.1 | 10.6 | yes |
| **Sum** | **193** | **204,356** | **507,461** | **51,566.6** | **136.6** | **12/20** |

Exec/plan columns are min wall-clock over 10 runs (`scripts/genbench_gate.py
--runs 10 --update-baseline`); work/logical work are deterministic.

### 4.3 `moon bench --target native --release` (`mean ± σ`)

| Benchmark | Quiet run | Final run (shared-machine load) |
| :--- | ---: | ---: |
| Generic 20-query exec (`scale=20`) | `12.93 ms ± 1.12 ms` | `29.73 ms ± 2.64 ms` |
| Generic 20-query exec (`scale=50`) | `63.48 ms ± 6.26 ms` | `132.21 ms ± 9.20 ms` |
| Generic 20-query planner (`scale=50`) | `105.81 µs ± 3.69 µs` | `314.00 µs ± 49.18 µs` |
| Canonical 12-query O7 exec (`scale=1`) | `28.25 µs ± 1.68 µs` | `43.13 µs ± 6.29 µs` |
| Canonical 12-query O7 planner | `165.79 µs ± 24.42 µs` | `430.81 µs ± 82.66 µs` |
| Canonical 12-query O7 exec (`scale=20`) | `531.68 µs ± 251.55 µs` | `697.84 µs ± 110.41 µs` |
| Canonical 12-query O7 exec (`scale=50`) | `1.11 ms ± 397.13 µs` | `1.31 ms ± 179.61 µs` |
| Canonical 12-query E2E O7 (`scale=1`) | `282.41 µs ± 28.08 µs` | `457.45 µs ± 20.77 µs` |

Wall-clock numbers on this shared device vary substantially with concurrent
load; the deterministic work/logical-work totals are the reliable gate.

## 5. Findings / Round 9 Opportunities

1. **`G14` (`COUNT(DISTINCT)` / `SUM(DISTINCT)`) dominates the suite**:
   `83,617` work (`40.9%` of total) and `43.8–66 ms` at `SF=50` — `~85%` of
   total exec time. It falls back out of `HolisticProgram` and uses linear
   `seen_distinct` scans in the distinct-aggregate path. This is the single
   largest generalized-workload bottleneck.
2. **Only 12/20 queries compile to `HolisticProgram`**. The 8 fallbacks are
   `G01`/`G16` (`SELECT DISTINCT`), `G07` (`NOT EXISTS` + `LIKE` + Top-K),
   `G12` (derived table), `G13` (comma join + multi-branch `CASE`), `G14`
   (`COUNT/SUM(DISTINCT)`), `G17` (`LEFT JOIN` + `IS NULL`), and `G18`
   (`EXISTS` with `OR` + `LIKE`). Extending the holistic IR to these shapes is
   the main generalization opportunity.
3. **String/3VL-heavy shapes are disproportionately expensive**: `G01`
   (`49,441` work), `G16` (`17,773`), `G10` (`12,214`), `G17` (`10,189`),
   `G18` (`6,401`), and `G07` (`4,342`) account for most non-`G14` work.
4. **4-table snowflakes are healthy**: `G03` (`10,383` work / `0.9 ms`) and
   `G19` (`658` work / `0.9 ms`) show the existing snowflake reorder and
   `UnclusteredCSR` paths generalize beyond the canonical 5/6-table queries.

## 6. Using This as the Round 9 Anti-Overfit Gate

```bash
# 1. Build native release binary
moon build cmd/main --target native --release

# 2. Hard gate: O7/O8 === O0_Baseline on all 20 generalized queries (scale=2)
python3 scripts/genbench_gate.py

# 3. Unit/CI gate: same equivalence check in moon test (all 4 targets)
moon test --deny-warn --target all -f "*generic 20-query suite:*"

# 4. Wall-clock tracking alongside the canonical 12-query suite
moon bench --target native --release
```

`scripts/genbench_gate.py` fails if:
- `--genbench-check 2` does not print `GENBENCH_EQ:PASS`;
- total work regresses `> 5%` or total logical work regresses `> 5%`;
- any single query's work regresses `> 25%` and by `> 50` work units;
- min-of-5 total exec or planner time regresses `> 50%` (noise tolerance).

The checked-in baseline is `bench_suite/genbench_baseline.json`. Only refresh
it with `python3 scripts/genbench_gate.py --runs 10 --update-baseline` after an
intentional, reviewed re-baseline.

## 7. Verification

- `moon check --deny-warn --target all`: PASS (`0` warnings, `0` errors)
- `moon test --deny-warn --target all`: **73/73 × 4 targets = 292/292 PASS**
  (including the new `generic 20-query suite: O7_HolisticFusion === O0_Baseline`)
- `python3 scripts/sqlite_conformance.py`: **108/108 PASS** vs SQLite 3.53.1
- Independent 3-way check of all 20 generalized queries at `scale=2`:
  **20/20 PASS** (`SQLite === O0_Baseline === O7_HolisticFusion`, max float
  drift `1.58e-16`)
- `python3 scripts/genbench_gate.py`: **PASS**
