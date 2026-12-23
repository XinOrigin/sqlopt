# Audit 7 — Compiled Whole-Stage Push Fusion, Data-Free Pipeline IR & Fast Arena Planner (`v1.2.0` / `O7_HolisticFusion`)

## 1. Optimization Scope Implemented (`plan/holistic_ir.mbt`, `optimizer/holistic_opt.mbt`, `exec/holistic.mbt`, `verified/invariants.mbt`)
- **Data-Free Whole-Stage Pipeline IR (`plan/holistic_ir.mbt`, `plan/plans.mbt`)**:
  - Introduces pure, catalog-independent pipeline IR types (`HolisticProgram`, `HPredIR`, `HLeafIR`, `HJoinNodeIR`, `HNumIR`, `HAggIR`, `HGroupIR`, `HSortIR`, `HProjIR`) generated once at plan time by `compile_holistic_program(cr.physical)` and attached to `PVectorTier(tier=O7_HolisticFusion, input~, cost~, prog=Some(...))`.
  - Contains **zero** `Table` / `ColTable` / `ColVec` / `dict_id` snapshots — runtime binding (`bind_leaf_ir`, `bind_pred_ir`, `bind_hnum_ir`) executes against the live `catalog` on every call, keeping compiled plans reusable and semantically sound across data updates.
  - Precomputes static join metadata (`l_asc_check`, `r_asc_check`, `r_can_filter_collapse`, `r_count_only_cols`) and `agg_live_mask : UInt64` at plan time.
- **Bitmask Rewrite Pushdown & Zero-Boxing Arena Planner (`optimizer/holistic_opt.mbt`)**:
  - Replaces `Map`-based column-set tracking with `UInt64` bitmasks (`schema_bits`, `expr_covered_by_bits`, `outer_*_covered_by_bits`) when `max_cid < 64` in `rewrite_and_pushdown_fast`.
  - Eliminates per-query `Array[SortKey]` allocations (`group_lead_order_lb_cost`), `to_lower()` string allocations (`lower_holistic_scan` with `find_col_idx_fast` + exact `catalog.tables.get`), `Map` allocations in pure-equi `LJoin` (`Left`/`Semi`/`Anti`) cardinality estimation, and boxed `Array[(Double, Int32)]` tuples in `optimize_group_holistic` (`nexprs == 2` locals; `nexprs > 2` flat `FixedArray`).
- **Fused Push Execution Pipeline (`exec/holistic.mbt`)**:
  - Replaces pull-based `SelBatch` operator trees with a linearized push pipeline (`HScan` → `LHashLookup` / `LSemiAntiBits` / `LProbeCSR` → `HolisticAggSink`), eliminating intermediate `SelBatch` materialization, per-join `gather_join_out_cols`, and hash-probe counters on direct-address lookups (`hash_probes = 0` on all 12 queries).
  - **ZoneMap-Guided 1-Pass Direct Builds**: `collect_semi_bitset` (`Q04`, `Q05`) and `build_lookup_from_op` allocate tight `dir_mult` / `dir_row` / `kbits` arrays directly from 64-row block ZoneMap bounds (`get_leaf_key_zonemap`) in a single pass with zero uniqueness pre-scan.
  - **`LEFT JOIN` Value-Dead Collapse (`Q06`)**: When right-side attributes are referenced only inside non-null `COUNT(col)` aggregates, collapses `customer LEFT JOIN orders` into a multiplicity `DirFilter` (`dir_mult`), cutting `Q06` from `19.1 µs` to **`5.2 µs`**.
  - **Strict 1-to-1 Hoisting & CSR Orientation**: `hoist_1to1_before_csr` moves selective 1-to-1 lookups and bitsets before `LProbeCSR`, and `group_hoistable_over_csr` hoists group resolution above the inner CSR loop when the group key depends only on outer leaves or the CSR join key (`Q01`, `Q02`, `Q07`, `Q08`). When the CSR leaf is dead for aggregates (`csr_dead == true`), multiplies by `r_hi - r_lo` in $O(1)$.
  - **Specialized Unboxed Group Sinks & Direct Slot Sorting**: Adds `GStrDictDirect` (`dict_id` direct indexing for non-null string keys on `Q03`, `Q04`, `Q05`, `Q06`, `Q09`, `Q11`, `Q12`) and `GHashInt2` (zero-boxing packed `UInt64` open-address hash table for 2-Int `GROUP BY` on `Q01`), plus unboxed group-ID sorting (`cmp_gid_slot`) before `Value` boxing.
