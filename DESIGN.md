# `sqlopt` — Architecture, Optimizer Algorithms & Engineering Retrospective (`v1.5.0`)

`sqlopt` is a zero-dependency, pure-MoonBit **Cost-Based SQL Query Optimizer (Cascades + `DPhyp`), Late-Materialized `ColIndex`/`ClusteredCSR` Engine & Whole-Stage Push Fusion Engine** designed to showcase MoonBit 1.0's algebraic data types, `#valtype` unboxed structs, `FixedArray` zero-boxing memory layout, multi-backend compilation (`wasm-gc`, `wasm`, `js`, `native`), and `moon prove` formal verification (`Why3` + `Z3`). Round 10 (`v1.5.0` / `0.15.0`) adds a 9th `O8_CompiledPipeline` tier, a broader SQL surface (`RIGHT`/`FULL OUTER`/`NATURAL` JOIN, `CREATE VIEW`, `INSERT ... SELECT`, window functions, `WITH` column aliases, `UNION DISTINCT`, `WITH RECURSIVE`), four new optimizer/execution rules (IN-list hash set, `LIKE 'prefix%'` range rewrite, `IS NULL` valid-bitmap probe, bounded Top-K heap), **44 live-wired `moon prove` theorems (`92/92` goals)**, **180/180 SQLite 3.45.1 conformance**, and the **30-query `G01–G30` genbench** suite.

---

## 1. End-to-End Query Compilation & Execution Pipeline

```mermaid
flowchart LR
  SQL["SQL Text"] --> Lex["sql/: Zero-Alloc Lexer & Pratt Parser"]
  Lex --> Bind["plan/: Binder & #valtype ColId/RelSet"]
  Bind --> R1["O1_Rewrite: 6-State NullAbs + Unnest + Pushdown"]
  R1 --> R3["O3_DPhypCBO: ColVec ANALYZE + Hypergraph DPhyp"]
  R3 --> R4["O4_Cascades: Top-Down Memo + OrderSpec + B&B"]
  R4 --> R5["O5_Vectorized: #valtype Arena + 64-bit SWAR"]
  R5 --> R6["O6_LateMat: SelBatch + ZoneMaps + ClusteredCSR + FAffineMul"]
  R6 --> R7["O7_HolisticFusion: Bitmask Opt + HolisticProgram IR + LProbePK/UCSR"]
  R7 --> R8["O8_CompiledPipeline: Flat CPred/CStep Pipeline (O7 fallback)"]
  R8 --> Exec["exec/: Fused Push Engine / LateMat / SWAR / Row Oracle"]
  Stats["stats/: Zero-Sort ColTable ANALYZE (MCV + 16-Bucket Histogram)"] -.-> R3
  Stats -.-> R4
  Prove["verified/: moon prove (92/92 Z3 Goals, 44 Theorems)"] -.-> R1
  Prove -.-> R3
  Prove -.-> R4
  Prove -.-> Exec
```

---

## 2. Core Optimizer & Execution Subsystems

### 2.1 `#valtype` Bitset Relational Algebra (`plan/`) & Streaming SQL Frontend (`sql/`)
- `sql/lexer.mbt` and `sql/parser.mbt` implement a zero-dependency streaming LL(1) scanner and Pratt expression parser with minimal temporary allocations.
- Round 10 extends the frontend with `RIGHT [OUTER] JOIN`, `FULL [OUTER] JOIN`, `NATURAL [INNER | LEFT | RIGHT | FULL] JOIN`, `CREATE VIEW name [(col, ...)] AS SELECT ...`, `INSERT INTO table [(col, ...)] SELECT ...`, window functions (`ROW_NUMBER`, `RANK`, `SUM`/`AVG`/`COUNT`/`COUNT(*) OVER (PARTITION BY ... ORDER BY ...)`), `WITH name(c1, ...) AS (...)` column aliases, `UNION DISTINCT`, and `WITH RECURSIVE` (linear `UNION`/`UNION ALL` with 1,000-iteration / 100,000-row limits).
- `ColId` (`#valtype struct ColId { id : Int32 }`) and `RelSet` (`#valtype struct RelSet { bits : UInt64 }`) represent column identities and up-to-64-table relation subsets without heap boxing.
- Every logical rewrite preserves globally unique `ColId`s (as in CockroachDB Optgen / DuckDB), avoiding fragile de Bruijn positional re-indexing during join reordering; slot offsets (`PSlot(idx)`) are resolved once during physical lowering.
- Views are stored as deferred `ViewDef` definitions in `Catalog` and expanded at bind time with live re-evaluation, circular-reference detection, column-list validation, and depth/expansion guards (`view_depth > 64`, `view_expansions > 2000`). `INSERT ... SELECT` materializes the source snapshot before mutating the target (self-insert safe) and applies rows atomically on constraint violations.

