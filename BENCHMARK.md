# `sqlopt` — Reproducible Benchmark Report (`v1.5.0`: `O0_Baseline` → `O8_CompiledPipeline`)

Every optimization round in `sqlopt` is gated by three non-negotiable invariants:

1. **Bit-Exact Semantic Equivalence (`O_k === O0_Baseline`)**: Verified across the
   12 canonical TPC-H analytical queries, the 30-query generalized anti-overfit
   suite (`G01–G30`), the Round 10 feature/optimizer suites, and the randomized
   differential fuzzer across all 4 backends (`wasm`, `wasm-gc`, `js`, `native`).
   On this branch: `moon test --deny-warn --target native` → **248/248 PASS**.
2. **External SQL Oracle Conformance (`SQLite 3.45.1`)**: **180/180 (100%) PASS**
   on this branch (`12/12` TPC-H + `168/168` adversarial 3VL/NULL/outer-join/
   subquery/ordering/LIMIT/window/join/view/recursive-CTE queries) via
   [`scripts/sqlite_conformance.py`](scripts/sqlite_conformance.py) →
   [`CONFORMANCE.md`](CONFORMANCE.md). The `A97–A168` Round 10 extension is included.
3. **Deterministic Work Gate + Advisory Wall-Clock**: `scripts/genbench_gate.py`
   enforces `O7 === O0` bit-exact equivalence, `O8 === O7` deterministic
   `work`/`logical_work`, and work/logical regression tolerances. Wall-clock is
   **advisory** on shared machines (`--time-tol 0`); deterministic work/logical
   work are the hard gate.

> **Wall-clock advisory**: measurements below were taken on a shared 8-vCPU
> Linux container (`AMD EPYC 9K65 192-Core Processor`). Load conditions and
> full environment metadata are recorded in
> [`docs/audits/round_10_o8_bench.md`](docs/audits/round_10_o8_bench.md).
> Deterministic `work`/`logical_work` totals were verified identical across
> repeated runs. The historical ≥30% per-round wall-clock target was evaluated
> on the original dedicated environment and is not re-asserted as a hard gate
> here.

---

## 1. Environment & Reproduction Commands

- **Toolchain**: `moon 0.1.20261218` / `moonc v1.0.0-rc3+59b6157b9`
  (`--deny-warn` across `wasm`, `wasm-gc`, `js`, `native`)
- **Formal Prover**: `Why3 1.6.0` + `Z3 4.8.12`
- **External Oracle**: Python `3.12.3` stdlib `sqlite3` (**SQLite `3.45.1`**)
- **Node**: `v22.12.0` (WasmGC smoke / `moon bench --target wasm-gc`)
- **OS / CPU**: Linux x86_64 container, `AMD EPYC 9K65 192-Core Processor`,
  8 vCPUs (shared)
- **Quiet protocol**: `scripts/o8_bench.py --require-quiet` checks load average
  against `0.5 * cpu_count` (`4.00` on 8 vCPUs). On this container
  `/proc/loadavg` is container-scoped (lxcfs) while `os.getloadavg()` reports
  host-wide load; the script prefers `/proc/loadavg` (`--load-source auto`) and
  records both values.

```bash
# 1. Statistical wall-clock benchmarks (10-batch mean ± σ) on Native & Wasm-GC
moon bench --target native --release
moon bench --target wasm-gc --release

# 2. Scale=2 12-query TPC-H 9-level progression (O0..O8 work/logical/exec/plan)
moon run cmd/main --target native --release

# 3. Quiet-machine O7/O8 interleaved per-query median (reps=15, warmup=2, 5 runs)
python3 scripts/o8_bench.py --require-quiet

# 4. Generalized anti-overfit gate (G01–G30, SF=50; O7===O0, O8===O7 work)
python3 scripts/genbench_gate.py

# 5. Full native test suite + external SQLite differential conformance
moon test --deny-warn --target native
moon build cmd/main --target native --release
python3 scripts/sqlite_conformance.py --levels O0,O7,O8
```

