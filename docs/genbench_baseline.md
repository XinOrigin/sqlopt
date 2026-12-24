# Round 9 C9 / Round 10 W3-04 — Generalized Anti-Overfit Workload & `O7_HolisticFusion` Baseline

## 1. Purpose

The canonical 12-query TPC-H suite (`Q01`–`Q12`) is the optimization target for
Rounds 0–8. To prevent Round 9+ from overfitting those 12 shapes, this workload
adds a second, independent 30-query suite (`G01`–`G30`) over the same
deterministic 7-table catalog (`build_tpch_catalog`, `SF=20`/`SF=50`).

The suite deliberately covers shapes that are absent or only lightly exercised
in `Q01`–`Q12`: `SELECT DISTINCT`, `LIMIT`/`OFFSET`, multi-key `GROUP BY`,
4-table snowflakes in both orientations, `LEFT JOIN` chains and `IS NULL`
anti-patterns, correlated `EXISTS`/`NOT EXISTS`, `IN`/`NOT IN` subqueries,
lexical string filters (`LIKE`, `<`, `>=`, `<>`, `IN` list, `IS NULL`),
compound `HAVING`, derived tables, comma joins, multi-branch `CASE WHEN`,
`COUNT(DISTINCT)`/`SUM(DISTINCT)`, scalar aggregation, and bounded Top-K.
Round 10 adds `G21`–`G30`: `RIGHT JOIN`, `FULL OUTER JOIN`, window functions
(`ROW_NUMBER`/`RANK`/`SUM`/`AVG`/`COUNT OVER`), large `IN` lists, `LIKE`
prefix range rewrites, `IS NULL` probes, Top-K heaps with `OFFSET`, CTE column
aliases, `NATURAL JOIN`, and `UNION DISTINCT`.

## 2. Files Added / Changed

- `bench_suite/gen_workload.mbt` — `generic_queries()` (`G01`–`G30`) and
  `evaluate_generic_suite(...)`.
- `bench_suite/tpch_workload.mbt` — factored `evaluate_queries(...)` out of
  `evaluate_suite(...)`; canonical 12 queries and behavior unchanged.
- `plan/binder.mbt` — top-level `bind_select` dispatches compound `SELECT`
  (`UNION`/`INTERSECT`/`EXCEPT`) to the existing `LSetOp` binding path so
  `G30` runs through `parse_select_sql` + `bind_select` + `optimize_bound` +
  `execute_physical`; derived-table/view compound queries still raise the
  top-level-only error.
- `sqlopt_genbench_test.mbt` — `O7 === O0_Baseline` and
  `O8 === O0_Baseline` equivalence tests at `scale=1` (including per-query
  `O8` `work`/`logical_work`/`rows` parity with `O7`), plus `moon bench`
  baselines for `O7` exec (`scale=20`, `scale=50`) and `O7` planner
  (`scale=50`).
- `cmd/main/main.mbt` — additive CLI modes:
  - `--genbench <scale> [level]` prints the per-query work/logical/exec/plan
    table, HolisticProgram coverage, and a `GENBENCH_JSON:` line.
  - `--genbench-check <scale>` verifies `O7 === O0_Baseline` and
    `O8 === O0_Baseline` on all 30 queries, prints `GENBENCH_EQ:PASS|FAIL`
    with `o7_work`/`o8_work`/`o7_logical`/`o8_logical` fields.
- `scripts/genbench_gate.py` — automated anti-overfit gate against
  `bench_suite/genbench_baseline.json`; validates `queries=30`, checks the
  `GENBENCH_EQ` O8 work/logical fields, and compares per-query O8
  `work`/`logical_work`/`rows` with O7.
- `bench_suite/genbench_baseline.json` — checked-in `O7` baseline at `SF=50`
  (min wall-clock over 10 runs; deterministic work/logical work).

## 3. Workload Coverage (`G01`–`G30`)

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
| G21 | `RIGHT JOIN` + `ON <>` filter + nullable aggregates | RIGHT JOIN, 3VL |
| G22 | `FULL OUTER JOIN` + `ON <>` filter + `COALESCE` + `CASE` | FULL OUTER JOIN, both-side NULLs |
| G23 | `ROW_NUMBER() OVER (PARTITION BY ... ORDER BY ...)` derived Top-N | window ranking |
| G24 | `RANK()` + cumulative `SUM() OVER` over derived aggregate | window aggregates, peers |
| G25 | `AVG`/`COUNT(*) OVER (PARTITION BY)` + Top-K `LIMIT` | whole-partition windows |
| G26 | 69-item `IN` list (duplicates, negatives, out-of-range) + `GROUP BY` | large IN-list hash set |
| G27 | `LIKE 'Part_1%'` + `p_retailprice >= 100.0` + Top-K | LIKE prefix range rewrite |
| G28 | `o_comment IS NULL` + grouped aggregation | IS NULL index probe |
| G29 | Join + multi-key `ORDER BY` + `LIMIT 20 OFFSET 5` | Top-K heap with OFFSET |
| G30 | CTE column aliases + `NATURAL JOIN` + `UNION DISTINCT` + `ORDER BY`/`LIMIT` | CTE aliases, NATURAL JOIN, set ops |