- **4 Additional Z3 Formal Proofs (`verified/invariants.mbt`, `9 -> 13` goals proved)**:
  - `zonemap_gt_prune_is_sound`: 64-row block ZoneMap pruning soundness (`col > rhs`).
  - `direct_hash_offset_safe`: direct-address key offset bounds (`0 <= key - min_key <= max_key - min_key`).
  - `csr_run_slice_len`: CSR run-offset slice bounds and length conservation (`off_lo + (off_hi - off_lo) == off_hi`).
  - `order_sort_prune_is_sound`: order-aware Cascades sort-enforced lower-bound pruning soundness.

## 2. Deep Audit Findings & Iterative Fixes
1. **`Audit-7-Correctness-1` — Shortlex String Comparison in `HAMinStr` / `HAMaxStr` & `cmp_gid_slot`**:
   - *Root Cause*: MoonBit's `<` / `>` operators on `String` perform length-first shortlex ordering rather than lexicographical UTF-16/code-unit ordering (`"OK" < "HOLD"`), which surfaced via QuickCheck differential testing (`q_snow` in `sqlopt_round7_test.mbt`).
   - *Fix*: Replaced string comparisons in `HAMinStr`, `HAMaxStr`, and `cmp_gid_slot` with `.lexical_compare(...)`. Also ensured missing-literal `PStrNe` binds to `BPColIsNotNull` under ANSI 3VL rather than always-true.
2. **`Audit-7-Perf-1` — Eliminating Closures & Boxed Tuples in Hot Pipelines**:
   - *Root Cause*: Initial closure-based push callbacks and boxed tuple keys triggered allocator overhead across both `native` and `wasm-gc`.
   - *Fix*: Replaced callback chains with linearized `HLinearStep` arrays dispatched in specialized `Fast Path 0/1/2` loops, and replaced `GHash2` boxing with packed-`UInt64` `GHashInt2`.
3. **`Audit-7-Perf-2` — `Q01` Hoisting Regression (`29.4 -> 13.9 µs`)**:
   - *Root Cause*: `group_hoistable_over_csr` conservatively returned `false` for all 2-key groups even when `leaf0 == csr_leaf.leaf_id && g_base0 == csr.col_idx` (`l_orderkey = o_orderkey` in `Q01`).
   - *Fix*: Passed `(g_base0, g_base1)` into `group_hoistable_over_csr` and added `GHashInt2` handling in both `Fast Path 2` and `LEFT JOIN DirChain`.
4. **`Audit-7-Perf-3` — `wasm-gc` Planner Regression (`1.49 ms -> 638.36 µs`)**:
   - *Root Cause*: Per-group `Array[SortKey]` allocations, boxed `Array[(Double, Int32)]` tuples, `to_lower()` scans, `Map` cardinality sets, and `FixedArray[Bool]` pushdown sets caused excessive GC pressure during planning.
   - *Fix*: Switched `optimizer/holistic_opt.mbt` to `UInt64` bitmask pushdown, flat arrays/locals, and zero-`Map` joins — cutting planner latency by **`-31.6%` (`wasm-gc`)**, **`-38.6%` (`native`)**, and **`-41.3%` (`scale=2`)**.
5. **`Audit-7-Perf-4` — Inner-Loop `blk_sel` Allocations, Eager `cur_rows` Writes & Shadowed `dd_cnt_sum`**:
   - *Root Cause*: `collect_semi_bitset` (`Q05`), `build_lookup_from_op`, `exec_1step_dir_into_sink`, `LEFT JOIN DirFilter` (`Q06`), and `Fast Path 2` (`Q01`, `Q02`, `Q07`, `Q08`, `Q09`, `Q12`) allocated `FixedArray::make(64, 0)` `blk_sel` scratch buffers and called `fill_blk_sel` even on predicate-free or single-predicate non-null scans; `Fast Path 2` also wrote `cur_rows[d_lid] = dr` unconditionally before rejecting 80–98% of rows and allocated `dd_cnt_sum` **inside** the per-row loop on non-hoistable paths (`Q09`, `Q12`).
   - *Fix*: Added zero-`blk_sel` inline predicate loops (`d_pred_tag` `0/1/2/4` with exact `stats.rows_scanned` ZoneMap skipping), deferred `cur_rows` writes in `exec_1step_dir_into_sink` / `LEFT JOIN DirFilter` / `Fast Path 2` until after key probes succeed, bypassed `cr` allocation on `fast_st1` builds, and hoisted `dd_cnt_sum` out of the inner row loop. This final tightening pushed `scale=2` Exec from `121.3 µs` (`-29.5%`) down to **`111.4 µs` (`-36.0%`)** and `wasm-gc` Exec from `82.20 µs` (`-27.4%`) down to **`73.80 µs` (`-35.3%`)**.