---

## 2. Multi-Round `moon bench` Progression (`scale=1`, `1,040` Base Rows, 12-Query Skewed TPC-H Suite)

Representative quiet runs: native at loadavg `0.85 → 1.24`, wasm-gc at loadavg
`2.33 → 1.91` (container-scoped `/proc/loadavg`). Both targets:
`Total tests: 25, passed: 25, failed: 0`.

| Round | Optimization Level | Key Techniques Added | `native` (`mean ± σ`) | vs Prev (`native`) | `wasm-gc` (`mean ± σ`) | vs Prev (`wasm-gc`) |
| :---: | :--- | :--- | ---: | :---: | ---: | :---: |
| **0** | `O0_Baseline` | Unoptimized lexical `NestedLoopJoin`, full-width row scan (reference oracle) | `84.26 ms ± 494.40 µs` | baseline | `88.73 ms ± 4.13 ms` | baseline |
| **1** | `O1_Rewrite` | Constant folding, `EXISTS`/`IN`/`NOT EXISTS`/safe-`NOT IN` unnesting, 6-state `NullAbs` `LEFT->INNER` promotion, transitive closure, pushdown, column pruning | `17.71 ms ± 268.63 µs` | **-79.0% (4.76×)** | `15.77 ms ± 694.90 µs` | **-82.2% (5.63×)** |
| **2** | `O2_Physical` | Composite equi-join extraction, canonical cross-type `Int`/`Float` hashing, smaller-build `PHashJoin` + streaming `Semi`/`Anti` hash joins | `1.10 ms ± 49.14 µs` | **-93.8% (16.10×)** | `811.65 µs ± 26.43 µs` | **-94.9% (19.43×)** |
| **3** | `O3_DPhypCBO` | Zero-sort columnar MCV + 16-bucket equi-depth histograms, `DPhyp` hypergraph bushy join enumerator, `Semi`/`Anti` cluster pushdown, Bloom64/min-max runtime filters | `486.70 µs ± 2.71 µs` | **-55.8% (2.26×)** | `402.99 µs ± 18.16 µs` | **-50.3% (2.01×)** |
| **4** | `O4_Cascades` | Columbia/Cascades top-down `Memo`, `OrderSpec` propagation (`RangeScan` → galloping `PMergeJoin` → `PStreamAggregate` → `PSort` elision), Top-K `limit_hint`, Z3-proved B&B pruning | `294.56 µs ± 6.90 µs` | **-39.5% (1.65×)** | `248.29 µs ± 5.59 µs` | **-38.4% (1.62×)** |
| **5** | `O5_Vectorized` | `#valtype` flat-array Memo Arena, carry-rippling `(sub - nb) & nb` bitmask `DPhyp`, 64-bit SWAR validity bitmaps, sorted dictionary `StrCol`, zero-boxing columnar joins & agg | `78.29 µs ± 3.94 µs` | **-73.4% (3.76×)** | `53.53 µs ± 215.55 ns` | **-78.4% (4.64×)** |
| **6** | `O6_LateMat` | `SelBatch` late materialization, 64-row ZoneMaps/Bloom synopses, $O(1)$ `ClusteredCSR` index joins, generalized `FAffineMul`, dead-slot pruning & direct-address hashing | `53.91 µs ± 1.49 µs` | **-31.1% (1.45×)** | `39.42 µs ± 890.37 ns` | **-26.4% (1.36×)** |
| **7** | `O7_HolisticFusion` | Data-free `HolisticProgram` IR, `ColIndex` `LProbePK`, adaptive on-demand `UnclusteredCSR`, sorted-dict `PStrCmp`, zero-alloc bitmask rewrite, `GUniqueDirect`/`GStrDictDirect`, unboxed `HAVING`/Top-K | `28.93 µs ± 796.32 ns` | **-46.3% (1.86×)** | `22.81 µs ± 199.25 ns` | **-42.1% (1.73×)** |
| **8** | `O8_CompiledPipeline` | Flat compiled `CPred`/`CStep` pipeline with `bind_cpred` fallback to O7; same deterministic work as O7 | `28.98 µs ± 70.04 ns` | **+0.2% (1.00×)** | `22.75 µs ± 97.40 ns` | **-0.3% (1.00×)** |
| **Total** | **`O0` → `O7`** | **All 8 Tiers Verified (`O0 === ... === O7`)** | **`84.26 ms` → `28.93 µs`** | **`2,912.5×` faster** | **`88.73 ms` → `22.81 µs`** | **`3,890.0×` faster** |
| **Total** | **`O0` → `O8`** | **Compiled Pipeline Parity (`O8 === O7` work/logical)** | **`84.26 ms` → `28.98 µs`** | **`2,907.5×` faster** | **`88.73 ms` → `22.75 µs`** | **`3,900.2×` faster** |

