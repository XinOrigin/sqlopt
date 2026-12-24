# Round 10 Audit — Quiet-Machine O8 Re-Measurement & Benchmark Report (`v1.5.0`)

## 1. Scope & Environment

- **Issue / contract**: `R10-W3-05` (verification contract §R10-W3-05, §4) and
  optimizer contract §8 `R10-7` (quiet machine, O7/O8 interleaved, per-query
  median).
- **Branch**: `round10/o8-bench`, based on `round10/integration` @ `c8d59cf`
  (Wave 1 features + Wave 2 optimizer rules/fixes).
- **Toolchain**: `moon 0.1.20261218`, `moonc v1.0.0-rc3+59b6157b9`,
  Node `v22.12.0`, Python `3.12.3`, SQLite `3.45.1`, Z3 `4.8.12`.
- **Machine**: Linux x86_64 container, `AMD EPYC 9K65 192-Core Processor`,
  8 vCPUs, shared with other agents/builds.
- **Measured binary**: `_build/native/release/build/cmd/main/main.exe`,
  SHA256 `1939f7aff50ae9afcb8734adc020fdcb765e6efc347bc43d4ecfc978e14b489e`
  (built from this branch's working tree; base commit `c8d59cf`).
- **Wall-clock policy**: wall-clock is **advisory** on this shared machine
  (`scripts/genbench_gate.py --time-tol 0`); deterministic `work` /
  `logical_work` are the hard gate. Every wall-clock table below records the
  load conditions; deterministic work/logical totals were verified identical
  across repeated runs.

### Quiet-machine protocol

`scripts/o8_bench.py --require-quiet` checks load average against
`0.5 * cpu_count` (`4.00` on 8 vCPUs) before running. On this Linux container
`/proc/loadavg` is container-scoped (lxcfs), while `os.getloadavg()` goes
through libc `sysinfo()` and reports host-wide load (observed `17–21` while the
container itself was idle at `~2`). The script therefore defaults to
`--load-source auto`, which prefers `/proc/loadavg` and falls back to
`os.getloadavg()`; both values are recorded in the JSON/report metadata.
This is a documented deviation from the literal `os.getloadavg()[0]` wording
in optimizer contract §8.2 C, required to make the quiet check meaningful in a
shared container.

- O8 interleaved run 1: loadavg `1.97` (`proc`), host `17.48`; quiet check
  **pass**.
- O8 interleaved run 2: loadavg `3.33` (`proc`); quiet check **pass**.
- 9-level progression quiet run: loadavg `3.54 → 3.34` (`proc`).
- `genbench_gate.py` quiet run: loadavg `3.54 → 3.34` (`proc`).
- `moon bench` native representative run: loadavg `0.85 → 1.24` (`proc`).
- `moon bench` wasm-gc representative run: loadavg `2.33 → 1.91` (`proc`).

## 2. Commands & Results

### 2.1 9-Level Progression (`moon run cmd/main --target native --release`)

`scale=2`, 12-query skewed TPC-H suite, `2,050` base rows. Work/logical work
were identical across two independent runs (`WORK_LOGICAL_IDENTICAL`); the
table below is the quiet run.

| Level | Total Work | vs Prev Work | Logical Work | Exec (us) | vs Prev Exec | Plan (us) |
| :--- | ---: | :---: | ---: | ---: | :---: | ---: |
| `O0_Baseline` | 9,784,111 | baseline | 4,676,658 | 315,839.4 | baseline | 128.2 |
| `O1_Rewrite` | 2,944,044 | **-69.9%** | 1,466,559 | 62,846.3 | **-80.1%** | 99.8 |
| `O2_Physical` | 68,407 | **-97.7%** | 39,583 | 2,006.3 | **-96.8%** | 68.4 |
| `O3_DPhypCBO` | 36,260 | **-47.0%** | 23,663 | 870.6 | **-56.6%** | 198.8 |
| `O4_Cascades` | 21,557 | **-40.5%** | 13,782 | 558.6 | **-35.8%** | 452.7 |
| `O5_Vectorized` | 520 | **-97.6%** | 13,291 | 103.9 | **-81.4%** | 215.2 |
| `O6_LateMat` | 359 | **-31.0%** | 13,678 | 74.7 | **-28.1%** | 213.8 |
| `O7_HolisticFusion` | 101 | **-71.9%** | 4,576 | 40.7 | **-45.5%** | 134.8 |
| `O8_CompiledPipeline` | **101** | **-0.0%** | **4,576** | **37.7** | **-7.2%** | **133.5** |

- Cumulative `O0 → O7`: `7,768.1×` faster (`96,872.4×` less work,
  `-36.9%` planner time vs `O6`).
- **O8 vs O7**: `work 101 == 101`, `logical_work 4,576 == 4,576`,
  exec `37.7 µs` vs `40.7 µs` (`-7.2%`), plan `133.5 µs` vs `134.8 µs`
  (`-1.0%`). O8 is bit-exact equivalent to O0/O7 on all 12 queries.

Per-query `O7` vs `O8` (`scale=2`, quiet run):

| Query | O7 Work | O8 Work | O7 Logical | O8 Logical | O7 Exec (us) | O8 Exec (us) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| Q01 | 6 | 6 | 304 | 304 | 5.2 | 4.9 |
| Q02 | 9 | 9 | 175 | 175 | 2.8 | 2.8 |
| Q03 | 17 | 17 | 1,118 | 1,118 | 3.5 | 3.5 |
| Q04 | 7 | 7 | 337 | 337 | 1.6 | 1.6 |
| Q05 | 6 | 6 | 291 | 291 | 2.6 | 2.6 |
| Q06 | 18 | 18 | 1,036 | 1,036 | 2.0 | 1.9 |
| Q07 | 10 | 10 | 540 | 540 | 6.9 | 4.5 |
| Q08 | 6 | 6 | 319 | 319 | 4.4 | 4.3 |
| Q09 | 5 | 5 | 98 | 98 | 2.1 | 1.9 |
| Q10 | 3 | 3 | 96 | 96 | 1.7 | 1.7 |
| Q11 | 7 | 7 | 34 | 34 | 1.7 | 1.7 |
| Q12 | 7 | 7 | 228 | 228 | 6.2 | 6.3 |
| **Sum** | **101** | **101** | **4,576** | **4,576** | **40.7** | **37.7** |

### 2.2 Generalized Anti-Overfit Gate (`python3 scripts/genbench_gate.py`, scale=50)

```text
[PASS] GENBENCH_EQ:PASS scale=2 queries=20 o0_work=4429162 o7_work=8025 o8_work=8025 o0_logical=2063267 o7_logical=26663 o8_logical=26663
[PASS] O8_CompiledPipeline work == O7 work (210394 / 512367)
- Total Work: 210394 -> 210394 (+0.0%)
- Logical Work: 512367 -> 512367 (+0.0%)
- Exec (us, min of 5): 77628.5 -> 70734.8 (-8.9%)
- Plan (us, min of 5): 163.1 -> 172.8 (+5.9%)
- HolisticProgram coverage: 12/20 -> 12/20
[PASS] anti-overfit gate passed (equivalence + deterministic work/logical within tolerance)
```

- `O7 === O0` bit-exact on all 20 generalized queries at `scale=2`.
- `O8` deterministic work/logical work equals `O7` on all 20 queries
  (`210,394` / `512,367` at `SF=50`); every per-query `work`/`logical_work`
  delta is `+0.0%` against the checked-in baseline.
- **30-query note**: base `c8d59cf` contains `G01–G20` only. `G21–G30`
  (`R10-W3-04`) is a separate Wave 3 workstream not present in this branch;
  the 30-query total must be refreshed after `R10-W3-04` is integrated.

### 2.3 O8 Interleaved Per-Query Median (`scripts/o8_bench.py --require-quiet`)

`scale=2`, `reps=15`, `warmup=2`, 5 process runs, per-query median of
medians; O7/O8 execution order alternates by rep parity. Run 1 (loadavg
`1.97`, quiet check pass):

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

- `work_equal=true`, `exact_match=true` for all 20 queries; O7/O8 work and
  logical work are identical per query.
- Fallback queries (`holistic=no`, 8/20): `G01`, `G07`, `G12`, `G13`, `G14`,
  `G16`, `G17`, `G18`; their O8 speedup is `~1.00x` as expected (O8 falls back
  to the O7 interpreter path), and they are still measured and reported.
- Run 2 (loadavg `3.33`, quiet check pass): total O7 `657.2 µs`, O8
  `650.0 µs` (`1.01x`), work `8,025 / 8,025`, logical `26,663 / 26,663`,
  `work_equal=true`, `exact_match=true` — deterministic totals identical to
  run 1.

### 2.4 `moon bench` (`native` and `wasm-gc`, `--release`)

Two runs per target were performed; the representative quiet run is shown
(native run 2 at loadavg `0.85 → 1.24`; wasm-gc run 1 at loadavg
`2.33 → 1.91`). Wall-clock is advisory.

| Benchmark (`moon bench`) | `native` (`mean ± σ`) | `wasm-gc` (`mean ± σ`) |
| :--- | ---: | ---: |
| Generic 20-query exec (`scale=20`) | `17.52 ms ± 1.83 ms` | `13.02 ms ± 194.89 µs` |
| Generic 20-query exec (`scale=50`) | `83.35 ms ± 1.62 ms` | `65.39 ms ± 2.21 ms` |
| Generic 20-query planner (`scale=50`) | `125.28 µs ± 1.07 µs` | `90.69 µs ± 777.14 ns` |
| 12-query `O0_Baseline` (`scale=1`) | `84.26 ms ± 494.40 µs` | `88.73 ms ± 4.13 ms` |
| 12-query `O1_Rewrite` (`scale=1`) | `17.71 ms ± 268.63 µs` | `15.77 ms ± 694.90 µs` |
| 12-query `O2_Physical` (`scale=1`) | `1.10 ms ± 49.14 µs` | `811.65 µs ± 26.43 µs` |
| 12-query `O3_DPhypCBO` (`scale=1`) | `486.70 µs ± 2.71 µs` | `402.99 µs ± 18.16 µs` |
| 12-query `O4_Cascades` (`scale=1`) | `294.56 µs ± 6.90 µs` | `248.29 µs ± 5.59 µs` |
| 12-query `O5_Vectorized` (`scale=1`) | `78.29 µs ± 3.94 µs` | `53.53 µs ± 215.55 ns` |
| 12-query `O6_LateMat` (`scale=1`) | `53.91 µs ± 1.49 µs` | `39.42 µs ± 890.37 ns` |
| 12-query `O7_HolisticFusion` (`scale=1`) | `28.93 µs ± 796.32 ns` | `22.81 µs ± 199.25 ns` |
| 12-query `O8_CompiledPipeline` (`scale=1`) | `28.98 µs ± 70.04 ns` | `22.75 µs ± 97.40 ns` |
| 12-query planner `O4_Cascades` | `464.72 µs ± 3.98 µs` | `353.11 µs ± 10.75 µs` |
| 12-query planner `O5_Vectorized` | `228.15 µs ± 3.91 µs` | `168.74 µs ± 2.16 µs` |
| 12-query planner `O7_HolisticFusion` | `136.86 µs ± 3.53 µs` | `100.17 µs ± 3.83 µs` |
| 12-query planner `O8_CompiledPipeline` | `142.29 µs ± 6.44 µs` | `97.67 µs ± 1.84 µs` |
| 12-query `O6_LateMat` (`scale=20`) | `590.68 µs ± 11.59 µs` | `465.54 µs ± 21.06 µs` |
| 12-query `O7_HolisticFusion` (`scale=20`) | `249.12 µs ± 4.20 µs` | `264.94 µs ± 23.26 µs` |
| 12-query `O8_CompiledPipeline` (`scale=20`) | `196.44 µs ± 2.12 µs` | `226.37 µs ± 7.91 µs` |
| 12-query `O6_LateMat` (`scale=50`) | `1.73 ms ± 306.13 µs` (min `1.50 ms`) | `1.35 ms ± 13.96 µs` |
| 12-query `O7_HolisticFusion` (`scale=50`) | `741.05 µs ± 8.44 µs` | `796.73 µs ± 2.74 µs` |
| 12-query `O8_CompiledPipeline` (`scale=50`) | `637.45 µs ± 2.21 µs` | `716.41 µs ± 1.76 µs` |
| E2E `parse+bind+plan+exec` `O6_LateMat` | `450.91 µs ± 15.83 µs` | `384.44 µs ± 14.67 µs` |
| E2E `parse+bind+plan+exec` `O7_HolisticFusion` | `308.84 µs ± 6.36 µs` | `276.82 µs ± 9.21 µs` |
| E2E `parse+bind+plan+exec` `O8_CompiledPipeline` | `312.01 µs ± 17.21 µs` | `277.18 µs ± 9.31 µs` |

Both targets: `Total tests: 25, passed: 25, failed: 0`.

### 2.5 WasmGC Size (`raw` / `gzip -9`)

| Artifact | Raw bytes | Gzip -9 bytes | SHA256 |
| :--- | ---: | ---: | :--- |
| Fresh `web_api` wasm-gc release + `moon-wasm-opt -Oz --strip-debug --strip-producers` | **585,761** (`572.0 KiB`) | **206,110** (`201.3 KiB`) | `df2099eae0008353fecd0132bb0ea348d91b7708ffae4078e78988b6388a51e0` |
| Checked-in `web/sqlopt_engine.wasm` (pre-Round-10) | 527,412 (`515.1 KiB`) | 186,970 (`182.6 KiB`) | `48bea046bb9bf966624ee8e38b0d74de22f4a6afa162f90c615d1b73ee98fdc7` |

The checked-in `web/sqlopt_engine.wasm` is stale (built before Round 10
features); `R10-W3-06` owns rebuilding it. This task records both sizes and
does not overwrite the artifact.

### 2.6 Tests, Checks & Conformance

- `moon fmt` / `moon check --deny-warn --target native`: **PASS** (0 warnings,
  0 errors).
- `moon test --deny-warn --target native`: **237/237 PASS** (includes 6 new
  `o8 bench` tests in `sqlopt_round10_o8_bench_test.mbt`).
- `python3 scripts/o8_bench.py --self-test`: **PASS** (24 checks: median,
  median-of-medians, quiet thresholds/exit codes, `/proc/loadavg` parsing, JSON
  parsing, aggregation, mismatch rejection).
- CLI JSON smoke: `main.exe --o8-bench 2 3 1` emits a parseable
  `O8_BENCH_JSON:` line with all contract fields, 20 queries,
  `work_equal=true`, `exact_match=true`, total work `8,025` / logical
  `26,663`; `--queries ""` returns an empty table without crashing; `reps=0`
  clamps to `1`.
- `python3 scripts/sqlite_conformance.py --levels O0,O7,O8`: **108/108 PASS**
  (TPC-H 12/12, Adversarial 96/96; `A97–A168` extension is `R10-W3-03`).
- `moon info`: refreshed `bench_suite/pkg.generated.mbti` for the new public
  O8 bench API.

## 3. Implementation Notes

- `bench_suite/o8_bench.mbt` (new):
  - `O8BenchQueryResult` (per-query O7/O8 exec/plan medians, work/logical,
    holistic, exact_match, raw samples).
  - `median_us` (filters non-finite timer anomalies; empty → `0.0`; odd middle;
    even average of middle two).
  - `check_o7_o8_equiv` (hard `results_equiv` + `total_work`/`logical_work`
    equality; raises `ExecError` on mismatch).
  - `measure_o7_o8_interleaved` (parse/bind once; interleaved `optimize_bound`
    plan timing; warmup discarded; interleaved execution samples by rep parity;
    optional `order_log` for audit/tests; `reps < 1` clamped to 1, `warmup < 0`
    clamped to 0).
- `cmd/main/main.mbt` (append-only + dispatch branch):
  - `run_o8_bench_cli` (`--o8-bench [scale=2] [reps=15] [warmup=2]
    [--suite generic|tpch] [--queries G01,G07,...]`), Markdown table +
    `O8_BENCH_JSON:` line with all contract fields.
  - `main` dispatch branch for `--o8-bench`.
- `scripts/o8_bench.py` (new): quiet check (`--require-quiet` default on,
  `--allow-busy` / `--no-require-quiet` override, `--max-load`, `--load-source`,
  `--cpu` via `taskset`), multi-run median-of-medians, deterministic work
  validation, Markdown/JSON output, environment metadata, `--self-test`.
- `sqlopt_round10_o8_bench_test.mbt` (new): 6 tests covering median edge cases,
  interleaved sample counts/order, equivalence/work mismatch rejection, fallback
  query coverage, holistic query coverage, and boundary parameters.
- `bench_suite/pkg.generated.mbti`: refreshed via `moon info`.

## 4. Deviations & Pending Items

1. **Quiet load source**: `scripts/o8_bench.py` prefers container-scoped
   `/proc/loadavg` on Linux (`--load-source auto`) and records host-wide
   `os.getloadavg()` as `host_loadavg`; see §1. Without this, the literal
   `os.getloadavg()` check fails on this shared container even when the
   container is idle.
2. **genbench 30 queries**: base `c8d59cf` has `G01–G20`; `G21–G30`
   (`R10-W3-04`) is not in this branch. The gate output above is the 20-query
   suite (`210,394` work / `512,367` logical at `SF=50`). Refresh the 30-query
   totals after `R10-W3-04` merges.
3. **`docs/genbench_baseline.md`**: left untouched because `R10-W3-04` owns the
   G21–G30 baseline refresh; `bench_suite/genbench_baseline.json` is the
   authoritative checked-in baseline for this branch.
4. **Audit report path**: written to `docs/audits/round_10_o8_bench.md` per
   issue file ownership (`docs/audits/round_10_*.md`) instead of
   `docs/round10-o8-bench.md` mentioned as an option in optimizer contract §8.2 D.
5. **`web/sqlopt_engine.wasm`**: not overwritten (`R10-W3-06` owns the rebuild);
   both fresh and checked-in sizes are recorded in §2.5.
6. **Wall-clock**: all exec/plan/bench numbers are advisory on this shared
   8-vCPU container; deterministic work/logical work were verified identical
   across repeated runs and are the hard gate (`--time-tol 0`).
