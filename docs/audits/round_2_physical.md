# Audit 2 — Physical Hash, Semi-Hash & Merge-Join Lowering (`v0.3.0` / `O2_Physical`)

## 1. Optimization Scope Implemented (`optimizer/physical.mbt`, `exec/executor.mbt`, `types/types.mbt`)
- **Composite Equi-Join Key Extraction (`extract_equi_join_keys`)**:
  - Splits arbitrary `ON` predicates into aligned `(left_keys, right_keys)` equality pairs and `residual` non-equi predicates.
  - Automatically normalizes reversed equality predicates `(right_expr = left_expr)` into `(left_expr, right_expr)` (crucial for decorrelated `SemiJoin`/`AntiJoin` predicates like `l.l_orderkey = o.o_orderkey`).
  - Rejects zero-column constant expressions (`1 = 1`) and cross-referenced expressions (`l.a + r.b = 10`) into `residual` so hash keys strictly bind non-empty single-side attributes.
- **Asymmetric Cost-Aware Build/Probe Orientation (`build_hash_or_nl_join`)**:
  - For `Inner` joins, builds the in-memory hash table on whichever input has smaller estimated cardinality (`build_left = lc.est_rows < rc.est_rows`) and streams the larger side as probes.
  - For `Left`, `Semi`, and `Anti` joins, builds on `right` and streams `left` in a single `O(|L| + |R|)` pass with early termination on first `Semi`/`Anti` match.

## 2. Deep Audit Findings & Defects Fixed Before Commit
1. **`Audit-2-Bug-1` — Cross-Type `Int`/`Float` Hash-Equivalence Violation (`a = b ⇏ hash(a) = hash(b)`)**:
   - *Symptom*: Under ANSI SQL numeric comparison (`sql_eq`), `Int(5) = Float(5.0)` and `Int(0) = Float(-0.0)` evaluate to `True`. However, `O0` `value_hash` hashed `Int(x)` via `UInt32` bit-mixing and `Float(x)` via `UInt64` IEEE-754 bit-mixing, placing `Int(5)` and `Float(5.0)` into **different hash buckets** — causing `PHashJoin` to silently drop cross-type numeric matches and `PHashAggregate` / `PDistinct` to split equal keys!
   - *Fix*: Canonicalized `Int(x)` and `Float(x)` hashing through a unified `hash_canonical_double` (`-0.0 -> +0.0`, lossless `Int32 -> Double`) and introduced `exact_key_equiv` / `join_keys_sql_eq` across `PHashJoin`, `PHashAggregate`, `PStreamAggregate`, `PSort`, and `PDistinct`, restoring strict mathematical `a == b => hash(a) == hash(b)` and strict weak ordering transitivity. Verified by `O2_Physical Audit-2-Bug-1 regression` (`sqlopt_round2_test.mbt`).
2. **`Audit-2-Bug-2` — `PMergeJoin` Pointer Stall Under `DESC` (`NULLS FIRST`) Right-Side Keys**:
   - *Symptom*: In `PMergeJoin`, advancing pointer `j` with `while j < nr && !has_null_slot(rrows[j], right_keys) && cmp_lr(...) > 0` stalled permanently at `j = 0` whenever `key_asc = [false]` (`DESC` sort order, where `value_order_cmp` places `NULLS FIRST` on `rrows`), causing all subsequent non-null keys to miss matches!
   - *Fix*: Pre-filtered right-side tuples containing `NULL` in any equi-join key (`rvalid`) in a single order-preserving `O(|R|)` pass prior to merge scanning (sound for all `Inner`, `Left`, `Semi`, and `Anti` equi-joins because `v = NULL` is always `UNKNOWN`). Verified across all 4 join kinds in `O2_Physical Audit-2-Bug-2 regression` (`sqlopt_round2_test.mbt`).

## 3. Differential & Multi-Backend Verification Gates
- **QuickCheck Differential Fuzzing**: `150` randomized SQL queries verified `O2_Physical === O0_Baseline` across all 4 targets (`600` executions), alongside all `O1_Rewrite` differential checks (`1,200` cumulative QuickCheck runs per `moon test --target all`).
- `moon fmt --check`: **PASS**
- `moon check --deny-warn --target all`: **PASS** (`0` warnings, `0` errors)
- `moon test --deny-warn --target all`: **PASS** (`16/16` on `wasm`, `wasm-gc`, `js`, `native`)

## 4. Verified Performance Improvement (`O1_Rewrite` -> `O2_Physical` — Mandate: ≥ 30%)

| Metric | `O1_Rewrite` | `O2_Physical` | Round 2 Reduction / Speedup | Cumulative vs `O0_Baseline` | ≥ 30% Gate |
| :--- | ---: | ---: | ---: | ---: | :---: |
| **`moon bench` (`native`, `scale=1`, 12 queries)** | 50.87 ms ± 0.42 ms | **2.68 ms ± 28.8 µs** | **-94.7% (19.0× faster)** | **-99.0% (99.4× faster)** | **PASS** |
| **`moon bench` (`wasm-gc`, `scale=1`, 12 queries)** | 43.14 ms ± 1.09 ms | **2.23 ms ± 87.3 µs** | **-94.8% (19.3× faster)** | **-99.1% (115.4× faster)** | **PASS** |
| **`scale=2` Total Operator/Tuple Work** | 2,944,038 | **68,401** | **-97.7% (43.0× less work)** | **-99.3% (143.0× less work)** | **PASS** |
| **`scale=2` Total Exec Latency (`native --release`)** | 177,261.3 µs | **5,393.7 µs** | **-97.0% (32.9× faster)** | **-99.4% (174.6× faster)** | **PASS** |

## 5. Bottleneck Diagnosis Feeding Round 3 (`O3_DPhypCBO`)
- Inspecting `O2_Physical` `EXPLAIN ANALYZE` on `Q02` (`11,083` work), `Q08` (`9,686` work), `Q09` (`7,595` work), and `Q12` (`6,464` work) reveals two remaining inefficiencies:
  1. **Naive `0.33^k` Filter Cardinality**: `naive_scan_cost` ignores `ANALYZE` MCVs, NDV, and 16-bucket equi-depth histograms (`p_container = 'RARE_BOX'` has `2` actual rows out of `120`, yet `naive_scan_cost` estimates `39.6` rows!).
  2. **Lexical Join Ordering**: `O2_Physical` joins large fact tables (`lineitem ⋈ orders`) first before applying selective dimension joins (`region = 'ASIA'`, `part = 'Brand#12'`, `part = 'RARE_BOX'`). Round 3 (`O3_DPhypCBO`) introduces MCV+Histogram cardinality estimation and the Moerkotte-Neumann `DPhyp` hypergraph bushy join enumerator.
