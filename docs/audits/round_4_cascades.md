# Audit 4 — Columbia/Cascades Top-Down Memo, Interesting Orders & Branch-and-Bound Pruning (`v0.5.0` / `O4_Cascades`)

## 1. Optimization Scope Implemented (`optimizer/cascades.mbt`, `exec/executor.mbt`, `plan/plans.mbt`)
- **Columbia/Cascades Top-Down `Memo` (`CascadesMemoCtx`, `MemoGroup`, `MemoExpr`)**:
  - Equivalence groups populated with commuted/associated join expressions, per-group logical cardinality, admissible optimistic `lower_bound_cost`, and Shapiro-sound `(OrderSpec -> Solved | FailedUpperBound)` memoization.
  - **Upper-Bound Branch-and-Bound Cost Pruning**: Ranks `MemoExpr`s by optimistic lower bound to establish a tight upper bound early, pruning dominated physical/logical branches whenever `expr_lb >= best_cost`.
- **Physical Property Propagation (`OrderSpec = Array[SortKey]`)**:
  - **Clustered `RangeScan` (`ClusteredScanRange`)**: When `ANALYZE` verifies `is_sorted_asc && null_count == 0 && ts.row_count == tbl.row_count()`, extracts tight `[lo, hi]` binary-search bounds ($O(\log N)$), strips absorbed range predicates from per-row evaluation, and advertises delivered `OrderSpec`.
  - **Zero-Sort `PMergeJoin` (`Inner`, `Left`, `Semi`, `Anti`)**: Eliminates hash-table build/probe overhead when inputs satisfy join-key `OrderSpec`s, with forward-galloping right-side lookup and immediate 1st-match break on `Semi`/`Anti` (`Q03`).
  - **Clustered Multi-Key Galloping Probe (`exec_probe_with_rf`)**: When probing a clustered base table with sparse build keys (`lead_keys.length() * 3 < range_len`), gallops monotonically to matching key intervals in $O(m \log N)$ while preserving physical `OrderSpec` (`Q01`, `Q02`, `Q07`, `Q08`).
  - **`PStreamAggregate` + Redundant `PSort` Elision + Top-K `Limit` Demand Pushdown (`max_groups`)**: Streams ordered groups in $O(1)$ memory, elides upstream `ORDER BY` `PSort` (`Q07`, `Q10`), and propagates `LIMIT + OFFSET` (`topk=15` on `Q10`) down into `PStreamAggregate -> PMergeJoin` when `LSort` is provably elided.

## 2. Deep Audit Findings & Iterative Deepening (Enforcing ≥ 30% Gate)
1. **Initial Pass Below ≥ 30% Gate -> Diagnosed & Deepened**:
   - *Initial Measurement*: First pass of `O4_Cascades` achieved `-10.0%` work / `-11.5%` latency (`Q10` scanned `420` rows despite `LIMIT 15`, `Q01`/`Q02`/`Q07` scanned entire `[min, max]` windows of `1,043–1,853` rows for only `20–45` build keys).
   - *Fix*: Added forward-galloping clustered multi-key lookup, streaming right-lookup `PMergeJoin`, and `limit_hint` demand pushdown (`LLimit -> LProject -> elided LSort -> PStreamAggregate -> PMergeJoin`), taking Round 4 improvement from `-10.0%` to **`-40.6%` work** and **`-37.5%` `native` / `-35.7%` `wasm-gc`** wall-clock!
2. **`Audit-4-Bug-1` — Duplicate `Memo` Construction in Multi-Property `LAggregate`**:
   - *Symptom*: `LAggregate` initially invoked `optimize_cascades(input, req_order=[])` and `optimize_cascades(input, req_order=stream_req)` separately, rebuilding the entire join `Memo` twice (`Plan Time` rose to `3,403.7 µs`, `Q10` reported `10` groups instead of `5`).
   - *Fix*: Extracted `build_cascades_memo_ctx` so `LAggregate` builds a single shared `Memo`, solves `[]` first (`hash_final`), and queries `stream_req` on the **same `Memo`** bounded by `cost_limit = hash_final.cost().total_cost` — cutting `Plan Time` by **`-35.3%`** (`3,403.7 µs -> 2,202.1 µs`) and halving Memo group count!
3. **`Audit-4-Check-2` — Top-K `limit_hint` Safety Guard on Non-Group `ORDER BY` (`Q01`) & Stale `ANALYZE` Stats**:
   - Verified `LSort` forwards `limit_hint` to `LAggregate` **only** when `sort_req` is covered by `group_keys` (preventing premature group truncation on `ORDER BY SUM(...) DESC LIMIT 10` in `Q01`).
   - Verified `ts.row_count == tbl.row_count()` guard automatically disables clustered assumptions after un-analyzed `INSERT INTO` (`sqlopt_round4_test.mbt`).

## 3. Differential & Optimality Verification Gates
- **Branch-and-Bound Exact Admissibility Proof**: Verified `|cost(pruned) - cost(unpruned)| <= 1e-6` across 5-, 6-, and full **7-table** TPC-H join graphs (`sqlopt_round4_test.mbt`).
- **QuickCheck Differential Fuzzing**: `150` randomized SQL queries verified `O4_Cascades === O0_Baseline` across all 4 targets (`2,400` cumulative QuickCheck runs across `O1`–`O4` per `moon test --target all`).
- `moon fmt --check`: **PASS**
- `moon check --deny-warn --target all`: **PASS** (`0` warnings, `0` errors)
- `moon test --deny-warn --target all`: **PASS** (`24/24` on `wasm`, `wasm-gc`, `js`, `native`)

## 4. Verified Performance Improvement (`O3_DPhypCBO` -> `O4_Cascades` — Mandate: ≥ 30%)

| Metric | `O3_DPhypCBO` | `O4_Cascades` | Round 4 Reduction / Speedup | Cumulative vs `O0_Baseline` | ≥ 30% Gate |
| :--- | ---: | ---: | ---: | ---: | :---: |
| **`moon bench` (`native`, `scale=1`, 12 queries)** | 1,280.0 µs ± 12.5 µs | **799.9 µs ± 5.2 µs** | **-37.5% (1.60× faster)** | **-99.7% (304.0× faster)** | **PASS** |
| **`moon bench` (`wasm-gc`, `scale=1`, 12 queries)** | 1,100.0 µs ± 46.0 µs | **707.1 µs ± 19.7 µs** | **-35.7% (1.56× faster)** | **-99.7% (366.9× faster)** | **PASS** |
| **`scale=2` Total Operator/Tuple Work** | 36,254 | **21,536** | **-40.6% (1.68× less work)** | **-99.8% (454.3× less work)** | **PASS** |
| **`scale=2` Total Exec Latency (`native --release`)** | 2,190.7 µs | **1,451.3 µs** | **-33.8% (1.51× faster)** | **-99.85% (648.8× faster)** | **PASS** |
| **`Q10` Clustered Top-K Merge+StreamAgg (`scale=2`)** | 313.9 µs (`4,691` work) | **21.0 µs (`196` work)** | **-93.3% (15.0× faster)** | — | **PASS** |
