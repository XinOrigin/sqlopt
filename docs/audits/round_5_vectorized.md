# Audit 5 — `#valtype` Flat-Array Memo Arena, 64-Bit SWAR Columnar Execution & `moon prove` Formal Verification (`v0.6.0` / `O5_Vectorized`)

## 1. Optimization Scope Implemented (`types/columnar_store.mbt`, `exec/columnar.mbt`, `optimizer/vectorized.mbt`, `verified/invariants.mbt`)
- **Zero-Boxing Columnar Storage & 64-Bit SWAR Validity Bitmaps (`types/columnar_store.mbt`)**:
  - `ColTable` / `ColVec` (`IntCol`, `FloatCol`, `BoolCol`, and dictionary-encoded `StrCol` with dense `Int32` dictionary IDs) backed by unboxed `FixedArray`s and 64-bit validity bitmasks (`FixedArray[UInt64]`).
  - Cached lazily on `Table` (`ensure_col_store`) and automatically invalidated (`col_store = None`) on every `Table::insert_row`.
- **64-Bit SWAR Vectorized Execution Engine (`exec/columnar.mbt`)**:
  - **Bitmask Scan & Dictionary Filtering (`exec_col_scan_range`)**: Evaluates 64 rows per `UInt64` bitmask word (`ctz` + `rem & (rem - 1)`), comparing `StrCol` equality/inequality via integer `dict_id`s (`O(1)` integer compare, zero string comparisons) and handling unseen literals with ANSI 3VL NULL fidelity (`col <> 'UNSEEN'` $\equiv$ `col IS NOT NULL`).
  - **Flat `FixedArray[Int32]` Chained Hash Joins & Clustered Galloping Probes**: Zero `Map` or `Array[Value]` tuple allocations; builds flat `heads` + `next_link` `Int32` index chains and gallops directly over `FixedArray[Int32]` columns (`exec_col_probe_gallop_int`, `exec_col_merge_join_gallop`).
  - **Vectorized Expressions & Direct-Dictionary / Packed-`Int64` Aggregation**: Evaluates arithmetic (`l_extendedprice * (1.0 - l_discount)`), `COALESCE`, `CASE WHEN`, `HAVING` (`PFilter`), and `PSort` over unboxed `FixedArray[Double]` / `FixedArray[Int32]` buffers; groups `StrCol` keys by direct `dict_id -> gid` array lookup and 2-column `IntCol` keys by packed `UInt64` open addressing.
- **`#valtype` Flat-Array Cascades Memo Arena & Carry-Rippling `DPhyp` (`optimizer/vectorized.mbt`)**:
  - Replaces `Map[@plan.RelSet, Int32]` and `Map[@plan.ColId, Int32]` with direct-indexed `FixedArray[Int32]` arenas over `#valtype` `RelSet` (`1 << k` slots) and `ColId`.
  - Replaces heap-allocating subset expansion in `DPhyp` with zero-allocation two's-complement carry-rippling `(sub - nb) & nb` and bit-parallel `adj_mask` neighborhoods (`adj_of_bits(s) & ~s & ~excl`).
  - Precomputes a flat Union-Find equivalence table `col_eq_root : FixedArray[Int32]` for $O(1)$ `OrderSpec` satisfaction checks and zero-`Map` pure equi-join lowering (`build_fast_pure_hash_join`).
- **End-to-End Formal Verification via `moon prove` (`verified/invariants.mbt`)**:
  - **9 of 9 WhyML verification goals proved** mechanically by **Why3 1.6.0 + Z3 4.8.12** (`moon prove --deny-warn verified`):
    1. `clamp_selectivity_bp` (`[0, 10_000]` bounds + idempotence)
    2. `and_selectivity_bp` (conjunctive monotonicity `0 <= res <= min(s1, s2)`)
    3. `or_selectivity_bp` (disjunctive inclusion-exclusion dominance & `<= 10_000` closure)
    4. `containment_join_card` (non-negativity, Cartesian upper bound, and PK-FK `<= n_left` cap)
    5. `semi_join_card_bound` (`SemiJoin` outer-cardinality non-amplification `0 <= res <= n_left`)
    6. `cascades_prune_is_sound` (Cascades admissible lower-bound pruning soundness theorem)
    7. `swar_valid_word_count` (64-bit SWAR validity word coverage `words * 64 >= nrows` and slack `< 64`)
    8. `lower_bound_rec` / `lower_bound_verified` (`FixedArray[Int]` memory-safe indexing `0 <= mid < data.length()`, strict `span` termination variant, and postcondition `lo <= idx <= hi`)

## 2. Deep Audit Findings & Iterative Fixes
1. **`Audit-5-Bug-1` — `LEFT JOIN` Unmatched `-1` Sentinel in `gather_col_vec` `!has_nulls` Fast Path**:
   - *Symptom*: QuickCheck differential fuzzing (`sqlopt_round5_test.mbt:153`) and `Q06` (`customer LEFT JOIN orders`) triggered an out-of-bounds array read at `exec/columnar.mbt:50` (`out_d[i] = data[indices[i]]`).
   - *Root Cause*: Right-side columns declared `NOT NULL` (`orders.o_orderkey`) have `has_nulls == false` in their base `ColVec`, but `LEFT JOIN` pushes `-1` into the right gather index list `mr` for unmatched left rows. `IntCol`, `FloatCol`, and `StrCol` had a `!has_nulls` loop that skipped checking `si >= 0`.
   - *Fix*: Guarded `si >= 0` in all branches of `gather_col_vec`, setting `out_nulls = true` and leaving the validity bit `0` whenever `si < 0`. Verified by `29/29` tests across all 4 targets (`3,000` cumulative QuickCheck runs).
