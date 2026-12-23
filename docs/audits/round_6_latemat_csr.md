# Audit 6 — Selection-Vector Late Materialization, 64-Row ZoneMaps, `ClusteredCSR` & Direct-Address Perfect Hash (`v1.1.0` / `O6_LateMat`)

## 1. Optimization Scope Implemented (`types/columnar_store.mbt`, `exec/latemat.mbt`, `plan/plans.mbt`, `optimizer/vectorized.mbt`)
- **64-Row Block Synopses & $O(1)$ `ClusteredCSR` Run-Offset Directory (`types/columnar_store.mbt`)**:
  - Precomputes per-64-row-word `ColSynopsis` metadata (`IntZoneMap(min_w, max_w, non_empty_w)`, `FloatZoneMap`, and `StrDictBloom(bloom_w, single_did_w)`) during `build_col_table` so whole 64-row blocks are skipped or accepted before touching column data arrays.
  - Precomputes a Compressed-Sparse-Row (`ClusteredCSR`) run-offset directory `offsets[0 .. max_key - min_key + 1]` on verified ascending non-null integer columns (`span <= 65,536`), turning clustered range bounds (`compute_csr_scan_bounds`) and foreign-key slice lookups (`orders ⋈ lineitem`, `lineitem ⋈ part`) from $O(\log N)$ binary search / galloping into **$O(1)$ two-element array indexing** `offsets[k - min_key] .. offsets[k - min_key + 1]`.
- **Selection-Vector Late Materialization & Top-Down Dead-Slot Pruning (`exec/latemat.mbt`)**:
  - Introduces `SelBatch { len, sel : FixedArray[Int32]?, cols }` so `PSeqScan`, `Semi`/`Anti` joins, `PFilter`, `PSort`, and `PLimit` propagate 32-bit row-index vectors without copying base `ColVec` buffers, and `StrCol` gathers copy only `Int32` `dict_ids` (`data = []`, zero `String` heap array copies).
  - Propagates a top-down `needed : FixedArray[Bool]?` liveness mask through `exec_latemat_plan`: intermediate `PHashJoin` and `PMergeJoin` operators materialize **only slots live above the join**, replacing dead join keys and scan-only filter columns with a zero-allocation `dead_col_vec` (`IntCol(data=[], valid=[], has_nulls=true)`). On `Q02`'s 5-table join, column gathers drop from **35** down to **9**.
- **Fused Perfect-Hash Scan-Probes, Collision-Free Direct-Address Chaining & Bitset Semi/Anti Joins**:
  - **Direct $O(1)$ CSR Index Join (`Subcase A`)**: When probing a clustered `PSeqScan` (`lb.len <= 4 * (e0 - s0)`), streams left rows directly against `csr.offsets` with zero hash-table build and zero right-side `SelBatch` materialization.
  - **Fused `dir_map` Scan-Probe (`Subcase B`, `Inner` & `Semi`)**: For unique compact build keys (`span <= 4,096`), builds a flat `dir_map[span + 1]` array and scans the right `PSeqScan` in a single ZoneMap-filtered pass with inlined `StrEqDict` / `IntCmpConst` predicate loops.
  - **Collision-Free Direct-Address Chaining**: When compact build keys (`span <= 4,096`) contain duplicates (`Q06` `LEFT JOIN orders`, `Q08` bushy sub-joins), builds `dir_heads[span + 1]` + `next_link[n]` directly by key offset `k - min_k` — eliminating `hash_i32_fast`, bucket hash collisions, and `keys_flat` re-comparisons.
  - **64-Bit Bitset `Semi` / `Anti` Join**: Packs up to `16,384` distinct integer right keys into `256` `UInt64` words (`2 KB` L1-resident bitset) for 1-instruction bit-test membership (`Q04`, `Q05`).
- **In-Register `FusedNumExpr` Aggregation, Run-Length Group Cache & Zero-Alloc Small-Batch Sort**:
  - Compiles arithmetic/null expressions (`a * (1.0 - b)`, `COALESCE(a, c) * b`, `CASE WHEN col = 'LIT' THEN 1 ELSE 0 END`) into `FusedNumExpr` kernels evaluated directly inside `SUM`/`AVG` accumulators without temporary `FixedArray[Double]` buffers.
  - Adds a 1-entry run-length group cache (`last_packed -> last_gid`) in `exec_latemat_hash_agg`, pushes `PLimit` through pure-slot `PProject` into bounded Top-K `PSort`, and sorts small `GROUP BY` batches (`<= 32` rows) in-place without `Array::sort_by` scratch/closure allocations.

## 2. Deep Audit Findings & Iterative Fixes
1. **`Audit-6-Perf-1` — Eliminating Double-Loop SWAR Bit-Pack + `ctz` Bit-Unpack on 1- & 2-Predicate Scans**:
   - *Initial Measurement*: First `O6_LateMat` prototype cut operator work by `-31.3%` (`610 -> 419`) and `Q03` by `-54.6%`, but total suite wall-clock only dropped `-12.2%` (`263.3 -> 231.3 µs`) because single-predicate (`r_name = 'ASIA'`) and range-predicate (`o_orderdate BETWEEN 50 AND 220`, `fast_preds.length() == 2`) scans packed passing bits via `1UL << b` and immediately unpacked them via `ctz()`.
   - *Fix*: Added unrolled 1-predicate and 2-predicate ZoneMap-guided direct loops writing passing row indices straight into `sel_buf`.