### Larger Scale Factors (`SF=20`, `SF=50`) & End-to-End (`parse + bind + plan + exec`)

| Benchmark (`sqlopt_bench_test.mbt`) | `O6_LateMat` | `O7_HolisticFusion` | `O8_CompiledPipeline` | `O6 → O7` | `O7 → O8` |
| :--- | ---: | ---: | ---: | :---: | :---: |
| **12-Query Suite (`scale=20`, `native`)** | `590.68 µs ± 11.59 µs` | `249.12 µs ± 4.20 µs` | `196.44 µs ± 2.12 µs` | **-57.8% (2.37×)** | **-21.1% (1.27×)** |
| **12-Query Suite (`scale=20`, `wasm-gc`)** | `465.54 µs ± 21.06 µs` | `264.94 µs ± 23.26 µs` | `226.37 µs ± 7.91 µs` | **-43.1% (1.76×)** | **-14.6% (1.17×)** |
| **12-Query Suite (`scale=50`, `native`)** | `1.73 ms ± 306.13 µs` (min `1.50 ms`) | `741.05 µs ± 8.44 µs` | `637.45 µs ± 2.21 µs` | **-57.2% (2.33×)** | **-14.0% (1.16×)** |
| **12-Query Suite (`scale=50`, `wasm-gc`)** | `1.35 ms ± 13.96 µs` | `796.73 µs ± 2.74 µs` | `716.41 µs ± 1.76 µs` | **-41.0% (1.69×)** | **-10.1% (1.11×)** |
| **End-to-End `parse+bind+plan+exec` (`scale=1`, `native`)** | `450.91 µs ± 15.83 µs` | `308.84 µs ± 6.36 µs` | `312.01 µs ± 17.21 µs` | **-31.5% (1.46×)** | **+1.0% (0.99×)** |
| **End-to-End `parse+bind+plan+exec` (`scale=1`, `wasm-gc`)** | `384.44 µs ± 14.67 µs` | `276.82 µs ± 9.21 µs` | `277.18 µs ± 9.31 µs` | **-28.0% (1.39×)** | **+0.1% (1.00×)** |

### Generalized 30-Query Suite (`G01–G30`, `moon bench`)

| Benchmark (`sqlopt_genbench_test.mbt`) | `native` (`mean ± σ`) | `wasm-gc` (`mean ± σ`) |
| :--- | ---: | ---: |
| Generic 30-query exec (`scale=20`) | `27.57 ms ± 2.30 ms` | `45.41 ms ± 8.15 ms` |
| Generic 30-query exec (`scale=50`) | `107.87 ms ± 11.41 ms` | `115.04 ms ± 18.44 ms` |
| Generic 30-query planner (`scale=50`) | `175.23 µs ± 5.30 µs` | `170.36 µs ± 32.93 µs` |

---

## 3. Optimizer / Planner Throughput (`O4_Cascades` → `O5_Vectorized` → `O7_HolisticFusion` → `O8_CompiledPipeline`)