## 3. Verification Gates
- `moon check --deny-warn --target all`: **PASS** (`45` tasks, `0` warnings, `0` errors)
- `moon prove --deny-warn verified`: **PASS** (`1 of 1 packages proved`, **`13 goals proved`**)
- `moon test --deny-warn --target all`: **PASS** (**`37/37`** on `wasm`, `wasm-gc`, `js`, `native` — including 150 QuickCheck differential SQL queries in `sqlopt_round7_test.mbt` verifying `O7_HolisticFusion === O0_Baseline`)

## 4. Verified Performance Improvement (`O6_LateMat` -> `O7_HolisticFusion` — Mandate: ≥ 30%)

| Metric | Previous Round | `O7_HolisticFusion` | Round 7 Reduction / Speedup | Cumulative vs `O0_Baseline` | ≥ 30% Gate |
| :--- | ---: | ---: | ---: | ---: | :---: |
| **`moon bench` Exec (`native`, `scale=1`, 12 queries)** | `144.04 µs ± 2.76 µs` (`O6`) | **`89.96 µs ± 1.43 µs`** | **-37.5% (1.60× faster)** | **-99.96% (2,634.5× faster)** | **PASS** |
| **`moon bench` Exec (`wasm-gc`, `scale=1`, 12 queries)** | `114.03 µs ± 2.42 µs` (`O6`) | **`73.80 µs ± 1.43 µs`** | **-35.3% (1.55× faster)** | **-99.97% (3,466.5× faster)** | **PASS** |
| **`scale=2` Total Exec Latency (`native --release`, `repeats=80`)** | `173.9 µs` (`O6`) | **`111.4 µs`** | **-36.0% (1.56× faster)** | **-99.99% (8,498.6× faster)** | **PASS** |
| **`scale=2` Total Operator/SWAR Block Work** | `349` (`O6`) | **`193`** | **-44.7% (1.81× less work)** | **-99.998% (50,694.8× less work)** | **PASS** |
| **`moon bench` Planner (`native`, vs `O5`)** | `1.35 ms ± 29.95 µs` (`O5`) | **`828.58 µs ± 13.54 µs`** | **-38.6% (1.63× faster)** | **-64.7% vs `O4` (`2.35 ms`)** | **PASS** |
| **`moon bench` Planner (`wasm-gc`, vs `O5`)** | `933.01 µs ± 40.28 µs` (`O5`) | **`638.36 µs ± 29.77 µs`** | **-31.6% (1.46× faster)** | **-61.8% vs `O4` (`1.67 ms`)** | **PASS** |
| **`scale=2` Planner Time (vs `O6`)** | `1,110.0 µs` (`O6`) | **`652.0 µs`** | **-41.3% (1.70× faster)** | **-67.8% vs `O4` (`2,026.6 µs`)** | **PASS** |

## 5. Per-Query Breakdown (`scale=2`, `native --release`, `O6_LateMat` vs `O7_HolisticFusion`)

| Query | `O6` Work | `O7` Work | `O6` Exec (µs) | `O7` Exec (µs) | Δ Exec |
| :--- | ---: | ---: | ---: | ---: | ---: |
| Q01 | 25 | **14** | 18.7 | **13.9** | -25.7% |
| Q02 | 34 | **18** | 17.5 | **11.4** | -34.9% |
| Q03 | 18 | **13** | 18.0 | **10.7** | -40.6% |
| Q04 | 17 | **13** | 9.1 | **6.4** | -29.7% |
| Q05 | 44 | **23** | 15.4 | **13.8** | -10.4% |
| Q06 | 19 | **13** | 19.1 | **5.2** | -72.8% |
| Q07 | 40 | **12** | 14.2 | **9.5** | -33.1% |
| Q08 | 55 | **30** | 18.9 | **13.2** | -30.2% |
| Q09 | 33 | **17** | 10.4 | **6.6** | -36.5% |
| Q10 | 3 | **3** | 6.5 | **3.9** | -40.0% |
| Q11 | 10 | **11** | 5.7 | **4.7** | -17.5% |
| Q12 | 51 | **26** | 20.4 | **12.1** | -40.7% |
| **Total** | **349** | **193** | **173.9** | **111.4** | **-36.0%** |
