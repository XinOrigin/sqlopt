# SQLite Differential Conformance Report

- **Overall Verdict**: **PASS (100%)** (54/54 queries verified)
- **Reference Oracle**: SQLite `3.53.1` (Python `3.14.8` stdlib `sqlite3`, `PRAGMA case_sensitive_like = ON`)
- **Verified Engine Tiers**: `O0`, `O7`
- **TPC-H Analytical Suite (`scale=2`)**: **12/12** passed (2,050 catalog rows across 7 tables)
- **Adversarial Edge-Case Suite**: **42/42** passed (3VL `NOT IN`, `EXISTS`/`NOT EXISTS`, `LEFT JOIN` ON vs WHERE, `NULL=NULL`, `COALESCE`, `CASE WHEN`, `HAVING` w/ NULL `SUM`/`AVG`, `ORDER BY` + `LIMIT`/`OFFSET`, lexical strings, `DISTINCT`, empty scalar vs grouped agg, negative div/mod, Kleene 3VL)
- **Equivalence Rules**: Float tolerance `abs(a - b) <= 1e-06 * max(1.0, abs(a), abs(b))` (max observed scaled drift: `3.63e-16`); exact match for `int`, `str`, `None`; multiset bag equality when no top-level `ORDER BY`; PostgreSQL `NULLS LAST` (`ASC`) / `NULLS FIRST` (`DESC`) aligned via SQLite `NULLS LAST`/`NULLS FIRST` on nullable `ORDER BY` tests.
- **Total Verification Wall Time**: `333.6 ms`

## Query-by-Query Differential Results