| Benchmark (`sqlopt_bench_test.mbt`) | `O4_Cascades` (`Map-Memo`) | `O5_Vectorized` (`Valtype-Arena`) | `O7_HolisticFusion` | `O8_CompiledPipeline` | `O5 → O7` | `O4 → O7` |
| :--- | ---: | ---: | ---: | ---: | :---: | :---: |
| **12-Query Planner (`native`)** | `464.72 µs ± 3.98 µs` | `228.15 µs ± 3.91 µs` | **`136.86 µs ± 3.53 µs`** | `142.29 µs ± 6.44 µs` | **-40.0% (1.67×)** | **-70.6% (3.40×)** |
| **12-Query Planner (`wasm-gc`)** | `353.11 µs ± 10.75 µs` | `168.74 µs ± 2.16 µs` | **`100.17 µs ± 3.83 µs`** | `97.67 µs ± 1.84 µs` | **-40.6% (1.68×)** | **-71.6% (3.53×)** |

---

## 4. `scale=2` Analytical Workload Progression (`2,050` Base Rows Across 7 Skewed TPC-H Tables; `30 + 1,010 * s`)

Quiet run (loadavg `3.54 → 3.34`). Work/logical work were identical across two
independent runs (`WORK_LOGICAL_IDENTICAL`).

| Optimization Level | Total Operator / SWAR Work | vs Prev Work | Logical Work (Uniform Tuple Ops) | Total Exec Time (`µs`) | vs Prev Exec | Total Plan Time (`µs`) |
| :--- | ---: | :---: | ---: | ---: | :---: | ---: |
| `O0_Baseline` | `9,784,111` | baseline | `4,676,658` | `315,839.4` | baseline | `128.2` |
| `O1_Rewrite` | `2,944,044` | **-69.9%** | `1,466,559` | `62,846.3` | **-80.1%** | `99.8` |
| `O2_Physical` | `68,407` | **-97.7%** | `39,583` | `2,006.3` | **-96.8%** | `68.4` |
| `O3_DPhypCBO` | `36,260` | **-47.0%** | `23,663` | `870.6` | **-56.6%** | `198.8` |
| `O4_Cascades` | `21,557` | **-40.5%** | `13,782` | `558.6` | **-35.8%** | `452.7` |
| `O5_Vectorized` | `520` | **-97.6%** | `13,291` | `103.9` | **-81.4%** | `215.2` |
| `O6_LateMat` | `359` | **-31.0%** | `13,678` | `74.7` | **-28.1%** | `213.8` |
| `O7_HolisticFusion` | **`101`** | **-71.9%** | **`4,576`** | **`40.7`** | **-45.5%** | **`134.8`** |
| `O8_CompiledPipeline` | **`101`** | **-0.0%** | **`4,576`** | **`37.7`** | **-7.2%** | **`133.5`** |

Cumulative `O0_Baseline` → `O7_HolisticFusion` (`scale=2`): **`7,768.1×` faster**
(**`96,872.4×` less operator work**, **`1,022.0×` less uniform logical tuple
work**, and `-36.9%` planner time vs `O6`). `O8_CompiledPipeline` matches `O7`
deterministic work/logical work exactly (`101` / `4,576`) with `-7.2%` exec and
`-1.0%` plan time.

### Per-Query `scale=2` Breakdown (`Q01`–`Q12`, `O7_HolisticFusion` vs `O8_CompiledPipeline`)