### 2.2 6-State `NullAbs` Null-Rejection Analysis & Subquery Unnesting (`optimizer/rewrite.mbt`)
- Correlated `EXISTS`, `NOT EXISTS`, uncorrelated `IN`, and provably `NOT NULL` (and `NaN`-safe for `TFloat`) `NOT IN` subqueries are unnested into relational `SemiJoin` and `AntiJoin` operators, guarded against grandparent `OuterCol` capture across multi-level nesting.
- A **6-state abstract interpreter** (`AlwaysNull`, `AlwaysTrue`, `AlwaysFalse`, `AlwaysUnknown`, `NeverTrue`, `MayVary`) evaluates predicates under `NULL`-padded right-table rows: `NeverTrue` explicitly represents `{False, Unknown}` so `NOT(NeverTrue)` soundly widens to `MayVary` (preventing unsound outer-join promotion on `WHERE NOT (r.b BETWEEN 1 AND 2)` or `WHERE NOT (r.b IS NOT NULL AND l.a = 2)`). All four lattice transfer functions (`null_abs_not`, `null_abs_and`, `null_abs_or`, `null_abs_is_falsy`) are mechanically Z3-proved against concrete ANSI 3VL.
- `rewrite_and_pushdown_fast` uses structural sharing (`physical_equal`), register-passed `UInt64` bitmask pruning (`max_cid < 63`), and zero-allocation transitive predicate short-circuiting.
- Round 10 extends outer-join promotion to `RIGHT JOIN` (right side preserved), `FULL OUTER JOIN` (both sides preserved; left/right/both-side null-rejecting predicates promote to `LEFT`/`RIGHT`/`INNER` conservatively), and `NATURAL JOIN`/`USING` coalesced keys, with `NULL = NULL` never matching and `ON` filters applied before `WHERE`.

### 2.3 Zero-Sorting Columnar `ANALYZE`, Histograms & `DPhyp` (`stats/`, `optimizer/dphyp.mbt`)
- `StatsCatalog::analyze_table` computes exact row count, NDV, null count, Top-K Most-Common-Values (`mcv`), 16-bucket equi-depth quantile boundaries (`histogram`), and physical sort flags (`is_sorted_asc`) directly over unboxed `ColTable` columns — achieving $O(1)$ stats on `DenseIdentityPK`, $O(\text{span})$ on `MultiCSR`, counting sort on bounded `IntCol`/`StrCol`, and 256-slot IEEE-754 aggregation on quantized `FloatCol`.
- Selectivity estimation fuses `col >= lo AND col <= hi` intervals before bucket interpolation, wires `@verified.clamp_selectivity_bp` / `and_selectivity_bp` / `or_selectivity_bp`, and bounds join estimates with `@verified.containment_join_card` and `@verified.semi_join_card_bound`.
- Join enumeration implements Moerkotte & Neumann's **`DPhyp`** algorithm (`EmitCsg`, `EnumerateCsgRec`, `EmitCsgCmp`), enumerating **only connected subgraph-complement pairs** (including 3-way non-binary hyperedges `a.x + b.y = c.z`) and verified against an exhaustive Catalan bushy-tree oracle.