| ID | Suite | Category | Rows | Order | SQLite `3.53.1` | `sqlopt O0` | `sqlopt O7` | Max Float Drift | Status |
| :--- | :--- | :--- | ---: | :---: | :---: | :---: | :---: | ---: | :---: |
| `Q01` | TPC-H | 3-Way Star Join + Filter Pushdown | 10 | Ordered | OK (10) | OK (10) | OK (10) | `1.87e-16` | **PASS** |
| `Q02` | TPC-H | 5-Way Fact-First Snowflake Reorder | 4 | Ordered | OK (4) | OK (4) | OK (4) | `3.63e-16` | **PASS** |
| `Q03` | TPC-H | Correlated EXISTS Subquery Unnesting | 5 | Ordered | OK (5) | OK (5) | OK (5) | `0` | **PASS** |
| `Q04` | TPC-H | Correlated NOT EXISTS Anti-Join | 5 | Ordered | OK (5) | OK (5) | OK (5) | `0` | **PASS** |
| `Q05` | TPC-H | IN-Subquery Semi-Join Decorrelation | 15 | Ordered | OK (15) | OK (15) | OK (15) | `0` | **PASS** |
| `Q06` | TPC-H | Outer Join Preservation + Null-Aware Agg | 5 | Ordered | OK (5) | OK (5) | OK (5) | `0` | **PASS** |
| `Q07` | TPC-H | Transitive Equality & Constant Folding | 20 | Ordered | OK (20) | OK (20) | OK (20) | `0` | **PASS** |
| `Q08` | TPC-H | 6-Way Bushy Join Tree | 4 | Ordered | OK (4) | OK (4) | OK (4) | `0` | **PASS** |
| `Q09` | TPC-H | MCV + Equi-Depth Histogram Skewed Join | 4 | Ordered | OK (4) | OK (4) | OK (4) | `0` | **PASS** |
| `Q10` | TPC-H | Cascades Interesting-Order MergeJoin + StreamAgg | 15 | Ordered | OK (15) | OK (15) | OK (15) | `0` | **PASS** |
| `Q11` | TPC-H | Comma Cross-Join to Inner-Join Rewrite + CASE | 5 | Ordered | OK (5) | OK (5) | OK (5) | `0` | **PASS** |
| `Q12` | TPC-H | 4-Way Join + COALESCE + Three-Valued Logic | 5 | Ordered | OK (5) | OK (5) | OK (5) | `2.14e-16` | **PASS** |
| `A01` | Adversarial | 3VL NOT IN (List w/ NULL) | 0 | Multiset | OK (0) | OK (0) | OK (0) | `0` | **PASS** |
| `A02` | Adversarial | 3VL NOT IN (FALSE vs UNKNOWN) | 6 | Ordered | OK (6) | OK (6) | OK (6) | `0` | **PASS** |
| `A03` | Adversarial | 3VL NOT IN (Subquery w/ NULL) | 0 | Multiset | OK (0) | OK (0) | OK (0) | `0` | **PASS** |
| `A04` | Adversarial | 3VL NOT IN (Non-Null Subquery) | 1 | Ordered | OK (1) | OK (1) | OK (1) | `0` | **PASS** |
| `A05` | Adversarial | 3VL NOT IN (Empty Subquery) | 6 | Ordered | OK (6) | OK (6) | OK (6) | `0` | **PASS** |
| `A06` | Adversarial | Correlated EXISTS (SELECT NULL) | 2 | Ordered | OK (2) | OK (2) | OK (2) | `0` | **PASS** |
| `A07` | Adversarial | Correlated NOT EXISTS (NULL FK) | 1 | Ordered | OK (1) | OK (1) | OK (1) | `0` | **PASS** |
| `A08` | Adversarial | EXISTS + NOT EXISTS Conjunction | 2 | Ordered | OK (2) | OK (2) | OK (2) | `0` | **PASS** |
| `A09` | Adversarial | LEFT JOIN Filter in ON | 4 | Ordered | OK (4) | OK (4) | OK (4) | `0` | **PASS** |
| `A10` | Adversarial | LEFT JOIN Filter in WHERE | 2 | Ordered | OK (2) | OK (2) | OK (2) | `0` | **PASS** |
| `A11` | Adversarial | LEFT JOIN Anti-Join Idiom | 1 | Ordered | OK (1) | OK (1) | OK (1) | `0` | **PASS** |
| `A12` | Adversarial | LEFT JOIN Negated BETWEEN 3VL | 1 | Ordered | OK (1) | OK (1) | OK (1) | `0` | **PASS** |
| `A13` | Adversarial | JOIN NULL = NULL Non-Match | 4 | Ordered | OK (4) | OK (4) | OK (4) | `0` | **PASS** |
| `A14` | Adversarial | Multi-Arg COALESCE | 6 | Ordered | OK (6) | OK (6) | OK (6) | `0` | **PASS** |
| `A15` | Adversarial | Searched CASE WHEN + Omitted ELSE | 6 | Ordered | OK (6) | OK (6) | OK (6) | `0` | **PASS** |
| `A16` | Adversarial | BOOL 3VL Truth Table | 4 | Ordered | OK (4) | OK (4) | OK (4) | `0` | **PASS** |
| `A17` | Adversarial | HAVING SUM(col) IS NULL | 1 | Ordered | OK (1) | OK (1) | OK (1) | `0` | **PASS** |
| `A18` | Adversarial | HAVING Non-Null SUM & Float AVG | 2 | Ordered | OK (2) | OK (2) | OK (2) | `0` | **PASS** |
| `A19` | Adversarial | ORDER BY + LIMIT + OFFSET | 3 | Ordered | OK (3) | OK (3) | OK (3) | `0` | **PASS** |
| `A20` | Adversarial | Nullable ORDER BY ASC (NULLS LAST) | 5 | Ordered | OK (5) | OK (5) | OK (5) | `0` | **PASS** |
| `A21` | Adversarial | Nullable ORDER BY DESC (NULLS FIRST) | 5 | Ordered | OK (5) | OK (5) | OK (5) | `0` | **PASS** |
| `A22` | Adversarial | String < <= > >= != (Unordered) | 3 | Multiset | OK (3) | OK (3) | OK (3) | `0` | **PASS** |
| `A23` | Adversarial | Case-Sensitive LIKE & NOT LIKE | 4 | Ordered | OK (4) | OK (4) | OK (4) | `0` | **PASS** |
| `A24` | Adversarial | MIN / MAX on Strings + NULL Group | 3 | Ordered | OK (3) | OK (3) | OK (3) | `0` | **PASS** |
| `A25` | Adversarial | SELECT DISTINCT w/ NULLs (Unordered) | 7 | Multiset | OK (7) | OK (7) | OK (7) | `0` | **PASS** |
| `A26` | Adversarial | COUNT(DISTINCT) & SUM(DISTINCT) | 3 | Ordered | OK (3) | OK (3) | OK (3) | `0` | **PASS** |
| `A27` | Adversarial | Empty-Input Scalar Aggregation | 1 | Multiset | OK (1) | OK (1) | OK (1) | `0` | **PASS** |
| `A28` | Adversarial | Empty-Input Grouped Aggregation | 0 | Multiset | OK (0) | OK (0) | OK (0) | `0` | **PASS** |
| `A29` | Adversarial | Negative Arithmetic, Div & Mod | 6 | Ordered | OK (6) | OK (6) | OK (6) | `0` | **PASS** |
| `A30` | Adversarial | GROUP BY w/ Negative & NULL Keys | 4 | Multiset | OK (4) | OK (4) | OK (4) | `0` | **PASS** |
| `A31` | Adversarial | IS NULL + Kleene 3VL (Unordered) | 4 | Multiset | OK (4) | OK (4) | OK (4) | `0` | **PASS** |
| `A32` | Adversarial | Derived Subquery + Large OFFSET | 0 | Ordered | OK (0) | OK (0) | OK (0) | `0` | **PASS** |
| `A33` | Adversarial | Scalar Agg + HAVING on Empty Input | 0 | Multiset | OK (0) | OK (0) | OK (0) | `0` | **PASS** |
| `A34` | Adversarial | ORDER BY + LIMIT 0 | 0 | Ordered | OK (0) | OK (0) | OK (0) | `0` | **PASS** |
| `A35` | Adversarial | LEFT JOIN Always-False PK ON Filter | 6 | Ordered | OK (6) | OK (6) | OK (6) | `0` | **PASS** |
| `A36` | Adversarial | Mixed NULL/Non-Null String MIN/MAX | 3 | Ordered | OK (3) | OK (3) | OK (3) | `0` | **PASS** |
| `A37` | Adversarial | CTE Single + Join | 2 | Ordered | OK (2) | OK (2) | OK (2) | `0` | **PASS** |
| `A38` | Adversarial | CTE Chained + Aggregate | 1 | Ordered | OK (1) | OK (1) | OK (1) | `0` | **PASS** |
| `A39` | Adversarial | CTE Self-Join (Two Refs) | 3 | Ordered | OK (3) | OK (3) | OK (3) | `0` | **PASS** |
| `A40` | Adversarial | CTE ORDER BY + LIMIT | 1 | Multiset | OK (1) | OK (1) | OK (1) | `0` | **PASS** |
| `A41` | Adversarial | CTE + NULL/3VL Filter | 2 | Ordered | OK (2) | OK (2) | OK (2) | `0` | **PASS** |
| `A42` | Adversarial | Nested WITH in IN Subquery | 3 | Ordered | OK (3) | OK (3) | OK (3) | `0` | **PASS** |