| Query | Analytical Pattern | Rows Out | `O7` Work | `O8` Work | `O7` Logical | `O8` Logical | `O7` Exec (`µs`) | `O8` Exec (`µs`) |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **Q01** | 3-Way Star Join + Top-K Revenue (`TPC-H Q3`) | 10 | 6 | **6** | 304 | **304** | 5.2 | **4.9** |
| **Q02** | 5-Way Fact-First Snowflake Reorder (`TPC-H Q5`) | 4 | 9 | **9** | 175 | **175** | 2.8 | **2.8** |
| **Q03** | Correlated `EXISTS` Semi-CSR (`TPC-H Q4`) | 5 | 17 | **17** | 1,118 | **1,118** | 3.5 | **3.5** |
| **Q04** | Correlated `NOT EXISTS` Anti-Offsets (`TPC-H Q22`) | 5 | 7 | **7** | 337 | **337** | 1.6 | **1.6** |
| **Q05** | Uncorrelated `IN` Subquery + Skewed Quantity | 15 | 6 | **6** | 291 | **291** | 2.6 | **2.6** |
| **Q06** | Collapsed `LEFT JOIN` `DirFilter` + `COUNT(col)` | 5 | 18 | **18** | 1,036 | **1,036** | 2.0 | **1.9** |
| **Q07** | Point Customer Filter + Hoisted CSR Probe | 20 | 10 | **10** | 540 | **540** | 6.9 | **4.5** |
| **Q08** | 6-Way Cyclic Bushy Join + MCV Skew (`TPC-H Q8`) | 4 | 6 | **6** | 319 | **319** | 4.4 | **4.3** |
| **Q09** | Rare-Container MCV Skew (`p_container = 'RARE_BOX'`) | 4 | 5 | **5** | 98 | **98** | 2.1 | **1.9** |
| **Q10** | Clustered `RangeScan` + `LProbeCSR` + Top-15 | 15 | 3 | **3** | 96 | **96** | 1.7 | **1.7** |
| **Q11** | Implicit Cross-Syntax Join + `CASE` + `HAVING` | 5 | 7 | **7** | 34 | **34** | 1.7 | **1.7** |
| **Q12** | Nullable Tax `COALESCE` + Return-Flag Skew | 5 | 7 | **7** | 228 | **228** | 6.2 | **6.3** |
| **Sum** | **All 12 Canonical Queries (`O0 === O7 === O8 === SQLite`)** | **97** | **101** | **101** | **4,576** | **4,576** | **40.7** | **37.7** |

---

## 5. Quiet-Machine O7/O8 Interleaved Per-Query Median (`scripts/o8_bench.py`)

Protocol: `scale=2`, `reps=15`, `warmup=2`, 5 process runs, per-query median of
medians; O7/O8 execution order alternates by rep parity; plan timing is
interleaved `optimize_bound` per-query median. Run 1: loadavg `1.97`
(container-scoped `/proc/loadavg`), quiet check **pass**. Every query reports
`exact_match=true` and `O7 work/logical == O8 work/logical`.