### 2.4 Columbia/Cascades Top-Down `Memo` & Physical Property Propagation (`optimizer/cascades.mbt`)
- Equivalence `MemoGroup`s cache per-property `(OrderSpec -> Solved(Winner) | FailedUpperBound)` entries following Shapiro et al.'s sound branch-and-bound memoization discipline, with pruning guards backed directly by universally-quantified `@verified.cascades_prune_is_sound` and `@verified.order_sort_prune_is_sound`.
- Physical `OrderSpec` demands flow top-down from `LLimit` (`limit_hint`) → `LSort` → `LAggregate` (`PStreamAggregate(max_groups)` vs `PHashAggregate`) → `LJoin` (zero-sort galloping `PMergeJoin` vs `PHashJoin`, with `left_covers_req` and `req_order.length() <= lkeys_col.length()` guards) → `LScan` ($O(\log N)$ binary-searched `ClusteredScanRange` with automatic stale-stats invalidation when `ts.row_count != tbl.row_count()`).

### 2.5 `#valtype` Flat-Array Arena & 64-Bit SWAR Columnar Engine (`optimizer/vectorized.mbt`, `exec/columnar.mbt`)
- **Planner Arena**: Replaces `Map[RelSet, Int32]` and heap-allocated subset lists with a direct-indexed `FixedArray[Int32]` arena (`1 << k` slots), two's-complement carry-rippling subset enumeration `sub = (sub - nb) & nb`, bit-parallel `adj_mask` neighborhoods, and an $O(1)$ `col_eq_root` Union-Find array.
- **64-Bit SWAR Execution**: `ColTable` stores unboxed `FixedArray[Int32]` / `FixedArray[Double]` columns, 64-row `FixedArray[UInt64]` validity bitmaps (`ctz` + `rem & (rem - 1)`), and **lexicographically sorted dictionary-encoded strings (`StrCol` with `data = []`)** across both `ensure_col_store()` and `rows_to_batch()`, enabling $O(1)$ integer `dict_id` ordering and range predicates.

### 2.6 Late Materialization, 64-Row ZoneMaps, `ColIndex` & `ClusteredCSR` (`types/columnar_store.mbt`, `exec/latemat.mbt`)
- Precomputes per-64-row-word `ColSynopsis` metadata (`IntZoneMap`, `FloatZoneMap`, `StrDictBloom`), per-column **`ColIndex`** (`DenseIdentityPK`, `UniqueDirect`, `MultiCSR`, `NoIndex`), and $O(1)$ `ClusteredCSR` run-offset directories (`offsets[0 .. max_key - min_key + 1]`) on ascending non-null integer columns (`span <= 65,536`, invalidated immediately on `insert_row`).
- Threads top-down `needed : FixedArray[Bool]?` liveness masks across joins (`dead_col_vec()` safe for pruned slots), builds collision-free direct-address `dir_map` / `dir_heads` lookup arrays, packs `Semi`/`Anti` keys into L1-resident 64-bit bitsets, and evaluates general algebraic bilinear **`FAffineMul`** (`col_a * (c0 + c1 * col_b)`) directly in aggregate accumulators.

