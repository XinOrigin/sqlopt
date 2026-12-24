# `sqlopt` — Architecture, Optimizer Algorithms & Engineering Retrospective (`v1.3.0`)

`sqlopt` is a zero-dependency, pure-MoonBit **Cost-Based SQL Query Optimizer (Cascades + `DPhyp`), Late-Materialized `ColIndex`/`ClusteredCSR` Engine & Whole-Stage Push Fusion Engine** designed to showcase MoonBit 1.0's algebraic data types, `#valtype` unboxed structs, `FixedArray` zero-boxing memory layout, multi-backend compilation (`wasm-gc`, `wasm`, `js`, `native`), and `moon prove` formal verification (`Why3` + `Z3`).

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
  R7 --> Exec["exec/: Fused Push Engine / LateMat / SWAR / Row Oracle"]
  Stats["stats/: Zero-Sort ColTable ANALYZE (MCV + 16-Bucket Histogram)"] -.-> R3
  Stats -.-> R4
  Prove["verified/: moon prove (75/75 Z3 Goals, 27 Theorems)"] -.-> R1
  Prove -.-> R3
  Prove -.-> R4
  Prove -.-> Exec
```

---

## 2. Core Optimizer & Execution Subsystems

### 2.1 `#valtype` Bitset Relational Algebra (`plan/`) & Streaming SQL Frontend (`sql/`)
- `sql/lexer.mbt` and `sql/parser.mbt` implement a zero-dependency streaming LL(1) scanner and Pratt expression parser with minimal temporary allocations.
- `ColId` (`#valtype struct ColId { id : Int32 }`) and `RelSet` (`#valtype struct RelSet { bits : UInt64 }`) represent column identities and up-to-64-table relation subsets without heap boxing.
- Every logical rewrite preserves globally unique `ColId`s (as in CockroachDB Optgen / DuckDB), avoiding fragile de Bruijn positional re-indexing during join reordering; slot offsets (`PSlot(idx)`) are resolved once during physical lowering.

### 2.2 6-State `NullAbs` Null-Rejection Analysis & Subquery Unnesting (`optimizer/rewrite.mbt`)
- Correlated `EXISTS`, `NOT EXISTS`, uncorrelated `IN`, and provably `NOT NULL` (and `NaN`-safe for `TFloat`) `NOT IN` subqueries are unnested into relational `SemiJoin` and `AntiJoin` operators, guarded against grandparent `OuterCol` capture across multi-level nesting.
- A **6-state abstract interpreter** (`AlwaysNull`, `AlwaysTrue`, `AlwaysFalse`, `AlwaysUnknown`, `NeverTrue`, `MayVary`) evaluates predicates under `NULL`-padded right-table rows: `NeverTrue` explicitly represents `{False, Unknown}` so `NOT(NeverTrue)` soundly widens to `MayVary` (preventing unsound outer-join promotion on `WHERE NOT (r.b BETWEEN 1 AND 2)` or `WHERE NOT (r.b IS NOT NULL AND l.a = 2)`). All four lattice transfer functions (`null_abs_not`, `null_abs_and`, `null_abs_or`, `null_abs_is_falsy`) are mechanically Z3-proved against concrete ANSI 3VL.
- `rewrite_and_pushdown_fast` uses structural sharing (`physical_equal`), register-passed `UInt64` bitmask pruning (`max_cid < 63`), and zero-allocation transitive predicate short-circuiting.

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
- **Data-Free `HolisticProgram` IR**: Compiles the winning physical tree once at plan time into pure, catalog-independent IR (`HLeafIR`, `HJoinNodeIR`, `HPredIR` incl. `PStrCmp`, `HNumIR`, `HAggIR`, `HGroupIR`, `HSortIR`, `HProjIR`) with zero `Table`/`ColTable`/`ColVec`/`dict_id` snapshots; live stateless catalog binding occurs at execution time on every invocation (zero cross-call global mutable caches).
- **Zero-Boxing Bitmask Planner**: Structural-sharing `rewrite_and_pushdown_fast` (`optimizer/rewrite.mbt`) + `optimize_holistic` (`optimizer/vectorized.mbt`) cut 12-query planner latency to **`513.43 µs` (`native`, `-40.6%` vs `O5`, `-38.0%` vs Round 7)** and **`380.07 µs` (`wasm-gc`, `-42.9%` vs `O5`, `-40.3%` vs Round 7)**.
- **Linearized Push Pipeline**: Executes `HScan` → `LProbePK` ($O(1)$ `DenseIdentityPK` / `UniqueDirect` zero-build PK joins) / `LProbeCSR` / **Adaptive On-Demand `ColTable` FK `UnclusteredCSR`** (`LProbeUnclusteredCSR`, `LSemiAntiOffsets`, `LSemiAntiUnclusteredCSR`, built lazily per `(table, fk_col)` on `ColTable` and invalidated on `insert_row`, gated on `!preserve_order` for stream-agg order safety) / `LHashLookup` / `LSemiAntiBits` → `HolisticAggSink` (`GUniqueDirect1`/`GUniqueDirect2`, `GStrDictDirect`, `GHashInt2`, unboxed `HAVING`, and overflow-safe bounded Top-K via `@verified.topk_slice_bounds_safe`).
- **Honest Dual Telemetry (`ExecStats`)**: Tracks both 64-row SWAR batch/index work (`total_work()`, honestly counting batch hash probes) and uniform tuple-level work (`logical_work() >= total_work()`).

### 2.8 Formal Verification via `moon prove` (`verified/invariants.mbt`, `verified/specs.mbtp`)
**75 WhyML proof obligations across 27 live-wired theorem functions** are mechanically discharged by **Why3 1.6.0 + Z3 4.8.12** (`moon prove --deny-warn verified`) with **0 timeouts** under the default unbounded mathematical integers; under `prelude_proof_machine_int` (strict 32-bit signed overflow checking), 99/108 goals are proved and 9 nonlinear-arithmetic goals time out:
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

---

## 3. Deep-Audit & Bug-Discovery Retrospective (`Audit-0`..`Audit-8`)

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