| Query | O7 Exec (us) | O8 Exec (us) | Speedup | O7 Plan (us) | O8 Plan (us) | O7 Work | O8 Work | O7 Logical | O8 Logical | Holistic | Exact |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :---: | :---: |
| G01 | 41.9 | 42.8 | 0.98x | 1.3 | 1.3 | 1,583 | 1,583 | 1,115 | 1,115 | no | yes |
| G02 | 25.7 | 26.0 | 0.99x | 2.6 | 2.6 | 17 | 17 | 857 | 857 | yes | yes |
| G03 | 53.0 | 52.6 | 1.01x | 8.9 | 8.9 | 404 | 404 | 1,827 | 1,827 | yes | yes |
| G04 | 14.7 | 14.8 | 0.99x | 6.6 | 6.6 | 23 | 23 | 1,517 | 1,517 | yes | yes |
| G05 | 63.9 | 64.1 | 1.00x | 11.9 | 11.9 | 81 | 81 | 6,661 | 6,661 | yes | yes |
| G06 | 2.0 | 2.1 | 0.99x | 6.8 | 6.8 | 7 | 7 | 178 | 178 | yes | yes |
| G07 | 14.6 | 14.7 | 1.00x | 3.6 | 3.6 | 253 | 253 | 918 | 918 | no | yes |
| G08 | 1.2 | 1.2 | 0.98x | 5.1 | 5.1 | 7 | 7 | 166 | 166 | yes | yes |
| G09 | 3.2 | 3.2 | 1.00x | 6.0 | 6.0 | 7 | 7 | 417 | 417 | yes | yes |
| G10 | 44.1 | 44.6 | 0.99x | 3.7 | 3.8 | 490 | 490 | 544 | 544 | yes | yes |
| G11 | 10.2 | 10.3 | 0.99x | 1.9 | 1.8 | 9 | 9 | 340 | 340 | yes | yes |
| G12 | 8.3 | 8.3 | 1.00x | 7.3 | 7.2 | 25 | 25 | 1,148 | 1,148 | no | yes |
| G13 | 8.4 | 8.4 | 1.00x | 6.5 | 6.5 | 200 | 200 | 305 | 305 | no | yes |
| G14 | 194.2 | 193.9 | 1.00x | 1.8 | 1.8 | 3,340 | 3,340 | 1,200 | 1,200 | no | yes |
| G15 | 23.3 | 21.9 | 1.06x | 5.4 | 5.5 | 23 | 23 | 1,251 | 1,251 | yes | yes |
| G16 | 24.1 | 24.2 | 1.00x | 4.1 | 4.1 | 723 | 723 | 460 | 460 | no | yes |
| G17 | 30.9 | 30.7 | 1.00x | 5.5 | 5.5 | 401 | 401 | 1,279 | 1,279 | no | yes |
| G18 | 21.2 | 21.1 | 1.00x | 3.3 | 3.3 | 232 | 232 | 2,582 | 2,582 | no | yes |
| G19 | 55.5 | 49.3 | 1.12x | 9.8 | 9.8 | 30 | 30 | 3,447 | 3,447 | yes | yes |
| G20 | 21.2 | 21.2 | 1.00x | 8.3 | 8.3 | 170 | 170 | 451 | 451 | yes | yes |
| **Total** | **661.7** | **655.6** | **1.01x** | **110.3** | **110.2** | **8,025** | **8,025** | **26,663** | **26,663** | **12/20** | **yes** |

- **Fallback queries** (`holistic=no`, 8/20): `G01`, `G07`, `G12`, `G13`, `G14`,
  `G16`, `G17`, `G18`; their O8 speedup is `~1.00x` as expected (O8 falls back
  to the O7 interpreter path), and they remain in the measurement.
- **Reproducibility**: run 2 (loadavg `3.33`, quiet check pass) reported total
  O7 `657.2 µs`, O8 `650.0 µs` (`1.01x`), work `8,025 / 8,025`, logical
  `26,663 / 26,663`, `work_equal=true`, `exact_match=true` — identical
  deterministic totals.

---

## 6. Generalized Anti-Overfit Suite (`G01–G30`, `SF=50`)

`python3 scripts/genbench_gate.py` (30-query suite, `O7_HolisticFusion`, `SF=50`):

```text
[PASS] GENBENCH_EQ:PASS scale=2 queries=30 o0_work=4948107 o7_work=28498 o8_work=28498 o0_logical=2319805 o7_logical=39406 o8_logical=39406
[PASS] O8_CompiledPipeline work == O7 work (694353 / 810471); per-query work/logical_work/rows match on 30 queries
- Total Work: 694353 -> 694353 (+0.0%)
- Logical Work: 810471 -> 810471 (+0.0%)
- Exec (us, min of 5): 102455.5 -> 104335.4 (+1.8%)
- Plan (us, min of 5): 219.3 -> 234.6 (+6.9%)
- HolisticProgram coverage: 14/30 -> 14/30
[PASS] anti-overfit gate passed (equivalence + deterministic work/logical within tolerance)
```

### Deterministic Work (`--genbench`, native `--release`)

| Scale | `O7` Total Work | `O8` Total Work | `O7` Logical Work | `O8` Logical Work | HolisticProgram Coverage |
| ---: | ---: | ---: | ---: | ---: | :---: |
| `SF=2` | `28,498` | `28,498` | `39,406` | `39,406` | 14/30 |
| `SF=20` | `278,712` | `278,712` | `330,103` | `330,103` | 14/30 |
| `SF=50` | **`694,353`** | **`694,353`** | **`810,471`** | **`810,471`** | **14/30** |