## 4. `O7_HolisticFusion` Baseline

### 4.1 Deterministic Work (`--genbench`, native `--release`)

| Scale | Total Work | Logical Work | HolisticProgram Coverage |
| ---: | ---: | ---: | :---: |
| `SF=2` | `28,498` | `39,406` | 14/30 |
| `SF=20` | `278,712` | `330,103` | 14/30 |
| `SF=50` | **`694,353`** | **`810,471`** | **14/30** |

`O0_Baseline` at `SF=2`: Work `4,948,107`, Logical Work `2,319,805`
(`O7` is `-99.42%` work / `-98.30%` logical work vs `O0` on the generalized
suite).

### 4.2 Per-Query `SF=50` Baseline (`O7_HolisticFusion`)

| Query | Rows Out | Work | Logical | Exec (µs) | Plan (µs) | Holistic |
| :--- | ---: | ---: | ---: | ---: | ---: | :---: |
| G01 | 12 | 54,055 | 43,638 | 1492.4 | 4.8 | no |
| G02 | 15 | 330 | 20,909 | 587.1 | 5.1 | yes |
| G03 | 10 | 10,383 | 46,445 | 1289.2 | 14.3 | yes |
| G04 | 5 | 443 | 36,060 | 331.2 | 9.5 | yes |
| G05 | 25 | 100 | 6,482 | 177.6 | 13.6 | yes |
| G06 | 3 | 64 | 4,426 | 45.3 | 9.3 | yes |
| G07 | 10 | 5,474 | 21,626 | 293.5 | 5.0 | no |
| G08 | 4 | 57 | 3,337 | 8.0 | 6.9 | yes |
| G09 | 5 | 118 | 10,372 | 67.9 | 7.2 | yes |
| G10 | 2 | 12,214 | 13,600 | 1163.2 | 4.9 | yes |
| G11 | 10 | 129 | 8,020 | 211.4 | 2.8 | yes |
| G12 | 5 | 379 | 27,842 | 170.4 | 10.5 | no |
| G13 | 5 | 3,076 | 5,246 | 89.3 | 8.5 | no |
| G14 | 1 | 83,617 | 30,000 | 65901.6 | 2.6 | no |
| G15 | 15 | 500 | 31,911 | 467.4 | 12.8 | yes |
| G16 | 20 | 18,065 | 13,631 | 572.1 | 5.7 | no |
| G17 | 5 | 10,189 | 31,929 | 806.4 | 7.9 | no |
| G18 | 12 | 6,401 | 60,649 | 758.3 | 5.3 | no |
| G19 | 16 | 658 | 85,835 | 1329.3 | 14.3 | yes |
| G20 | 10 | 4,142 | 10,409 | 526.4 | 11.2 | yes |
| G21 | 5 | 81,816 | 52,481 | 3525.1 | 8.7 | no |
| G22 | 26 | 115,707 | 52,198 | 5056.1 | 6.3 | no |
| G23 | 22728 | 118,730 | 65,646 | 11334.5 | 4.1 | no |
| G24 | 454 | 42,128 | 21,879 | 1448.3 | 6.0 | no |
| G25 | 25 | 15,912 | 7,925 | 1065.2 | 2.9 | no |
| G26 | 15 | 50 | 3,079 | 23.4 | 5.8 | yes |
| G27 | 15 | 3,131 | 4,019 | 278.7 | 2.2 | no |
| G28 | 1 | 221 | 4,000 | 22.6 | 3.1 | yes |
| G29 | 20 | 4,497 | 29,137 | 445.7 | 7.3 | no |
| G30 | 30 | 101,767 | 57,740 | 2762.5 | 8.4 | no |
| **Sum** | **23,509** | **694,353** | **810,471** | **102,250.4** | **216.9** | **14/30** |

Exec/plan columns are min wall-clock over 10 runs (`scripts/genbench_gate.py
--runs 10 --update-baseline`); work/logical work are deterministic.

### 4.3 `moon bench --target native --release` (`mean ± σ`)

