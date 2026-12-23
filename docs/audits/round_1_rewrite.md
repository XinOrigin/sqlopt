# Audit 1 — Relational Algebraic Rewrite & Subquery Unnesting (`v0.2.0` / `O1_Rewrite`)

## 1. Optimization Scope Implemented (`optimizer/rewrite.mbt`)
- **Three-Valued Constant Folding (`fold_expr`)**: Compile-time simplification of arithmetic, double-negation (`NOT NOT e`), `IS [NOT] NULL` on literals, `CASE WHEN` dead-branch pruning, `COALESCE` short-circuiting, single-element `IN (x)` -> `= x`, and division-by-zero safety guards.
- **Correlated Subquery Unnesting (`unnest_and_fold_plan`)**:
  - Decorrelates `EXISTS` into `SemiJoin` and `NOT EXISTS` into `AntiJoin` after stripping existence-invariant `LProject` / `LDistinct` / `LSort` wrappers.
  - Decorrelates `IN (SELECT rhs ...)` into `SemiJoin`.
  - Decorrelates `NOT IN (SELECT rhs ...)` into `AntiJoin` **if and only if** both `lhs` and `rhs` are provably `NOT NULL` (`is_provably_not_null` via catalog non-null constraints or dominating `IS NOT NULL` / strict comparison conjuncts), preserving exact ANSI SQL `UNKNOWN` semantics when `NULL`s may appear.
- **Symbolic Five-State NULL-Rejection Abstract Interpreter (`NullAbs` / `is_null_rejecting`)**:
  - Evaluates predicates over `{AlwaysNull, AlwaysTrue, AlwaysFalse, AlwaysUnknown, MayVary}` when right-side outer-join attributes are bound to `NULL`.
  - Safely promotes `LEFT JOIN` to `INNER JOIN` when `WHERE` rejects `NULL`s (including `COALESCE(r.a, r.b) > 0`), while preserving `LEFT JOIN` under `IS NULL`, `COALESCE(r.a, 999) > 100`, or non-rejecting `OR` clauses.
- **Equivalence-Class Transitive Predicate Propagation (`infer_transitive_predicates`)**:
  - Computes BFS closure over `Col(a) = Col(b)` edges and propagates single-column filters (`=`, `<>`, `<`, `<=`, `>`, `>=`, `IS NOT NULL`, `IN (...)`) across join keys (including safe `left -> right` propagation into `SemiJoin` and `AntiJoin` build inputs).
- **Predicate Pushdown & Cross-to-Inner Promotion (`pushdown_predicates`)**:
  - Pushes single-table filters directly into `LScan.pushed_preds`, promotes comma `Cross` joins with `WHERE` join predicates into `Inner` joins, pushes `GROUP BY`-key-only `HAVING` filters below grouped `LAggregate`, and enforces `LLimit` as a hard pushdown barrier.
- **Top-Down Dead-Column Projection Pruning (`prune_columns`)**:
  - Eliminates unreferenced columns from every `LScan`, `LJoin`, `LProject`, and `LSort` (including `0`-column scans for `COUNT(*)` and `EXISTS (SELECT 1 ...)`).

## 2. Deep Audit Findings & Defects Fixed Before Commit
1. **`Audit-1-Bug-1` — Constant-False `HAVING` Pushdown Below Ungrouped Scalar `LAggregate` (Caught in Red-Team Code Audit)**:
   - *Symptom*: In `SELECT COUNT(*), SUM(price) FROM items HAVING 1 = 0`, `1 = 0` folds to `Lit(Bool(false))` which references `0` columns (`collect_col_ids` is empty). Naive `expr_covered_by_map` vacuously returned `true`, pushing `false` below ungrouped `LAggregate`. Because scalar `LAggregate` (`group_keys.length() == 0`) is **not** emptiness-preserving (`LAggregate(∅) = {[0, NULL]}`), pushing `false` below it would return `1` row `[0, NULL]` instead of ANSI SQL `0` rows!
   - *Fix*: Restricted `LAggregate` `HAVING` pushdown strictly to `group_keys.length() > 0` (grouped aggregation maps `∅ -> ∅`). Added regression test `O1_Rewrite Audit-1-Bug-1 regression: scalar HAVING 1=0 vs HAVING 1=1` in `sqlopt_round1_test.mbt`.
2. **`Audit-1-Bug-2` — Grandparent `OuterCol` Scope Validation in Doubly-Nested Subqueries**:
   - *Hazard*: In 3-level nested correlated subqueries (`d -> p -> e` where inner `EXISTS` references grandparent `d.d_id`), rewriting all `OuterCol(cid)` to `Col(cid)` during inner unnesting against `p` would produce an unbound `Col(d.d_id)` not present in `p.schema()`.
   - *Fix*: Added `outer_avail` membership verification in `extract_exists_subquery` and `extract_in_subquery`, falling back cleanly to correlated evaluation whenever grandparent `OuterCol` references exist until the enclosing scope binds them. Tested explicitly in Trap #8 (`sqlopt_round1_test.mbt`).

## 3. Differential & Multi-Backend Verification Gates
- **QuickCheck Differential Fuzzing**: `150` pseudo-random adversarial SQL queries (`LEFT JOIN`, `INNER JOIN`, comma joins, `EXISTS`/`NOT EXISTS`, nullable & non-null `IN`/`NOT IN`, `COALESCE`, `IS NULL`, `GROUP BY`, `HAVING`, `ORDER BY`, `LIMIT`) verified `O1_Rewrite === O0_Baseline` across all 4 targets (`600` total randomized checks).
- `moon fmt --check`: **PASS**
- `moon check --deny-warn --target all`: **PASS** (`0` warnings, `0` errors)
- `moon test --deny-warn --target all`: **PASS** (`12/12` on `wasm`, `wasm-gc`, `js`, `native`)

## 4. Verified Performance Improvement (`O0_Baseline` -> `O1_Rewrite` — Mandate: ≥ 30%)

| Metric | `O0_Baseline` | `O1_Rewrite` | Reduction / Speedup | ≥ 30% Gate |
| :--- | ---: | ---: | ---: | :---: |
| **`moon bench` (`native`, `scale=1`, 12 queries)** | 254.47 ms ± 0.67 ms | **51.64 ms ± 0.41 ms** | **-79.7% (4.93× faster)** | **PASS** |
| **`moon bench` (`wasm-gc`, `scale=1`, 12 queries)** | 265.75 ms ± 11.78 ms | **43.17 ms ± 1.60 ms** | **-83.8% (6.16× faster)** | **PASS** |
| **`scale=2` Total Operator/Tuple Work** | 9,784,105 | **2,944,038** | **-69.9% (3.32× less work)** | **PASS** |
| **`scale=2` Total Exec Latency (`native --release`)** | 941,588.3 µs | **174,165.7 µs** | **-81.5% (5.41× faster)** | **PASS** |
| **`scale=2` Correlated Subquery Evals (`Q03`–`Q05`)** | 358 | **0** | **-100.0% (eliminated)** | **PASS** |