`O0_Baseline` at `SF=2`: Work `4,948,107`, Logical Work `2,319,805`
(`O7` is `-99.4%` work / `-98.3%` logical work vs `O0` on the generalized
suite).

### Per-Query `SF=50` Baseline (`O7_HolisticFusion`; `O8` work/logical identical)

Per-query `Exec` is the min of 5 process runs from the gate run; the gate's
total exec min of 5 is `104,335.4 µs` (not the sum of per-query mins).
Work/logical work are deterministic.

| Query | Work | Logical | Exec (µs, min of 5) | Holistic |
| :--- | ---: | ---: | ---: | :---: |
| G01 | 54,055 | 43,638 | 1,507.4 | no |
| G02 | 330 | 20,909 | 595.8 | yes |
| G03 | 10,383 | 46,445 | 1,303.6 | yes |
| G04 | 443 | 36,060 | 333.3 | yes |
| G05 | 100 | 6,482 | 182.5 | yes |
| G06 | 64 | 4,426 | 47.6 | yes |
| G07 | 5,474 | 21,626 | 290.9 | no |
| G08 | 57 | 3,337 | 8.0 | yes |
| G09 | 118 | 10,372 | 68.3 | yes |
| G10 | 12,214 | 13,600 | 1,155.4 | yes |
| G11 | 129 | 8,020 | 215.5 | yes |
| G12 | 379 | 27,842 | 174.1 | no |
| G13 | 3,076 | 5,246 | 88.8 | no |
| G14 | 83,617 | 30,000 | 67,468.6 | no |
| G15 | 500 | 31,911 | 470.9 | yes |
| G16 | 18,065 | 13,631 | 580.8 | no |
| G17 | 10,189 | 31,929 | 940.7 | no |
| G18 | 6,401 | 60,649 | 783.1 | no |
| G19 | 658 | 85,835 | 1,329.3 | yes |
| G20 | 4,142 | 10,409 | 518.8 | yes |
| G21 | 81,816 | 52,481 | 3,598.8 | no |
| G22 | 115,707 | 52,198 | 5,093.0 | no |
| G23 | 118,730 | 65,646 | 11,495.6 | no |
| G24 | 42,128 | 21,879 | 1,459.1 | no |
| G25 | 15,912 | 7,925 | 1,074.2 | no |
| G26 | 50 | 3,079 | 14.1 | yes |
| G27 | 3,131 | 4,019 | 283.9 | no |
| G28 | 221 | 4,000 | 22.9 | yes |
| G29 | 4,497 | 29,137 | 442.7 | no |
| G30 | 101,767 | 57,740 | 2,787.8 | no |
| **Sum** | **694,353** | **810,471** | — | **14/30** |

---

## 7. WasmGC Bundle Size (`raw` / `gzip -9`)

| Artifact | Raw bytes | Gzip -9 bytes | SHA256 |
| :--- | ---: | ---: | :--- |
| Fresh `web_api` wasm-gc release + `moon-wasm-opt -Oz --strip-debug --strip-producers` (checked-in `web/sqlopt_engine.wasm`) | **596,650** (`582.7 KiB`) | **209,928** (`205.0 KiB`) | `c21010ec1f230f6bfcc33993464a7c688e3963863c9e36b73a4d2efb9f6d08f9` |

The checked-in `web/sqlopt_engine.wasm` is rebuilt from the final Round 10
`web_api` sources and passes the Node 22 WasmGC smoke test (12 presets, 9 tiers,
19 feature queries, recursive CTE + view/INSERT SELECT).

---

## 8. Verification Summary

- `moon fmt` / `moon check --deny-warn --target native`: **PASS** (0 warnings,
  0 errors)
- `moon test --deny-warn --target native`: **248/248 PASS** (includes 6 new
  `o8 bench` tests in `sqlopt_round10_o8_bench_test.mbt`)