| Benchmark | Round 10 run |
| :--- | ---: |
| Generic 30-query exec (`scale=20`) | `52.55 ms ± 5.28 ms` |
| Generic 30-query exec (`scale=50`) | `113.02 ms ± 4.96 ms` |
| Generic 30-query planner (`scale=50`) | `170.32 µs ± 1.50 µs` |
| Canonical 12-query O7 exec (`scale=1`) | `29.54 µs ± 2.15 µs` |
| Canonical 12-query O7 planner | `133.01 µs ± 459.10 ns` |
| Canonical 12-query O7 exec (`scale=20`) | `251.94 µs ± 8.90 µs` |
| Canonical 12-query O7 exec (`scale=50`) | `746.33 µs ± 11.49 µs` |
| Canonical 12-query E2E O7 (`scale=1`) | `306.91 µs ± 6.72 µs` |

Wall-clock numbers on this shared device vary substantially with concurrent
load; the deterministic work/logical-work totals are the reliable gate.

## 5. Findings / Round 10 Opportunities

1. **`G14` (`COUNT(DISTINCT)` / `SUM(DISTINCT)`) still dominates exec time**:
   `83,617` work (`12.0%` of total) and `65.9 ms` at `SF=50` — `~64%` of total
   exec time. It falls back out of `HolisticProgram` and uses linear
   `seen_distinct` scans in the distinct-aggregate path.
2. **Round 10 shapes add the largest work items**: `G23` (`118,730` work,
   `17.1%`), `G22` (`115,707`, `16.7%`), `G30` (`101,767`, `14.7%`), `G21`
   (`81,816`, `11.8%`), and `G24` (`42,128`, `6.1%`). These exercise window
   functions, FULL/RIGHT JOIN, and CTE + NATURAL JOIN + UNION DISTINCT; none
   compile to `HolisticProgram` yet.
3. **14/30 queries compile to `HolisticProgram`**. The 16 fallbacks are
   `G01`/`G16` (`SELECT DISTINCT`), `G07` (`NOT EXISTS` + `LIKE` + Top-K),
   `G12` (derived table), `G13` (comma join + multi-branch `CASE`), `G14`
   (`COUNT/SUM(DISTINCT)`), `G17` (`LEFT JOIN` + `IS NULL`), `G18`
   (`EXISTS` with `OR` + `LIKE`), `G21` (`RIGHT JOIN`), `G22` (`FULL OUTER
   JOIN`), `G23`/`G24`/`G25` (window functions), `G27` (`LIKE` range + Top-K),
   `G29` (Top-K + join), and `G30` (CTE aliases + `NATURAL JOIN` + `UNION
   DISTINCT`). Extending the holistic IR to these shapes is the main
   generalization opportunity.
4. **4-table snowflakes are healthy**: `G03` (`10,383` work / `1.3 ms`) and
   `G19` (`658` work / `1.3 ms`) show the existing snowflake reorder and
   `UnclusteredCSR` paths generalize beyond the canonical 5/6-table queries.

## 6. Using This as the Round 10 Anti-Overfit Gate

```bash
# 1. Build native release binary
moon build cmd/main --target native --release

# 2. Hard gate: O7/O8 === O0_Baseline on all 30 generalized queries (scale=2)
python3 scripts/genbench_gate.py

# 3. Unit/CI gate: same equivalence check in moon test (all 4 targets)
moon test --deny-warn --target all -f "*generic 30-query suite:*"

# 4. Wall-clock tracking alongside the canonical 12-query suite
moon bench --target native --release
```

`scripts/genbench_gate.py` fails if:
- `--genbench-check 2` does not print `GENBENCH_EQ:PASS` with `queries=30`;
- `GENBENCH_EQ` `o8_work != o7_work` or `o8_logical != o7_logical`;
- `--genbench 50 O8` differs from O7 in total or per-query `work`,
  `logical_work`, or `rows`;
- total work regresses `> 5%` or total logical work regresses `> 5%`;
- any single query's work regresses `> 25%` and by `> 50` work units;
- min-of-5 total exec or planner time regresses `> 50%` (noise tolerance).

The checked-in baseline is `bench_suite/genbench_baseline.json`. Only refresh
it with `python3 scripts/genbench_gate.py --runs 10 --update-baseline` after an
intentional, reviewed re-baseline.

## 7. Verification

- `moon check --deny-warn --target all`: PASS (`0` warnings, `0` errors)
- `moon test --deny-warn --target all`: PASS (including
  `generic 30-query suite: O7_HolisticFusion === O0_Baseline` and
  `generic 30-query suite: O8_CompiledPipeline === O0_Baseline`)
- `python3 scripts/genbench_gate.py`: **PASS** (G01–G30 equivalence + O7
  baseline + per-query O8 work/logical/rows parity)
