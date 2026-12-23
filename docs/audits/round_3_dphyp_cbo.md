# Audit 3 — Equi-Depth Histograms, MCVs & Moerkotte-Neumann `DPhyp` Bushy CBO (`v0.4.0` / `O3_DPhypCBO`)

## 1. Optimization Scope Implemented (`stats/cardinality.mbt`, `optimizer/dphyp.mbt`, `exec/executor.mbt`)
- **MCV + 16-Bucket Equi-Depth Histogram Selectivity (`stats/cardinality.mbt`)**:
  - Exact Top-K Most-Common-Values (`MCV`) lookup separated cleanly from non-MCV tail distinct mass (`rem_rows / rem_ndv`), achieving `Q-Error = 1.000` on skewed attributes (`part.p_container = 'RARE_BOX'` -> `2.0` rows vs `'SM_CASE'` -> `78.0` rows).
  - 16-bucket Equi-Depth Histogram CDF interpolation with **Same-Column Range Interval Fusion** (`estimate_conjuncts_selectivity`), fusing `BETWEEN` / `(col >= lo AND col <= hi)` into `cdf(hi) - cdf(lo)` instead of naive independent multiplication.
  - Hellerstein selectivity rank ordering (`order_preds_by_selectivity`) on scan predicates and System-R / filtered-NDV containment join cardinality across `Inner`, `Left`, `Semi`, `Anti`, and `Cross` joins.
- **Moerkotte-Neumann `DPhyp` Hypergraph Bushy Join Enumerator (`optimizer/dphyp.mbt`)**:
  - Algebraic pre-pass `pushdown_semi_anti_joins`: pushes `SemiJoin` and `AntiJoin` into `Inner` join clusters (`(A ⋈ B) ⋉_{p(A,S)} S -> (A ⋉ S) ⋈ B`).
  - Equivalence-class join predicate closure (`a = b AND b = c => a = c`) before hypergraph construction.
  - Full `DPhyp` connected-subgraph / complement enumeration (`emit_csg`, `enumerate_csg_rec`, `enumerate_cmp_rec`, `emit_csg_cmp`) over `#valtype` `RelSet` (`UInt64` bitmask) supporting binary edges, multi-relation hyperedges (`deg >= 3`), and disconnected cross-join components, propagating exact `(PhysicalPlan, Array[ColMeta])` runtime schemas bottom-up.
- **CBO-Guided Dynamic Runtime Filter Pushdown & Right-Probe `SemiJoin`**:
  - When `DPhyp` places a selective subtree (`build_rows < 0.85 * probe_rows`) on the build side of `PHashJoin` against a `PSeqScan`, pushes a dynamic `(min_val, max_val, int_bloom64)` filter directly into `PSeqScan` for zero-allocation late materialization, plus supports `SemiJoin(build=left)` when `|L| < |R|`.

## 2. Deep Audit Findings & Verification Oracles
1. **Exhaustive Catalan-Number Bushy Oracle Proof (`sqlopt_round3_test.mbt`)**:
   - Built an unpruned $O(3^k)$ subset-partition DP oracle (`exhaustive_bushy_oracle_cost`) and verified `|cost(DPhyp) - cost(Oracle)| <= 1e-6` across 4 distinct hypergraph topologies:
     1. 5-table Snowflake Chain (`Q02`)
     2. 6-table Star/Snowflake (`Q08` — verified automatic synthesis of genuine **bushy** join tree `((region ⋈ nation) ⋈ supplier) ⋈ (part ⋈ lineitem)`)
     3. 4-table Cyclic Join Graph (`lineitem - orders - customer - supplier - lineitem`)
     4. 4-table True 3-Relation Hyperedge (`l.l_partkey + o.o_custkey = s.s_suppkey`)
2. **`Audit-3-Check-1` — Exclusion-Set `B_local` Completeness Hazard Prevented**:
   - During `DPhyp` design audit on star/path graphs (`{0} - {2} - {1}`), verified that `emit_csg` constructs `B_local = excl ∪ { w ∈ N(S1, excl) | w <= v2 }` rather than `{0 .. v2}`, preserving intermediate vertices `1 > min(S1)` needed to grow complement `S2 = {1, 2}`. Confirmed 100% optimal by the exhaustive oracle.
3. **`Audit-3-Check-2` — Post-Join `LSort` Schema Alignment Under Join Reordering**:
   - In non-aggregated `SELECT ... FROM a JOIN b ORDER BY ...`, `LSort` sits directly above `LJoin` and below `LProject`. Returning `(PhysicalPlan, Array[ColMeta])` from `lower_dphyp_cbo` ensures `LSort`, `LFilter`, `LAggregate`, and `LProject` always compile slots against the reordered physical child schema rather than the lexical logical schema.

## 3. Differential & Multi-Backend Verification Gates
- **QuickCheck Differential Fuzzing**: `150` randomized SQL queries verified `O3_DPhypCBO === O0_Baseline` across all 4 targets (`1,800` cumulative QuickCheck runs across `O1`–`O3` per `moon test --target all`).
- `moon fmt --check`: **PASS**
- `moon check --deny-warn --target all`: **PASS** (`0` warnings, `0` errors)
- `moon test --deny-warn --target all`: **PASS** (`20/20` on `wasm`, `wasm-gc`, `js`, `native`)

## 4. Verified Performance Improvement (`O2_Physical` -> `O3_DPhypCBO` — Mandate: ≥ 30%)

| Metric | `O2_Physical` | `O3_DPhypCBO` | Round 3 Reduction / Speedup | Cumulative vs `O0_Baseline` | ≥ 30% Gate |
| :--- | ---: | ---: | ---: | ---: | :---: |
| **`moon bench` (`native`, `scale=1`, 12 queries)** | 2.71 ms ± 18.2 µs | **1.25 ms ± 7.7 µs** | **-53.9% (2.17× faster)** | **-99.5% (205.4× faster)** | **PASS** |
| **`moon bench` (`wasm-gc`, `scale=1`, 12 queries)** | 2.20 ms ± 82.1 µs | **1.10 ms ± 51.7 µs** | **-50.0% (2.00× faster)** | **-99.6% (231.9× faster)** | **PASS** |
| **`scale=2` Total Operator/Tuple Work** | 68,401 | **36,254** | **-47.0% (1.89× less work)** | **-99.6% (269.9× less work)** | **PASS** |
| **`scale=2` Total Exec Latency (`native --release`)** | 5,241.0 µs | **2,237.3 µs** | **-57.3% (2.34× faster)** | **-99.8% (420.9× faster)** | **PASS** |
| **`Q08` 6-Way Bushy Join Exec (`scale=2`)** | 783.8 µs (`9,686` work) | **101.4 µs (`2,650` work)** | **-87.1% (7.73× faster)** | — | **PASS** |
| **`Q09` Skewed Rare-Box Join Exec (`scale=2`)** | 576.7 µs (`7,595` work) | **44.5 µs (`1,653` work)** | **-92.3% (13.0× faster)** | — | **PASS** |