- `moon bench --target native --release`: **25/25 PASS**
- `moon bench --target wasm-gc --release`: **25/25 PASS**
- `python3 scripts/genbench_gate.py`: **PASS** (`O7 === O0`, `O8 === O7` work,
  deterministic work/logical within tolerance)
- `python3 scripts/o8_bench.py --self-test`: **PASS**
- `python3 scripts/sqlite_conformance.py --levels O0,O7,O8`: **180/180 PASS**
  (TPC-H 12/12, Adversarial 168/168)

---

## 9. Deep Audit Trail (`docs/audits/`)

- [`round_0_baseline.md`](docs/audits/round_0_baseline.md) — Baseline SQL engine, ANSI 3VL oracle & `Audit-0-Bug-1` (`String::lexical_compare`)
- [`round_1_rewrite.md`](docs/audits/round_1_rewrite.md) — Algebraic rewriter, `NullAbs` & `Audit-1-Bug-1`/`Bug-2` (`HAVING 1=0` scalar agg & grandparent correlation)
- [`round_2_physical.md`](docs/audits/round_2_physical.md) — Physical hash/merge operators & `Audit-2-Bug-1`/`Bug-2` (cross-type `Int`/`Float` hash & `DESC NULLS FIRST`)
- [`round_3_dphyp_cbo.md`](docs/audits/round_3_dphyp_cbo.md) — MCV/Histograms, `DPhyp` Catalan optimality proof & runtime filters
- [`round_4_cascades.md`](docs/audits/round_4_cascades.md) — Columbia/Cascades `Memo`, galloping `PMergeJoin`, Top-K `limit_hint` & `Audit-4-Bug-1` (shared `Memo` reuse)
- [`round_5_vectorized.md`](docs/audits/round_5_vectorized.md) — `#valtype` Arena, 64-bit SWAR columnar engine, `moon prove` (`9/9` Z3 goals) & `Audit-5-Bug-1` (`LEFT JOIN` `-1` sentinel)
- [`round_6_latemat_csr.md`](docs/audits/round_6_latemat_csr.md) — `SelBatch` late materialization, 64-row ZoneMaps, `ClusteredCSR`, dead-slot pruning & direct-address hashing
- [`round_7_holistic_fusion.md`](docs/audits/round_7_holistic_fusion.md) — Data-free `HolisticProgram` IR, bitmask arena planner, fused push pipeline, `13/13` Z3 proofs & inner-loop tightening
- [`round_8_holistic_boost.md`](docs/audits/round_8_holistic_boost.md) — Round 8 `v1.3.0`: `ColIndex` `LProbePK`, adaptive `UnclusteredCSR`, sorted `StrCol`, zero-sort `ANALYZE`, `70/70` Z3 proofs, `477 KB` zero-glue WasmGC, and `48/48` SQLite 3.45.1 conformance
- [`round_10_o8_bench.md`](docs/audits/round_10_o8_bench.md) — Round 10 `v1.5.0`: quiet-machine O8 re-measurement, O7/O8 interleaved per-query median, 9-level progression, genbench gate, WasmGC size, environment/load metadata & deviations
- [`round_10_backend_audit.md`](docs/audits/round_10_backend_audit.md) — Round 10 cross-backend & packaging audit
- [`round_10_ci_update.md`](docs/audits/round_10_ci_update.md) — Round 10 CI gate update
- [`round_10_review_a.md`](docs/audits/round_10_review_a.md) — Round 10 cross-review A (SQL surface)
- [`round_10_review_b.md`](docs/audits/round_10_review_b.md) — Round 10 cross-review B (optimizer/executor/proofs)
- [`release-0.15.0-checklist.md`](docs/release-0.15.0-checklist.md) — Round 10 release checklist
- [`walkthrough.md`](docs/walkthrough.md) — Round 10 technical walkthrough
- [`final_acceptance_audit.md`](docs/audits/final_acceptance_audit.md) — Final `v1.3.0` release & Hackathon acceptance checklist
