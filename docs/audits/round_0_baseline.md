# Audit 0 — Baseline (`v0.1.0` / `O0_Baseline`) Deep Audit

## 1. Scope & Ecosystem Collision Verification
- Ran live `moon search` across `mooncakes.io` (41,600+ packages):
  - Caught direct collision in `vrp` (`pqx123-lgtm/moonbit-vrp-solver@0.2.1`) and `moonroute` (`PingGuoMiaoMiao/MoonRoute`, `smallbearrr/moonroute`).
  - Confirmed **0 competing modules** for `sqlopt`, `dphyp`, `dpccp`, `tpch`, and cost-based SQL query optimization (`Cascades` / `Volcano`).
- Established 6-package modular architecture (`types`, `sql`, `plan`, `stats`, `optimizer`, `exec`, `bench_suite`, `cmd/main`) with `#valtype` `ColId` & `RelSet` (`UInt64` relation bitmask) so logical rewrites and bushy join reordering are 100% immune to positional slot shifts.

## 2. Audit Findings & Defect Fixed Before Commit
- **Defect Caught (`Audit-0-Bug-1` — Shortlex vs Lexicographical String Ordering)**:
  - *Symptom*: `LEFT JOIN ... ORDER BY d.title ASC` ordered `["DB", "Infra", "EmptyDept"]` instead of ANSI SQL `["DB", "EmptyDept", "Infra"]`.
  - *Root Cause*: MoonBit `String::compare` implements shortlex ordering (comparing UTF-16 length before code units), which violates ANSI SQL lexicographical ordering on `<`, `<=`, `>`, `>=`, `MIN`, `MAX`, `ORDER BY`, and histogram bucket boundaries.
  - *Fix*: Switched `sql_compare` string comparison in `types/types.mbt` to `String::lexical_compare`.
- **Edge Cases Verified**:
  1. Empty-input scalar aggregation (`SELECT COUNT(*), SUM(bonus) FROM users WHERE id > 999`) emits `1` row `[0, NULL]`, while empty-input `GROUP BY` emits `0` rows.
  2. ANSI three-valued `NOT IN` with `NULL` inside subquery returns `0` rows (`UNKNOWN` filtered by `WHERE`), whereas `WHERE u.dept_id IS NOT NULL` returns unmatched `EmptyDept`.
  3. `LEFT JOIN` preserves unmatched left tuples with `NULL`-padded right slots.

## 3. Verification Gates
- `moon fmt --check`: **PASS**
- `moon check --deny-warn --target all`: **PASS** (`0` warnings, `0` errors)
- `moon test --deny-warn --target all`: **PASS** (`8/8` on `wasm`, `wasm-gc`, `js`, `native`)

## 4. Reproducible Baseline Metrics (`O0_Baseline`)
- **`moon bench` (12-query TPC-H suite, `scale=1`, 10 runs)**:
  - `native`: **265.59 ms ± 2.42 ms**
  - `wasm-gc`: **258.21 ms ± 7.55 ms**
- **`scale=2` Analytical Suite (`moon run cmd/main --target native`, 3-run mean)**:
  - Total Operator/Tuple Work: **9,784,103**
  - Total Execution Time: **4,080,418.8 µs** (~4.08 s)
  - Total Planning Time: **517.9 µs**