### 2.7 Whole-Stage Push Fusion, `LProbePK` & Adaptive `UnclusteredCSR` (`plan/holistic_ir.mbt`, `optimizer/rewrite.mbt`, `optimizer/vectorized.mbt`, `exec/holistic.mbt`)
- **Data-Free `HolisticProgram` IR**: Compiles the winning physical tree once at plan time into pure, catalog-independent IR (`HLeafIR`, `HJoinNodeIR`, `HPredIR` incl. `PStrCmp`/`PInSet`, `HNumIR`, `HAggIR`, `HGroupIR`, `HSortIR`, `HProjIR`) with zero `Table`/`ColTable`/`ColVec`/`dict_id` snapshots; live stateless catalog binding occurs at execution time on every invocation (zero cross-call global mutable caches).
- **Zero-Boxing Bitmask Planner**: Structural-sharing `rewrite_and_pushdown_fast` (`optimizer/rewrite.mbt`) + `optimize_holistic` (`optimizer/vectorized.mbt`) cut 12-query planner latency to **`136.86 µs` (`native`, `-40.0%` vs `O5`, `-70.6%` vs `O4`)** and **`100.17 µs` (`wasm-gc`, `-40.6%` vs `O5`, `-71.6%` vs `O4`)**; `O8_CompiledPipeline` plans at `142.29 µs` (`native`) / `97.67 µs` (`wasm-gc`).
- **Linearized Push Pipeline**: Executes `HScan` → `LProbePK` ($O(1)$ `DenseIdentityPK` / `UniqueDirect` zero-build PK joins) / `LProbeCSR` / **Adaptive On-Demand `ColTable` FK `UnclusteredCSR`** (`LProbeUnclusteredCSR`, `LSemiAntiOffsets`, `LSemiAntiUnclusteredCSR`, built lazily per `(table, fk_col)` on `ColTable` and invalidated on `insert_row`, gated on `!preserve_order` for stream-agg order safety) / `LHashLookup` / `LSemiAntiBits` → `HolisticAggSink` (`GUniqueDirect1`/`GUniqueDirect2`, `GStrDictDirect`, `GHashInt2`, unboxed `HAVING`, and overflow-safe bounded Top-K via `@verified.topk_slice_bounds_safe`).
- **Honest Dual Telemetry (`ExecStats`)**: Tracks both 64-row SWAR batch/index work (`total_work()`, honestly counting batch hash probes) and uniform tuple-level work (`logical_work() >= total_work()`).