2. **`Audit-5-Bug-2` — Missing Native Columnar `PFilter` Arm for `HAVING` Queries (`Q11`)**:
   - *Discovery*: Pre-compile audit caught that `Q11` (`HAVING COUNT(*) >= 1`) places a `PFilter` above `PHashAggregate`; without a `PFilter` arm in `exec_col_plan`, `Q11` would have fallen back to row-oriented `exec_plan_rows` for its entire 3-table join subtree.
   - *Fix*: Added zero-boxing columnar `PFilter` evaluation over `ColBatch` + completed `exec_col_plan_empty_schema` for `PProject`/`PHashAggregate`/`PStreamAggregate`/`PDistinct`.
3. **`Audit-5-Perf-1` — Iterative Deepening of `#valtype` Arena Planner (`-4.8%` -> `-45.7%` Planner Latency)**:
   - *Initial Measurement*: First pass of `O5_Vectorized` cut execution time by `-81.5%`, but `Plan Time` only dropped `-4.8%` (`2,085.7 µs -> 1,986.1 µs`) because `extract_equi_join_keys` and `compile_pexpr` still allocated `Map[@plan.ColId, ...]` inside `add_memo_pair` and `ImplHashJoin`, and `LAggregate` ran a second `stream_req` Memo search even when `stream_req[0]` was unclustered (`n.n_name` in `Q02`/`Q08`).
   - *Fix*: Added `col_eq_root : FixedArray[Int32]` Union-Find equivalence table, bitmask equi-join key splitting in `add_memo_pair`, `build_fast_pure_hash_join`, and `clustered_eq_roots` dominance gating — cutting `Plan Time` by **`-45.7%`** (`scale=2`: `2,123.3 µs -> 1,153.3 µs`; `moon bench` `native`: **`-41.5%`**, `wasm-gc`: **`-43.3%`**) with identical Memo group/expression counts!
4. **`Audit-5-Proof-1` — Compositional De Morgan Proof Reuse in `moon prove` (`2` Z3 Timeouts -> `9/9` Proved in `2.0s`)**:
   - *Symptom*: Direct `s1 + s2 - s1 * s2 / 10000` and unbounded symbolic `ComputerDivision.div` caused Z3 4.8.12 to time out on 2 non-linear arithmetic obligations (`or_selectivity_bp'vc` and `containment_join_card'vc`).
   - *Fix*: Re-expressed `or_selectivity_bp` compositionally via De Morgan duality (`10000 - and_selectivity_bp(10000 - s1, 10000 - s2)`), reusing `and_selectivity_bp`'s proved contract linearly, and added an explicit PK-FK cap in `containment_join_card`. All `9/9` goals now verify deterministically in `2.0s`.

## 3. Verification Gates
- `moon prove --deny-warn verified`: **PASS** (`1 of 1 packages proved`, `9 of 9 goals proved`)
- `moon check --deny-warn --target all`: **PASS** (`0` warnings, `0` errors)
- `moon test --deny-warn --target all`: **PASS** (`29/29` on `wasm`, `wasm-gc`, `js`, `native`)

## 4. Verified Performance Improvement (`O4_Cascades` -> `O5_Vectorized` — Mandate: ≥ 30%)

| Metric | `O4_Cascades` | `O5_Vectorized` | Round 5 Reduction / Speedup | Cumulative vs `O0_Baseline` | ≥ 30% Gate |
| :--- | ---: | ---: | ---: | ---: | :---: |
| **`moon bench` Exec (`native`, `scale=1`, 12 queries)** | 779.12 µs ± 3.60 µs | **211.55 µs ± 3.62 µs** | **-72.8% (3.68× faster)** | **-99.91% (1,094.6× faster)** | **PASS** |
| **`moon bench` Exec (`wasm-gc`, `scale=1`, 12 queries)** | 709.91 µs ± 20.23 µs | **220.03 µs ± 3.05 µs** | **-69.0% (3.23× faster)** | **-99.91% (1,152.5× faster)** | **PASS** |
| **`moon bench` Planner (`native`, 12 queries)** | 2.24 ms ± 26.89 µs | **1.31 ms ± 6.17 µs** | **-41.5% (1.71× faster)** | — | **PASS** |
| **`moon bench` Planner (`wasm-gc`, 12 queries)** | 1.70 ms ± 90.60 µs | **963.18 µs ± 37.24 µs** | **-43.3% (1.76× faster)** | — | **PASS** |
| **`scale=2` Total Exec Latency (`native --release`)** | 1,552.2 µs | **279.0 µs** | **-82.0% (5.56× faster)** | **-99.97% (3,601.1× faster)** | **PASS** |
| **`scale=2` Total Operator/SWAR Block Work** | 21,536 | **610** | **-97.2% (35.3× less work)** | **-99.99% (16,039.5× less work)** | **PASS** |
| **`scale=2` Total Planner Latency (`native --release`)** | 2,123.3 µs | **1,153.3 µs** | **-45.7% (1.84× faster)** | — | **PASS** |