2. **`Audit-6-Perf-2` — Eager Dead-Column Gathers Across Multi-Way Joins (`35 -> 9` Gathers on `Q02`, `Q12` CSR Threshold)**:
   - *Root Cause*: Physical joins concatenate `left_cols ++ right_cols`, causing 4-to-6-way joins (`Q02`, `Q08`, `Q12`) to repeatedly `gather` child join keys and scan-filter columns that were never read by upstream `HashAggregate`/`Project`. Simultaneously, `Subcase A` (`CSR` Join) used an overly restrictive `lb.len * 2 < e0 - s0` guard that skipped $O(1)$ CSR lookup on `((n ⋈ s ⋈ l) ⋈ part)` in `Q12`, triggering two wasted `dir_map` uniqueness probes.
   - *Fix*: Threaded `needed : FixedArray[Bool]?` liveness masks top-down from `PProject`/`PHashAggregate`/`PStreamAggregate` into `gather_join_out_cols`, widened $O(1)$ CSR Index Join to `lb.len <= (e0 - s0) * 4`, and guarded `tried_dir_map`. `wasm-gc` jumped immediately to **`-40.5%`** (`224.71 -> 133.59 µs`) and `Q12` dropped from `35.6 µs` to `21.4 µs`.
3. **`Audit-6-Perf-3` — `native` C-Refcount Heap Allocations (`Map([])`, `cached_r_idxs`, `Array::sort_by`)**:
   - *Root Cause*: While V8 `wasm-gc` bump-allocated ephemeral objects in TLABs (`-48%`), MoonBit's `native` C backend paid `malloc`/`free` overhead on 5 eager `let empty_env = Map([])` allocations per scan/join (even when `Fallback` was unused), per-key `cached_r_idxs = []` reallocations in `PMergeJoin` (`Q07`), and `Array::sort_by` merge-sort scratch/closure allocations on 4-to-20-row `GROUP BY` outputs.
   - *Fix*: Moved `Map([])` strictly inside cold `Fallback` arms, reused `cached_r_idxs.clear()`, pre-sized `gather_join_out_cols` via `Array::make(nl + nr, dead)`, and added zero-closure in-place insertion sort for `sb.len <= 32`.
4. **`Audit-6-Perf-4` — Collision-Free Direct-Address Chaining for Duplicate Keys (`Q06` & `Q08`)**:
   - *Root Cause*: On `Q06` (`customer LEFT JOIN orders`) and `Q08` (6-way bushy join), right/left sub-inputs had compact integer keys (`span <= 320`) with duplicates (`unique_ok == false`), falling back to 4-array power-of-2 hash chains (`heads`, `next_link`, `phys`, `keys_flat`) with `hash_i32_fast` mixing.
   - *Fix*: Added `dir_heads[span + 1]` + `next_link[n]` Direct-Address Chaining indexed directly by `k - min_k`, cutting `Q06` join comparisons to `0` and pushing **every** `native`, `wasm-gc`, and `scale=2` metric cleanly past the **≥ 30%** gate.

## 3. Verification Gates
- `moon prove --deny-warn verified`: **PASS** (`1 of 1 packages proved`, `9 of 9 goals proved`)
- `moon check --deny-warn --target all`: **PASS** (`0` warnings, `0` errors)
- `moon test --deny-warn --target all`: **PASS** (`34/34` on `wasm`, `wasm-gc`, `js`, `native` — `3,150` cumulative QuickCheck differential SQL queries `=== O0_Baseline`)

## 4. Verified Performance Improvement (`O5_Vectorized` -> `O6_LateMat` — Mandate: ≥ 30%)

| Metric | `O5_Vectorized` | `O6_LateMat` | Round 6 Reduction / Speedup | Cumulative vs `O0_Baseline` | ≥ 30% Gate |
| :--- | ---: | ---: | ---: | ---: | :---: |
| **`moon bench` Exec (`native`, `scale=1`, 12 queries)** | 214.01 µs ± 3.73 µs | **147.11 µs ± 1.14 µs** | **-31.3% (1.45× faster)** | **-99.94% (1,735.6× faster)** | **PASS** |
| **`moon bench` Exec (`wasm-gc`, `scale=1`, 12 queries)** | 225.84 µs ± 6.13 µs | **115.60 µs ± 1.97 µs** | **-48.8% (1.95× faster)** | **-99.95% (2,217.8× faster)** | **PASS** |
| **`scale=2` Total Exec Latency (`native --release`, `repeats=60`)** | 252.0 µs | **174.3 µs** | **-30.8% (1.45× faster)** | **-99.98% (5,728.9× faster)** | **PASS** |
| **`scale=2` Total Operator/SWAR Block Work** | 610 | **349** | **-42.8% (1.75× less work)** | **-99.996% (28,034.7× less work)** | **PASS** |