### 2.8 Formal Verification via `moon prove` (`verified/invariants.mbt`, `verified/specs.mbtp`)
In the published Round 10 baseline, **92 WhyML proof obligations across 44 live-wired theorem functions** are mechanically discharged by **Why3 1.6.0 + Z3 4.8.12** (`moon prove --deny-warn verified`) with **0 timeouts** under the default unbounded mathematical integers; under `prelude_proof_machine_int` (strict 32-bit signed overflow checking), 116/125 goals are proved and 9 nonlinear-arithmetic goals time out:
1. `clamp_selectivity_bp` — basis-point selectivity clamping (`0 <= res <= 10_000` + idempotence).
2. `and_selectivity_bp` — conjunctive `AND` monotonicity (`0 <= res <= min(s1, s2)`).
3. `or_selectivity_bp` — disjunctive `OR` inclusion-exclusion bounds (De Morgan duality).
4. `containment_join_card` — Selinger join cardinality non-negativity, Cartesian bound, and PK-FK `<= n_left` cap.
5. `semi_join_card_bound` — `SemiJoin` cardinality non-amplification (`0 <= res <= n_left`).
6. `cascades_prune_is_sound` — universally-quantified Cascades admissible lower-bound branch-and-bound pruning soundness.
7. `swar_valid_word_count` — 64-bit SWAR validity word count coverage (`words * 64 >= nrows` and `<= nrows + 63`).
8. `lower_bound_verified` — loop-invariant sorted-partition binary search over `FixedArray[Int32]` (`sorted_slice` & `lower_bound_post`).
9. `upper_bound_verified` — loop-invariant sorted-partition upper-bound binary search (`upper_bound_post`).
10. `zonemap_int_classify` — 6-op (`Eq, Ne, Lt, Le, Gt, Ge`) × 3-way (`-1` prune, `0` mixed, `+1` accept-all) 64-row `IntZoneMap` classifier soundness (`zonemap_classify_ok`).
11. `direct_hash_offset_safe` — full-`Int32` (incl. `INT32_MIN`) direct-address key offset bounds (`0 <= key - min_key <= max_key - min_key`).
12. `csr_run_slice_len` — `ClusteredCSR` run-offset slice bounds and length conservation (`off_lo + (off_hi - off_lo) == off_hi`).
13. `order_sort_prune_is_sound` — universally-quantified order-aware Cascades sort-enforced pruning soundness.
14–17. `null_abs_not`, `null_abs_and`, `null_abs_or`, `null_abs_is_falsy` — complete 6-state `NullAbs` abstract interpretation soundness against concrete ANSI 3VL (`null_abs_matches`).
18. `dense_pk_row_index_safe` — full-`Int32` `DenseIdentityPK` direct row-index bijection (`row = key - min_key`, `0 <= row < nrows`).
19. `pk_scan_window_contains` — clustered PK/CSR scan-window containment (`0 <= s0 <= row < e0 <= nrows`).
20–21. `sorted_dict_cmp_lt_threshold`, `sorted_dict_cmp_le_threshold` — order-isomorphic sorted `StrCol` dictionary `< / >=` and `<= / >` threshold equivalence (`dict_rank_order_ok`).
22. `topk_slice_bounds_safe` — overflow-safe bounded Top-K + `LIMIT`/`OFFSET` slice bounds (`0 <= s_lo <= s_hi <= ng`, eliminating `INT32_MAX` `OFFSET + LIMIT` wraparound).
23. `topk_heap_accept` — bounded Top-K heap candidate acceptance (`heap_len < cap` or `beats_worst`).
23b. `topk_heap_capacity` — overflow-safe bounded Top-K heap capacity `min(ng, offset + limit)`.
24. `csr_probe_run_len` — clustered CSR probe-window intersection run-length bounds.
25. `csr_scan_clamp_end` — clustered CSR range-scan endpoint clamp (`s > e` collapses to empty `[s, s)`).
26. `swar_word_bit_range` — 64-row SWAR predicate bitmap word bit-range decomposition (`[lo_bit, hi_bit) ⊆ [0, 64]`).
27. `hash_chain_step_terminates` — chained hash probe strict-progress termination.
28. `in_list_find_verified` — linear IN-list member find (first matching index or `-1`).
29. `in_list_hash_probe_slot` — IN-list hash set linear-probe slot `(h + step) % cap`.
30. `in_list_3vl_result` — IN / NOT IN ANSI 3VL result encoding (`0=False, 1=True, 2=Unknown`).
31. `like_prefix_successor` — LIKE prefix range upper-bound successor (`cp + 1`, Unicode max `0x10FFFF`).
32. `like_prefix_range_check` — LIKE prefix range `[lo, hi)` membership check.
33. `like_not_prefix_3vl` — NOT LIKE 3VL result encoding.
34. `is_null_probe_complement` — `IS NOT NULL` row count = `nrows - null_count`.
35. `is_null_probe_3vl` — `IS NULL` / `IS NOT NULL` always binary (never UNKNOWN).
37. `topk_heap_next_len` — Top-K heap accept/replace next length (bounded, non-shrinking).
38. `topk_heap_child_index` — binary heap child index `2 * parent + 1`.
39. `set_op_union_all_len` — `UNION ALL` result length `n_left + n_right` (bounded linear concatenation).
40. `set_op_merge_remaining` — ordered set-merge remaining count strictly decreases by 1.
41. `window_partition_len` — window partition length non-negative and in bounds.
42. `window_frame_end` — cumulative window frame right end (exclusive) `cur + 1`.
43. `window_rank_advance` — `RANK` peer-skip advance `rank + peers` strictly increases.
44. `window_row_number_next` — `ROW_NUMBER` within-partition increment `rn + 1 <= part_len`.

The development branch adds two executable contracts. The current toolchain reports 46 proved goals for the package.

45. `window_rows_boundary` clips a signed delta to the partition before adding it to the base.
46. `window_exclusive_end` maps reversed bounds to an empty half-open interval and guarantees `start <= end <= len`.

Round 10 adds 17 new theorems (23b, 28–35, 37–44), all machine_int-safe; the 9 machine_int timeouts are the pre-existing nonlinear arithmetic goals (`and_selectivity_bp`, `containment_join_card`, `semi_join_card_bound`, etc.).

### 2.9 Round 10 SQL Surface (`sql/`, `plan/binder.mbt`, `sqlopt.mbt`)
- **Outer & natural joins**: `RIGHT [OUTER] JOIN`, `FULL [OUTER] JOIN`, `NATURAL [INNER | LEFT [OUTER] | RIGHT [OUTER] | FULL [OUTER]] JOIN`, and `USING` coalescing. `NULL = NULL` never matches; `ON` filters apply before `WHERE`; `USING`/`NATURAL` merge common keys in left-table order; `NATURAL JOIN ... USING` is rejected; no-common-column `NATURAL JOIN` degenerates to a cross join.
- **Views**: `CREATE VIEW name [(col, ...)] AS SELECT ...` stores a deferred `ViewDef`; queries expand views live (nested views supported), validate column-list arity, reject duplicate/circular/table-name conflicts, and cap expansion (`view_depth > 64`, `view_expansions > 2000`). Views are read-only for DML.
- **`INSERT ... SELECT`**: `INSERT INTO table [(col, ...)] SELECT ...` supports column lists, NULL defaults, aggregate/GROUP BY/UNION ALL sources, 0-row no-op, self-insert snapshot materialization, and atomic rollback on constraint violations; target views are rejected.
- **Window functions**: `ROW_NUMBER()`, `RANK()`, `SUM`/`AVG`/`COUNT`/`COUNT(*) OVER (PARTITION BY ... ORDER BY ...)`. Default frame is `RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW` (peers included); NULL ordering follows `ASC NULLS LAST` / `DESC NULLS FIRST`; windows are allowed only in SELECT/ORDER BY (and derived-table SELECT), rejected in WHERE/JOIN ON/GROUP BY/HAVING, and cannot be nested, combined with GROUP BY/aggregates, or use DISTINCT.
- **CTEs & set ops**: `WITH name(c1, ...) AS (...)` column aliases; `UNION DISTINCT` as a standard alias for `UNION`; `WITH RECURSIVE` supports linear `UNION`/`UNION ALL` recursion, dedup termination, and multi-column state, with 1,000-iteration and 100,000-row limits; non-recursive self-reference is rejected.

#### Aggregate window frames in the development branch

`sql/window_frame.mbt` recognizes contextual frame keywords. `WindowFrame` holds typed `WindowBound[Int32]` row offsets or `WindowBound[Double]` range offsets. A single start bound implies a `CURRENT ROW` end. Category order is checked before binding. Within a category a reversed interval such as `1 PRECEDING AND 2 PRECEDING` can be empty. The binder rejects frames on ranking functions, including `DENSE_RANK`, and requires one ordering expression for offset `RANGE`. It normalizes the explicit default before deduplication. Every tier lowers the remaining frames through `optimizer/window.mbt`.

After stable sorting, `exec/window_frame.mbt` advances two cursors over each partition. `ROWS` advances per physical row. `RANGE` advances per peer group, using all ordering expressions to identify peers. The [SQLite frame rules](https://sqlite.org/windowfunctions.html#frame_boundaries) add the offset to the candidate for ascending `PRECEDING` and descending `FOLLOWING`. The other two cases add it to the current key. Keeping that arithmetic order matters for fractional keys (A198). Text and NULL keys use peer boundaries. With no ordering all rows are peers.

The executor evaluates each argument once, adds and removes it at most once and uses compensated summation for floating values. The scan takes linear time and linear auxiliary storage per partition after sorting. Empty frames yield zero for counts and NULL for sums and averages. Window plans still use the row executor at O8.

### 2.10 Round 10 Optimizer & Execution Rules (`optimizer/round10_like.mbt`, `exec/round10_*.mbt`)
- **IN-list hash set**: integer literal lists with ≥ 8 items build an open-addressing hash set (power-of-two capacity, linear probing via `@verified.in_list_hash_probe_slot`); string lists use a sorted `StrCol` dictionary bitset; float and small-int lists use sorted binary search; ANSI 3VL/NULL/NaN semantics are preserved. Wired into O5/O6 `FastColPred::InSet` and O7/O8 `HBoundPred::BPInSet` (O8 falls back to O7 for `BPInSet`).
- **`LIKE 'prefix%'` range rewrite**: `like_prefix_of_pattern` accepts only pure literal prefixes followed by `%` (no `_`, no leading `%`, no `ESCAPE`); `rewrite_like_prefix_plan` rewrites `col LIKE 'prefix%'` on known `TStr` columns to `col >= 'prefix' AND col < succ(prefix)` (rightmost code unit `< 0xFFFF` incremented; all-`0xFFFF` prefixes emit only the lower bound). `NOT LIKE` keeps its original 3VL evaluation; non-prefix patterns fall back.
- **`IS NULL` valid-bitmap probe**: `exec/round10_isnull.mbt` computes null-row masks directly from 64-bit validity words (`null_probe_word_rows`, `null_probe_synopsis`) with 64-row ZoneMap/synopsis pruning; `collect_null_rows` and `col_null_count` feed O5/O6 latemat and O7/O8 holistic paths; `IS NOT NULL` is the verified complement.
- **Bounded Top-K heap**: `exec/round10_topk.mbt` implements a bounded max-heap for `ORDER BY ... LIMIT` with overflow-safe capacity `min(ng, offset + limit)` (`topk_capacity_safe` / `@verified.topk_heap_capacity`), strict total-order `better` with stable input-index tie-breakers, and stable full-sort helpers; wired into latemat `PSort`/`PLimit(PSort)` and holistic `HSSingleSlot`/`HSTwoSlot`/`HSGeneral`.

### 2.11 `O8_CompiledPipeline` (`exec/holistic_o8.mbt`)
- The 9th tier compiles the winning holistic pipeline into a flat `#valtype` `CPred`/`CStep` program (`bind_cpred`, `build_cpreds`, `compile_csteps`) executed without per-row boxed-enum dispatch. Unsupported predicates/steps (e.g., `BPInSet`, window/outer-join shapes) fall back to the O7 interpreter path, preserving deterministic `work`/`logical_work` parity with O7 (`O8 === O7` on all 12 TPC-H and 30 genbench queries).

---

## 3. Deep-Audit & Bug-Discovery Retrospective (`Audit-0`..`Audit-10`)

| ID | Round | Subtle Bug / Bottleneck Caught During Deep Audit | Root Cause & Permanent Fix |
| :--- | :---: | :--- | :--- |
| `Audit-0-Bug-1` | 0 | `ORDER BY` sorted `'B'` before `'AA'` | MoonBit's `Compare` on `String` is shortlex (length-first); switched SQL string comparisons to `String::lexical_compare`. |
| `Audit-1-Bug-1` | 1 | `SELECT COUNT(*) FROM t WHERE ... HAVING 1 = 0` returned `1` row `[0]` instead of `0` rows | Guarded `LAggregate` filter pushdown with `!group_keys.is_empty()`. |
| `Audit-1-Bug-2` | 1 | 3-level nested correlated subquery could misbind grandparent `OuterCol` | Added `outer_refs_belong_to` check against immediate `outer_avail` before unnesting into `SemiJoin`/`AntiJoin`. |
| `Audit-2-Bug-1` | 2 | `PHashJoin` missed matches between `Int(5)` and `Float(5.0)` | Unified via `hash_canonical_double` (`-0.0 -> +0.0`) + `exact_key_equiv`. |
| `Audit-2-Bug-2` | 2 | `PMergeJoin` under `DESC` (`NULLS FIRST`) stalled on leading right `NULL`s | Pre-filtered right-side `NULL` join keys in an order-preserving pass. |
| `Audit-4-Bug-1` | 4 | `LAggregate` rebuilt the entire Cascades `Memo` twice (`[]` and `stream_req`) | Factored `build_cascades_memo_ctx` so both share one `Memo` (`-35.3%` plan time). |
| `Audit-5-Bug-1` | 5 | QuickCheck & `Q06` panicked at `gather_col_vec` on `LEFT JOIN` `-1` sentinel | Guarded `si >= 0` across all `gather_col_vec` fast paths. |
| `Audit-5-Proof-1` | 5 | Z3 timed out on non-linear symbolic division in `or_selectivity_bp` | Re-expressed via De Morgan duality reusing `and_selectivity_bp`. |
| `Audit-6-Perf-1..4` | 6 | Double-loop SWAR pack/unpack, eager dead-column gathers (`35 -> 9`), `Map([])` C-refcount allocs & duplicate-key fallback | Unrolled 1/2-pred loops, top-down `needed` masks, cold `Map([])`, insertion sort `<= 32`, and direct-address chaining. |
| `Audit-7-Correctness-1` | 7 | `HAMinStr`/`HAMaxStr` & `cmp_gid_slot` used shortlex `<`/`>`; missing `PStrNe` literal | Switched all string comparisons to `.lexical_compare(...)` and bound missing-literal `PStrNe` to `BPColIsNotNull` under ANSI 3VL. |
| `Audit-8-Correctness-1..6` | 8 | 5-state `NullAbs` unsound under `NOT`; `TFloat NaN` in `NOT IN`; `rows_to_batch` unsorted `StrCol`; `PProject` dead-slot OOB & `gather_sel_fixed_lazy` empty right-join OOB; `cmp_col_cells` `NaN` sort order; `LIMIT INT32_MAX` wraparound; `PStreamAggregate` + `UnclusteredCSR` order disruption; `PMergeJoin` `PSort` peel | Upgraded to Z3-proved 6-state `NullAbs`, `NaN`-safe `NOT IN` & `cmp_col_cells`, sorted `rows_to_batch` `StrCol`, `dead_col_vec()` + `slot_is_live` + empty-schema gather fix, `@verified.topk_slice_bounds_safe`, `!preserve_order` UCSR guard, and `PMergeJoin` `PSort` peel; verified **48/48** against SQLite 3.45.1 and **196/196** tests across 4 backends. |
| `Audit-8-Perf-1..5` | 8 | Fact-scan trap on unclustered FKs, planner rewrite allocations, `ANALYZE` boxing/sorting, WasmGC JS glue (`2.9 MB`), and `scale=20/50` dict/span caps | Added `ColIndex` (`LProbePK`), adaptive `UnclusteredCSR` (`scale=2` work `199 -> 101`, `-49.2%`), zero-sort columnar `ANALYZE`, structural-sharing bitmask rewriter (`native` planner `828 -> 513 µs`, `-38.0%`; `wasm-gc` `638 -> 380 µs`, `-40.3%`), streaming LL(1) SQL parser, and zero-glue `477 KB` (`175 KB` gz) WasmGC `js-string` bundle. |
| `Audit-10-Correctness-1..6` | 10 | `RIGHT`/`FULL`/`NATURAL` JOIN 3VL & `USING` coalescing; window peers/NULL ordering; recursive CTE termination/limits; view expansion/circularity; negative `OFFSET`/`LIMIT`; duplicate column names; CLI JSON escaping; `UNION ALL` quadratic merge; `EXPLAIN ANALYZE` double execution; composite `ORDER BY` + `SELECT *` + `GROUP BY` | Fixed in Wave 1–2; verified **180/180** SQLite 3.45.1 conformance, **248/248** tests × 4 backends = **992/992**, and **92/92** `moon prove` goals. |
| `Audit-10-Perf-1..4` | 10 | IN-list linear scan, `LIKE` prefix full scan, `IS NULL` full scan, Top-K full sort, O8 compiled-pipeline parity, and WasmGC bundle size | Added IN-list hash set/dict bitset, `LIKE 'prefix%'` range rewrite, `IS NULL` valid-bitmap probe, bounded Top-K heap, and the O8 flat `CPred`/`CStep` pipeline with O7 fallback; WasmGC **596,650 B** raw / **209,928 B** gzip; genbench `G01–G30` O7 `-99.42%` work / `-98.30%` logical vs `O0`. |
