#!/usr/bin/env python3
"""Differential SQL Conformance Harness: SQLite 3.45+ Oracle vs sqlopt (O0..O8).

Verifies bit/tolerance-exact semantic equivalence across:
  1. All 12 canonical skewed TPC-H / JOB analytical queries (Q01-Q12) at scale=2.
  2. 200 adversarial SQL edge-case queries (A01-A200) covering ANSI three-valued
     logic (3VL), NOT IN with NULLs vs non-nulls vs empty subqueries, correlated
     EXISTS / NOT EXISTS, LEFT JOIN ON vs WHERE predicates, NULL = NULL join
     non-matching, COALESCE, searched CASE WHEN fallthrough, HAVING over NULL
     SUM/AVG groups, nullable ORDER BY (PostgreSQL NULLS LAST on ASC / NULLS
     FIRST on DESC aligned in SQLite) + LIMIT/OFFSET, lexical string < <= > >=
     and case-sensitive LIKE, MIN/MAX on strings, SELECT DISTINCT and
     COUNT/SUM(DISTINCT) with NULLs, empty-result scalar vs grouped aggregation,
     negative integer arithmetic/division/modulo, Kleene 3VL predicates,
     JOIN ... USING (single/multi/chained/LEFT/CROSS), non-recursive CTE
     (WITH ... AS (...)) queries (single, chained, self-join, ORDER BY/LIMIT,
     NULL/3VL, nested WITH in subqueries), and compound set operations
     (UNION [ALL] / INTERSECT / EXCEPT with compound ORDER BY/LIMIT/OFFSET),
     and Round 9 boundary cases (LIMIT 0, OFFSET past row count, LIMIT INT32_MAX
     + OFFSET overflow, multi-key NULL ordering, empty joins/tables, duplicate
     keys, duplicate IN lists, empty-string/lexical boundaries), plus Round 10
     features (RIGHT/FULL OUTER JOIN, CREATE VIEW/INSERT ... SELECT, window
     functions, IN-list hash set/LIKE prefix/IS NULL probe/Top-K heap,
     NATURAL JOIN, WITH column aliases, UNION DISTINCT, WITH RECURSIVE,
     negative OFFSET/LIMIT, duplicate column names, CLI JSON escaping),
     dense ranking and explicit ROWS/RANGE windows.

CLI protocol expected from `cmd/main/main.exe`:
  - `main.exe --dump-tpch <scale>`
      Prints JSON: `{"tables":[{"name":...,"columns":[{"name":...,"type":"INT|FLOAT|TEXT|BOOL","nullable":bool}],"rows":[...]}]}`
  - `main.exe --conformance <scale> <level> [--setup <ddl_and_dml_sql>] <sql1> <sql2> ...`
      Prints one JSON line per query: `{"ok":true,"columns":[...],"rows":[...]}`
"""

from __future__ import annotations

import argparse
from collections import defaultdict
from dataclasses import dataclass
import json
import math
from pathlib import Path
import platform
import sqlite3
import subprocess
import sys
import time
from typing import Any

FLOAT_TOL: float = 1e-9


@dataclass(frozen=True)
class QueryCase:
    """Single differential conformance test query."""

    qid: str
    suite: str  # "TPC-H" or "Adversarial"
    category: str
    title: str
    sql: str
    sqlite_sql: str | None = None  # Optional equivalent SQLite expression (NULL order, UNION, literal prefix)
    setup_sql: str | None = None  # Optional per-case setup executed before the query
    check_columns: bool = False  # Compare output column names as well as values


@dataclass
class QueryExecResult:
    """Materialized result from SQLite or a sqlopt optimization tier."""

    columns: list[str]
    rows: list[list[Any]]


@dataclass
class CaseVerdict:
    """Verification outcome for a single QueryCase across all tested tiers."""

    case: QueryCase
    ordered: bool
    sqlite_rows: int
    level_rows: dict[str, int]
    level_ok: dict[str, bool]
    cross_o0_ok: bool
    max_scaled_diff: float
    detail: str = ""

    @property
    def passed(self) -> bool:
        return all(self.level_ok.values()) and self.cross_o0_ok


# ---------------------------------------------------------------------------
# 1. Canonical 12-Query Skewed TPC-H Workload (exact match to tpch_workload.mbt)
# ---------------------------------------------------------------------------

TPCH_QUERIES: list[QueryCase] = [
    QueryCase(
        qid="Q01",
        suite="TPC-H",
        category="3-Way Star Join + Filter Pushdown",
        title="Shipping Priority Revenue (TPC-H Q3)",
        sql="""SELECT l.l_orderkey, SUM(l.l_extendedprice * (1.0 - l.l_discount)) AS revenue, o.o_orderdate
FROM lineitem l
JOIN orders o ON l.l_orderkey = o.o_orderkey
JOIN customer c ON o.o_custkey = c.c_custkey
WHERE c.c_mktsegment = 'BUILDING'
  AND o.o_orderdate < 140
  AND l.l_shipdate > 150
GROUP BY l.l_orderkey, o.o_orderdate
ORDER BY revenue DESC
LIMIT 10""",
    ),
    QueryCase(
        qid="Q02",
        suite="TPC-H",
        category="5-Way Fact-First Snowflake Reorder",
        title="Local Regional Supplier Volume (TPC-H Q5)",
        sql="""SELECT n.n_name, SUM(l.l_extendedprice * (1.0 - l.l_discount)) AS revenue
FROM lineitem l
JOIN orders o ON l.l_orderkey = o.o_orderkey
JOIN customer c ON o.o_custkey = c.c_custkey
JOIN nation n ON c.c_nationkey = n.n_nationkey
JOIN region r ON n.n_regionkey = r.r_regionkey
WHERE r.r_name = 'ASIA'
  AND o.o_orderdate BETWEEN 50 AND 220
GROUP BY n.n_name
ORDER BY revenue DESC""",
    ),
    QueryCase(
        qid="Q03",
        suite="TPC-H",
        category="Correlated EXISTS Subquery Unnesting",
        title="Late-Delivery Order Priority Audit (TPC-H Q4)",
        sql="""SELECT o.o_orderpriority, COUNT(*) AS order_count
FROM orders o
WHERE o.o_orderdate BETWEEN 40 AND 200
  AND EXISTS (
    SELECT 1 FROM lineitem l
    WHERE l.l_orderkey = o.o_orderkey AND l.l_receiptdate > l.l_commitdate
  )
GROUP BY o.o_orderpriority
ORDER BY o.o_orderpriority ASC""",
    ),
    QueryCase(
        qid="Q04",
        suite="TPC-H",
        category="Correlated NOT EXISTS Anti-Join",
        title="Dormant High-Balance Customers (TPC-H Q22)",
        sql="""SELECT c.c_mktsegment, COUNT(*) AS dormant_cnt, SUM(c.c_acctbal) AS total_bal
FROM customer c
WHERE c.c_acctbal > 5000.0
  AND NOT EXISTS (
    SELECT 1 FROM orders o WHERE o.o_custkey = c.c_custkey
  )
GROUP BY c.c_mktsegment
ORDER BY total_bal DESC""",
    ),
    QueryCase(
        qid="Q05",
        suite="TPC-H",
        category="IN-Subquery Semi-Join Decorrelation",
        title="Bulk-Ordered Small Parts Promotion",
        sql="""SELECT p.p_brand, COUNT(*) AS part_cnt, AVG(p.p_retailprice) AS avg_price
FROM part p
WHERE p.p_size <= 20
  AND p.p_partkey IN (
    SELECT l.l_partkey FROM lineitem l WHERE l.l_quantity >= 44
  )
GROUP BY p.p_brand
ORDER BY part_cnt DESC, p.p_brand ASC""",
    ),
    QueryCase(
        qid="Q06",
        suite="TPC-H",
        category="Outer Join Preservation + Null-Aware Agg",
        title="Customer Order Distribution incl. Zero-Order (TPC-H Q13)",
        sql="""SELECT c.c_mktsegment, COUNT(*) AS cust_rows, COUNT(o.o_orderkey) AS matched_orders
FROM customer c
LEFT JOIN orders o ON c.c_custkey = o.o_custkey AND o.o_orderstatus = 'F'
WHERE c.c_nationkey < 15
GROUP BY c.c_mktsegment
ORDER BY c.c_mktsegment ASC""",
    ),
    QueryCase(
        qid="Q07",
        suite="TPC-H",
        category="Transitive Equality & Constant Folding",
        title="Single-Customer Transitive Key Propagation",
        sql="""SELECT o.o_orderkey, COUNT(*) AS items, SUM(l.l_extendedprice) AS gross
FROM lineitem l
JOIN orders o ON l.l_orderkey = o.o_orderkey
JOIN customer c ON o.o_custkey = c.c_custkey
WHERE c.c_custkey = 3
  AND l.l_quantity >= 1 + 2
GROUP BY o.o_orderkey
ORDER BY o.o_orderkey ASC""",
    ),
    QueryCase(
        qid="Q08",
        suite="TPC-H",
        category="6-Way Bushy Join Tree",
        title="European Brand#12 Supply Chain Margin (TPC-H Q8/Q9)",
        sql="""SELECT n.n_name, SUM(l.l_extendedprice * (1.0 - l.l_discount)) AS volume
FROM lineitem l
JOIN orders o ON l.l_orderkey = o.o_orderkey
JOIN part p ON l.l_partkey = p.p_partkey
JOIN supplier s ON l.l_suppkey = s.s_suppkey
JOIN nation n ON s.s_nationkey = n.n_nationkey
JOIN region r ON n.n_regionkey = r.r_regionkey
WHERE p.p_brand = 'Brand#12'
  AND r.r_name = 'EUROPE'
GROUP BY n.n_name
ORDER BY volume DESC""",
    ),
    QueryCase(
        qid="Q09",
        suite="TPC-H",
        category="MCV + Equi-Depth Histogram Skewed Join",
        title="Skewed Rare-Container Supplier Audit",
        sql="""SELECT s.s_tier, COUNT(*) AS shipments, SUM(l.l_quantity) AS total_qty
FROM lineitem l
JOIN supplier s ON l.l_suppkey = s.s_suppkey
JOIN part p ON l.l_partkey = p.p_partkey
WHERE p.p_container = 'RARE_BOX'
  AND s.s_acctbal > -100.0
GROUP BY s.s_tier
ORDER BY total_qty DESC""",
    ),
    QueryCase(
        qid="Q10",
        suite="TPC-H",
        category="Cascades Interesting-Order MergeJoin + StreamAgg",
        title="Clustered Order-Key Merge & Top-K Stream Aggregation",
        sql="""SELECT o.o_orderkey, COUNT(*) AS line_cnt, SUM(l.l_extendedprice) AS total_price
FROM orders o
JOIN lineitem l ON o.o_orderkey = l.l_orderkey
WHERE o.o_orderkey <= 120
GROUP BY o.o_orderkey
ORDER BY o.o_orderkey ASC
LIMIT 15""",
    ),
    QueryCase(
        qid="Q11",
        suite="TPC-H",
        category="Comma Cross-Join to Inner-Join Rewrite + CASE",
        title="American Supplier Tier Breakdown",
        sql="""SELECT n.n_name, SUM(CASE WHEN s.s_tier = 'GOLD' THEN 1 ELSE 0 END) AS gold_cnt, COUNT(*) AS supp_cnt
FROM supplier s, nation n, region r
WHERE s.s_nationkey = n.n_nationkey
  AND n.n_regionkey = r.r_regionkey
  AND r.r_name = 'AMERICA'
GROUP BY n.n_name
HAVING COUNT(*) >= 1
ORDER BY gold_cnt DESC, n.n_name ASC""",
    ),
    QueryCase(
        qid="Q12",
        suite="TPC-H",
        category="4-Way Join + COALESCE + Three-Valued Logic",
        title="Returned-Item Tax Exposure with NULL Coalescing",
        sql="""SELECT p.p_type, COUNT(*) AS ret_lines, SUM(COALESCE(l.l_tax, 0.0) * l.l_extendedprice) AS est_tax
FROM lineitem l
JOIN part p ON l.l_partkey = p.p_partkey
JOIN supplier s ON l.l_suppkey = s.s_suppkey
JOIN nation n ON s.s_nationkey = n.n_nationkey
WHERE l.l_returnflag = 'R'
  AND n.n_regionkey = 2
GROUP BY p.p_type
ORDER BY est_tax DESC""",
    ),
]


# ---------------------------------------------------------------------------
# 2. Adversarial SQL Setup & 32 Edge-Case Conformance Queries (A01-A32)
# ---------------------------------------------------------------------------

ADVERSARIAL_SETUP_SQL: str = """
CREATE TABLE adv_dept (
  d_id INT NOT NULL,
  d_name TEXT NOT NULL,
  budget FLOAT
);
INSERT INTO adv_dept VALUES
  (1, 'ENG', 500.5),
  (2, 'SALES', 0.0),
  (3, 'GHOST', NULL),
  (4, 'INACTIVE_ONLY', -25.0);

CREATE TABLE adv_emp (
  e_id INT NOT NULL,
  d_id INT,
  name TEXT NOT NULL,
  salary INT,
  bonus FLOAT,
  active BOOL,
  tier TEXT
);
INSERT INTO adv_emp VALUES
  (101, 1, 'Alice', 120, 15.5, TRUE, 'SR'),
  (102, 1, 'Bob', 80, NULL, TRUE, 'JR'),
  (103, 1, 'Cara', NULL, -5.25, FALSE, NULL),
  (104, 2, 'Dan', 200, 0.0, TRUE, 'SR'),
  (105, 4, 'Eve', 90, 10.0, FALSE, 'MID'),
  (106, NULL, 'Orphan', 150, NULL, NULL, NULL);

CREATE TABLE adv_null_list (
  k INT
);
INSERT INTO adv_null_list VALUES (1), (2), (NULL);

CREATE TABLE adv_nonnull_list (
  k INT NOT NULL
);
INSERT INTO adv_nonnull_list VALUES (1), (2);

CREATE TABLE adv_empty (
  id INT NOT NULL,
  v INT,
  label TEXT
);

CREATE TABLE adv_strings (
  s_id INT NOT NULL,
  grp INT NOT NULL,
  code TEXT,
  pat_target TEXT
);
INSERT INTO adv_strings VALUES
  (1, 1, '', 'foo_bar'),
  (2, 1, 'A', 'fooXbar'),
  (3, 1, 'AA', 'fooXXbar'),
  (4, 1, 'B', 'FOO_bar'),
  (5, 2, 'a', 'A123Z'),
  (6, 2, '10', 'AZ'),
  (7, 2, '2', NULL),
  (8, 2, NULL, 'plain'),
  (9, 99, NULL, NULL),
  (10, 99, NULL, 'only_pat');

CREATE TABLE adv_nums (
  n_id INT NOT NULL,
  grp INT,
  a INT,
  b INT,
  f FLOAT
);
INSERT INTO adv_nums VALUES
  (1, -10, -7, 2, -3.5),
  (2, -10, -7, 2, -1.5),
  (3, -10, 15, -4, 4.0),
  (4, -1, 0, 3, 0.0),
  (5, -1, NULL, 5, 12.5),
  (6, 3, NULL, 1, NULL),
  (7, 3, NULL, 2, NULL),
  (8, NULL, -1, 2, 10.0),
  (9, NULL, -1, 2, 20.0),
  (10, NULL, 5, NULL, NULL);

CREATE TABLE adv_u_l (
  k1 INT,
  k2 INT,
  lv TEXT
);
INSERT INTO adv_u_l VALUES
  (1, 10, 'L11'),
  (1, 20, 'L12'),
  (2, 10, 'L21'),
  (3, 30, 'L31'),
  (NULL, 10, 'LN1'),
  (4, NULL, 'L4N');

CREATE TABLE adv_u_r (
  k1 INT,
  k2 INT,
  rv TEXT
);
INSERT INTO adv_u_r VALUES
  (1, 10, 'R11a'),
  (1, 10, 'R11b'),
  (1, 30, 'R13'),
  (2, 10, 'R21'),
  (4, NULL, 'R4N'),
  (NULL, 10, 'RN1');

CREATE TABLE adv_u_m (
  k1 INT,
  mv TEXT
);
INSERT INTO adv_u_m VALUES
  (1, 'M1'),
  (2, 'M2'),
  (3, 'M3');

-- RIGHT / FULL OUTER JOIN
CREATE TABLE adv_rj_l (k INT, lv TEXT);
INSERT INTO adv_rj_l VALUES (1,'L1'),(2,'L2'),(2,'L2b'),(3,NULL),(NULL,'LN');
CREATE TABLE adv_rj_r (k INT, rv TEXT);
INSERT INTO adv_rj_r VALUES (2,'R2'),(3,'R3'),(4,'R4'),(NULL,'RN');

-- CREATE VIEW / INSERT ... SELECT
CREATE TABLE adv_view_base (id INT NOT NULL, grp TEXT, val INT);
INSERT INTO adv_view_base VALUES (1,'A',10),(2,'A',20),(3,'B',30),(4,'B',NULL),(5,NULL,50);
CREATE VIEW adv_v_high AS SELECT id, grp, val FROM adv_view_base WHERE val >= 20;
CREATE VIEW adv_v_grp(g, total, n) AS SELECT grp, SUM(val), COUNT(*) FROM adv_view_base GROUP BY grp;

-- Window functions
CREATE TABLE adv_win (id INT NOT NULL, grp TEXT, k INT NOT NULL, v INT, f FLOAT);
INSERT INTO adv_win VALUES
  (1,'A',10,5,1.5),(2,'A',10,7,2.5),(3,'A',20,3,NULL),(4,'A',30,NULL,4.0),
  (5,'B',10,100,10.0),(6,'B',20,200,NULL),(7,NULL,10,1,0.5),(8,NULL,20,2,-1.5);
CREATE TABLE adv_win_null (id INT NOT NULL, grp TEXT, k INT, v INT);
INSERT INTO adv_win_null VALUES (1,'A',10,1),(2,'A',NULL,2),(3,'A',20,3),(4,'A',NULL,4),(5,'B',5,5);

-- LIKE prefix range
CREATE TABLE adv_like (id INT NOT NULL, s TEXT);
INSERT INTO adv_like VALUES
  (1,'abc'),(2,'abcd'),(3,'ab'),(4,'ABC'),(5,NULL),(6,'a_c'),(7,'a%c'),(8,''),
  (9,'ab%'),(10,'ab_'),(11,'abacus'),(12,'abz'),(13,'aBc'),(14,'zzz');

-- NATURAL JOIN
CREATE TABLE adv_nat_l (a INT, b INT, x TEXT);
INSERT INTO adv_nat_l VALUES (1,2,'x1'),(2,3,'x2'),(1,3,'x3'),(3,4,'x4');
CREATE TABLE adv_nat_r (b INT, c INT, y TEXT);
INSERT INTO adv_nat_r VALUES (2,9,'y1'),(3,8,'y2'),(3,7,'y3');
CREATE TABLE adv_nat_none (z INT);
INSERT INTO adv_nat_none VALUES (1),(2);

-- WITH RECURSIVE
CREATE TABLE adv_tree (id INT NOT NULL, parent INT, name TEXT);
INSERT INTO adv_tree VALUES (1,NULL,'root'),(2,1,'a'),(3,1,'b'),(4,2,'a1'),(5,4,'a1i');

ANALYZE;
""".strip()


def bitmap_setup_sql(table: str) -> str:
    """Exercise both sides of two 64-row boundaries and a partial final word."""
    null_ids = {1, 63, 64, 65, 127, 128, 129, 131}
    rows = ", ".join(f"({i}, {'NULL' if i in null_ids else i})" for i in range(1, 132))
    return f"CREATE TABLE {table} (id INT NOT NULL, v INT); INSERT INTO {table} VALUES {rows}; ANALYZE;"


ADVERSARIAL_QUERIES: list[QueryCase] = [
    # --- 3VL IN / NOT IN with NULLs vs non-null vs empty subquery ---
    QueryCase(
        qid="A01",
        suite="Adversarial",
        category="3VL NOT IN (List w/ NULL)",
        title="WHERE x NOT IN (1, 2, NULL) yields empty result under 3VL",
        sql="SELECT e_id FROM adv_emp WHERE d_id NOT IN (1, 2, NULL)",
    ),
    QueryCase(
        qid="A02",
        suite="Adversarial",
        category="3VL NOT IN (FALSE vs UNKNOWN)",
        title="CASE distinguishes FALSE vs UNKNOWN in d_id NOT IN (1, NULL)",
        sql="""SELECT e_id,
  CASE
    WHEN d_id NOT IN (1, NULL) THEN 'T'
    WHEN NOT (d_id NOT IN (1, NULL)) THEN 'F'
    ELSE 'U'
  END AS tri
FROM adv_emp
ORDER BY e_id ASC""",
    ),
    QueryCase(
        qid="A03",
        suite="Adversarial",
        category="3VL NOT IN (Subquery w/ NULL)",
        title="WHERE x NOT IN (SELECT nullable w/ NULL) yields empty result",
        sql="SELECT e_id FROM adv_emp WHERE d_id NOT IN (SELECT k FROM adv_null_list)",
    ),
    QueryCase(
        qid="A04",
        suite="Adversarial",
        category="3VL NOT IN (Non-Null Subquery)",
        title="WHERE x NOT IN (non-null subquery) keeps unmatched non-nulls, drops NULL lhs",
        sql="SELECT e_id, d_id FROM adv_emp WHERE d_id NOT IN (SELECT k FROM adv_nonnull_list) ORDER BY e_id ASC",
    ),
    QueryCase(
        qid="A05",
        suite="Adversarial",
        category="3VL NOT IN (Empty Subquery)",
        title="ANSI SQL: NULL NOT IN (empty subquery) evaluates TRUE for all rows",
        sql="SELECT e_id, d_id FROM adv_emp WHERE d_id NOT IN (SELECT v FROM adv_empty) ORDER BY e_id ASC",
    ),
    # --- Correlated EXISTS / NOT EXISTS ---
    QueryCase(
        qid="A06",
        suite="Adversarial",
        category="Correlated EXISTS (SELECT NULL)",
        title="EXISTS ignores SELECT NULL projection and checks row existence",
        sql="""SELECT d.d_id, d.d_name
FROM adv_dept d
WHERE EXISTS (
  SELECT NULL FROM adv_emp e WHERE e.d_id = d.d_id AND e.salary >= 100
)
ORDER BY d.d_id ASC""",
    ),
    QueryCase(
        qid="A07",
        suite="Adversarial",
        category="Correlated NOT EXISTS (NULL FK)",
        title="NOT EXISTS preserves NULL foreign key rows unlike NOT IN",
        sql="""SELECT e.e_id, e.d_id
FROM adv_emp e
WHERE NOT EXISTS (
  SELECT 1 FROM adv_dept d WHERE d.d_id = e.d_id
)
ORDER BY e.e_id ASC""",
    ),
    QueryCase(
        qid="A08",
        suite="Adversarial",
        category="EXISTS + NOT EXISTS Conjunction",
        title="Departments with >=1 employee and zero employees earning >=150",
        sql="""SELECT d.d_id, d.d_name
FROM adv_dept d
WHERE EXISTS (SELECT 1 FROM adv_emp e WHERE e.d_id = d.d_id)
  AND NOT EXISTS (SELECT 1 FROM adv_emp e2 WHERE e2.d_id = d.d_id AND e2.salary >= 150)
ORDER BY d.d_id ASC""",
    ),
    # --- LEFT JOIN ON vs WHERE & Null-Rejection / NULL=NULL Non-Match ---
    QueryCase(
        qid="A09",
        suite="Adversarial",
        category="LEFT JOIN Filter in ON",
        title="Filter in LEFT JOIN ON preserves unmatched outer rows with 0 count",
        sql="""SELECT d.d_id, COUNT(*) AS row_cnt, COUNT(e.e_id) AS emp_cnt, COALESCE(SUM(e.salary), 0) AS sal_sum
FROM adv_dept d
LEFT JOIN adv_emp e ON d.d_id = e.d_id AND e.active = TRUE
GROUP BY d.d_id
ORDER BY d.d_id ASC""",
    ),
    QueryCase(
        qid="A10",
        suite="Adversarial",
        category="LEFT JOIN Filter in WHERE",
        title="Null-rejecting WHERE predicate promotes LEFT JOIN and drops unmatched rows",
        sql="""SELECT d.d_id, COUNT(e.e_id) AS emp_cnt, SUM(e.salary) AS sal_sum
FROM adv_dept d
LEFT JOIN adv_emp e ON d.d_id = e.d_id
WHERE e.active = TRUE
GROUP BY d.d_id
ORDER BY d.d_id ASC""",
    ),
    QueryCase(
        qid="A11",
        suite="Adversarial",
        category="LEFT JOIN Anti-Join Idiom",
        title="LEFT JOIN ... WHERE rhs IS NULL isolates zero-match outer rows",
        sql="""SELECT d.d_id, d.d_name
FROM adv_dept d
LEFT JOIN adv_emp e ON d.d_id = e.d_id
WHERE e.e_id IS NULL
ORDER BY d.d_id ASC""",
    ),
    QueryCase(
        qid="A12",
        suite="Adversarial",
        category="LEFT JOIN Negated BETWEEN 3VL",
        title="WHERE NOT (rhs BETWEEN ...) rejects NULL-extended rows under 3VL",
        sql="""SELECT d.d_id, e.e_id, e.salary
FROM adv_dept d
LEFT JOIN adv_emp e ON d.d_id = e.d_id
WHERE NOT (e.salary BETWEEN 50 AND 150)
ORDER BY d.d_id ASC, e.e_id ASC""",
    ),
    QueryCase(
        qid="A13",
        suite="Adversarial",
        category="JOIN NULL = NULL Non-Match",
        title="INNER JOIN on nullable keys never matches NULL = NULL",
        sql="""SELECT e.e_id, nl.k
FROM adv_emp e
INNER JOIN adv_null_list nl ON e.d_id = nl.k
ORDER BY e.e_id ASC""",
    ),
    # --- COALESCE & CASE WHEN ---
    QueryCase(
        qid="A14",
        suite="Adversarial",
        category="Multi-Arg COALESCE",
        title="Cascading 3-arg COALESCE across LEFT JOIN plus all-NULL COALESCE",
        sql="""SELECT e.e_id, COALESCE(e.bonus, d.budget, -99.5) AS eff_amt, COALESCE(e.tier, NULL) AS maybe_tier
FROM adv_emp e
LEFT JOIN adv_dept d ON e.d_id = d.d_id
ORDER BY e.e_id ASC""",
    ),
    QueryCase(
        qid="A15",
        suite="Adversarial",
        category="Searched CASE WHEN + Omitted ELSE",
        title="CASE WHEN falls through UNKNOWN to ELSE or NULL when ELSE omitted",
        sql="""SELECT e_id,
  CASE WHEN salary > 100 THEN 'HIGH' WHEN salary <= 100 THEN 'LOW' ELSE 'NULL_SAL' END AS band,
  CASE WHEN bonus > 0.0 THEN 1 END AS pos_bonus
FROM adv_emp
ORDER BY e_id ASC""",
    ),
    QueryCase(
        qid="A16",
        suite="Adversarial",
        category="BOOL 3VL Truth Table",
        title="Three-valued BOOL column evaluation under NOT and OR IS NULL",
        sql="""SELECT e_id,
  CASE WHEN active THEN 'Y' WHEN NOT active THEN 'N' ELSE 'U' END AS act_state
FROM adv_emp
WHERE active OR active IS NULL
ORDER BY e_id ASC""",
    ),
    # --- HAVING with NULL SUM / AVG ---
    QueryCase(
        qid="A17",
        suite="Adversarial",
        category="HAVING SUM(col) IS NULL",
        title="HAVING SUM(a) IS NULL isolates groups whose non-key inputs are all NULL",
        sql="""SELECT grp, COUNT(*) AS cnt_all, COUNT(a) AS cnt_a, SUM(a) AS sum_a, AVG(f) AS avg_f
FROM adv_nums
GROUP BY grp
HAVING SUM(a) IS NULL
ORDER BY grp ASC""",
    ),
    QueryCase(
        qid="A18",
        suite="Adversarial",
        category="HAVING Non-Null SUM & Float AVG",
        title="HAVING filters out NULL SUM groups and computes repeating-decimal AVG",
        sql="""SELECT grp, SUM(a) AS sum_a, AVG(f) AS avg_f
FROM adv_nums
WHERE grp IS NOT NULL
GROUP BY grp
HAVING SUM(a) > 0 OR SUM(a) <= 0
ORDER BY grp ASC""",
    ),
    # --- ORDER BY + LIMIT / OFFSET & Nullable ORDER BY Alignment ---
    QueryCase(
        qid="A19",
        suite="Adversarial",
        category="ORDER BY + LIMIT + OFFSET",
        title="Multi-key ORDER BY expression with LIMIT and OFFSET slice",
        sql="""SELECT e_id, name, COALESCE(salary, -1) AS eff_sal
FROM adv_emp
ORDER BY eff_sal DESC, e_id ASC
LIMIT 3 OFFSET 2""",
    ),
    QueryCase(
        qid="A20",
        suite="Adversarial",
        category="Nullable ORDER BY ASC (NULLS LAST)",
        title="Nullable ORDER BY ASC places NULLs last (aligned w/ SQLite NULLS LAST)",
        sql="SELECT e_id, bonus FROM adv_emp ORDER BY bonus ASC, e_id ASC LIMIT 5 OFFSET 1",
        sqlite_sql="SELECT e_id, bonus FROM adv_emp ORDER BY bonus ASC NULLS LAST, e_id ASC LIMIT 5 OFFSET 1",
    ),
    QueryCase(
        qid="A21",
        suite="Adversarial",
        category="Nullable ORDER BY DESC (NULLS FIRST)",
        title="Nullable ORDER BY DESC places NULLs first (aligned w/ SQLite NULLS FIRST)",
        sql="SELECT e_id, bonus FROM adv_emp ORDER BY bonus DESC, e_id ASC LIMIT 5",
        sqlite_sql="SELECT e_id, bonus FROM adv_emp ORDER BY bonus DESC NULLS FIRST, e_id ASC LIMIT 5",
    ),
    # --- String < <= > >=, LIKE, and MIN / MAX on Strings ---
    QueryCase(
        qid="A22",
        suite="Adversarial",
        category="String < <= > >= != (Unordered)",
        title="Unordered lexical range & inequality predicates over ASCII strings",
        sql="SELECT s_id, code FROM adv_strings WHERE code >= 'A' AND code <= 'a' AND code != 'AA'",
    ),
    QueryCase(
        qid="A23",
        suite="Adversarial",
        category="Case-Sensitive LIKE & NOT LIKE",
        title="Case-sensitive LIKE and NOT LIKE with % and _ wildcards",
        sql="""SELECT s_id, pat_target
FROM adv_strings
WHERE pat_target LIKE 'foo_bar'
   OR (pat_target LIKE 'A%Z' AND pat_target NOT LIKE 'A_Z')
ORDER BY s_id ASC""",
    ),
    QueryCase(
        qid="A24",
        suite="Adversarial",
        category="MIN / MAX on Strings + NULL Group",
        title="Grouped lexical MIN and MAX on strings including all-NULL group",
        sql="""SELECT grp, COUNT(*) AS n_rows, COUNT(code) AS n_nonnull, MIN(code) AS min_s, MAX(code) AS max_s
FROM adv_strings
GROUP BY grp
ORDER BY grp ASC""",
    ),
    # --- DISTINCT (SELECT DISTINCT & Aggregate DISTINCT) ---
    QueryCase(
        qid="A25",
        suite="Adversarial",
        category="SELECT DISTINCT w/ NULLs (Unordered)",
        title="Unordered SELECT DISTINCT collapses duplicate (key, NULL) & (NULL, key) rows",
        sql="SELECT DISTINCT grp, a FROM adv_nums",
    ),
    QueryCase(
        qid="A26",
        suite="Adversarial",
        category="COUNT(DISTINCT) & SUM(DISTINCT)",
        title="Grouped COUNT(DISTINCT) and SUM(DISTINCT) deduplicate values & ignore NULLs",
        sql="""SELECT grp, COUNT(*) AS c_all, COUNT(DISTINCT a) AS cd_a, SUM(DISTINCT a) AS sd_a
FROM adv_nums
WHERE grp IS NOT NULL
GROUP BY grp
ORDER BY grp ASC""",
    ),
    # --- Empty-Result Scalar vs Grouped Aggregation ---
    QueryCase(
        qid="A27",
        suite="Adversarial",
        category="Empty-Input Scalar Aggregation",
        title="Scalar COUNT/SUM/AVG/MIN/MAX over 0 matching rows emits 1 summary row",
        sql="""SELECT COUNT(*) AS c_star, COUNT(a) AS c_a, SUM(a) AS s_a, AVG(a) AS avg_a, MIN(a) AS min_a, MAX(a) AS max_a
FROM adv_nums
WHERE a > 999999""",
    ),
    QueryCase(
        qid="A28",
        suite="Adversarial",
        category="Empty-Input Grouped Aggregation",
        title="GROUP BY aggregation over 0 matching rows emits 0 rows",
        sql="SELECT grp, COUNT(*) AS c_star, SUM(a) AS s_a FROM adv_nums WHERE a > 999999 GROUP BY grp",
    ),
    # --- Negative Numbers, NULL Group Key, IS NULL / IS NOT NULL & Kleene 3VL ---
    QueryCase(
        qid="A29",
        suite="Adversarial",
        category="Negative Arithmetic, Div & Mod",
        title="Unary negation, truncating negative integer division, and modulo",
        sql="""SELECT n_id, -a AS neg_a, a / b AS quot, a % b AS rem
FROM adv_nums
WHERE b IS NOT NULL AND a IS NOT NULL
ORDER BY n_id ASC""",
    ),
    QueryCase(
        qid="A30",
        suite="Adversarial",
        category="GROUP BY w/ Negative & NULL Keys",
        title="Unordered GROUP BY coalesces NULL group keys alongside negative Int32 keys",
        sql="SELECT grp, COUNT(*) AS cnt, SUM(b) AS sum_b, MIN(a) AS min_a, MAX(a) AS max_a FROM adv_nums GROUP BY grp",
    ),
    QueryCase(
        qid="A31",
        suite="Adversarial",
        category="IS NULL + Kleene 3VL (Unordered)",
        title="Compound (a + b) IS NULL with NOT (UNKNOWN AND FALSE) = TRUE",
        sql="SELECT n_id, grp, a, b FROM adv_nums WHERE (a + b) IS NULL AND NOT (a = 999 AND 1 = 0)",
    ),
    QueryCase(
        qid="A32",
        suite="Adversarial",
        category="Derived Subquery + Large OFFSET",
        title="Derived table in FROM with OFFSET past total row count returns 0 rows",
        sql="""SELECT sub.d_id, sub.c
FROM (SELECT d_id, COUNT(*) AS c FROM adv_emp WHERE d_id IS NOT NULL GROUP BY d_id) AS sub
ORDER BY sub.d_id ASC
LIMIT 5 OFFSET 10""",
    ),
    QueryCase(
        qid="A33",
        suite="Adversarial",
        category="Scalar Agg + HAVING on Empty Input",
        title="Scalar aggregation with HAVING COUNT(*) > 0 over 0 rows emits 0 rows",
        sql="SELECT COUNT(*) AS c, SUM(salary) AS s FROM adv_emp WHERE salary > 999999 HAVING COUNT(*) > 0",
    ),
    QueryCase(
        qid="A34",
        suite="Adversarial",
        category="ORDER BY + LIMIT 0",
        title="LIMIT 0 returns empty result while preserving projected column arity",
        sql="SELECT e_id, name, salary FROM adv_emp ORDER BY e_id ASC LIMIT 0",
    ),
    QueryCase(
        qid="A35",
        suite="Adversarial",
        category="LEFT JOIN Always-False PK ON Filter",
        title="LEFT JOIN to dense PK table with contradicting ON filter keeps all outer rows",
        sql="""SELECT e.e_id, COUNT(d.d_id) AS matched_dept
FROM adv_emp e
LEFT JOIN adv_dept d ON e.d_id = d.d_id AND d.d_id > 999
GROUP BY e.e_id
ORDER BY e.e_id ASC""",
    ),
    QueryCase(
        qid="A36",
        suite="Adversarial",
        category="Mixed NULL/Non-Null String MIN/MAX",
        title="MIN and MAX on nullable string column ignore NULLs within mixed groups",
        sql="""SELECT d_id, COUNT(*) AS n_all, COUNT(tier) AS n_tier, MIN(tier) AS min_t, MAX(tier) AS max_t
FROM adv_emp
WHERE d_id IS NOT NULL
GROUP BY d_id
ORDER BY d_id ASC""",
    ),
    # --- JOIN ... USING (col, ...) surface (INNER / LEFT / chained / qualified hidden cols) ---
    QueryCase(
        qid="A37",
        suite="Adversarial",
        category="INNER JOIN USING (single col)",
        title="SELECT * over INNER JOIN USING (k1) emits one coalesced k1 column",
        sql="SELECT * FROM adv_u_l l JOIN adv_u_r r USING (k1)",
    ),
    QueryCase(
        qid="A38",
        suite="Adversarial",
        category="LEFT JOIN USING (single col)",
        title="LEFT JOIN USING (k1) preserves unmatched left rows and NULL-pads right",
        sql="SELECT * FROM adv_u_l l LEFT JOIN adv_u_r r USING (k1)",
    ),
    QueryCase(
        qid="A39",
        suite="Adversarial",
        category="INNER JOIN USING (multi col)",
        title="INNER JOIN USING (k1, k2) equates both keys and hides both right keys",
        sql="SELECT * FROM adv_u_l l JOIN adv_u_r r USING (k1, k2)",
    ),
    QueryCase(
        qid="A40",
        suite="Adversarial",
        category="LEFT JOIN USING (multi col)",
        title="LEFT JOIN USING (k1, k2) pairs only matching multi-key tuples",
        sql="SELECT * FROM adv_u_l l LEFT JOIN adv_u_r r USING (k1, k2)",
    ),
    QueryCase(
        qid="A41",
        suite="Adversarial",
        category="USING unqualified vs qualified cols",
        title="Unqualified k1/k2 resolves to left side while qualified r.k1/r.k2 stay accessible",
        sql="""SELECT k1, l.k1 AS lk1, r.k1 AS rk1, k2, l.k2 AS lk2, r.k2 AS rk2, lv, rv
FROM adv_u_l l LEFT JOIN adv_u_r r USING (k1, k2)""",
    ),
    QueryCase(
        qid="A42",
        suite="Adversarial",
        category="Chained JOIN USING (3-way)",
        title="Chained USING joins collapse each right-side key column exactly once",
        sql="""SELECT *
FROM adv_u_l l
JOIN adv_u_r r USING (k1)
JOIN adv_u_m m USING (k1)""",
    ),
    QueryCase(
        qid="A43",
        suite="Adversarial",
        category="LEFT JOIN USING chain + COUNT",
        title="LEFT JOIN USING chain followed by grouped COUNT on unqualified key",
        sql="""SELECT k1, COUNT(*) AS cnt, COUNT(r.k1) AS matched_r, COUNT(m.mv) AS matched_m
FROM adv_u_l l
LEFT JOIN adv_u_r r USING (k1)
LEFT JOIN adv_u_m m USING (k1)
GROUP BY k1""",
    ),
    QueryCase(
        qid="A44",
        suite="Adversarial",
        category="LEFT JOIN USING WHERE unqualified",
        title="WHERE unqualified k1 = 1 filters merged left key, preserving left row",
        sql="SELECT * FROM adv_u_l l LEFT JOIN adv_u_r r USING (k1) WHERE k1 = 1",
    ),
    QueryCase(
        qid="A45",
        suite="Adversarial",
        category="LEFT JOIN USING WHERE right key IS NULL",
        title="WHERE qualified r.k1 IS NULL selects unmatched LEFT JOIN USING rows",
        sql="SELECT * FROM adv_u_l l LEFT JOIN adv_u_r r USING (k1) WHERE r.k1 IS NULL",
    ),
    QueryCase(
        qid="A46",
        suite="Adversarial",
        category="LEFT JOIN USING WHERE merged key IS NULL",
        title="WHERE unqualified k1 IS NULL selects left NULL key, unlike r.k1 IS NULL",
        sql="SELECT * FROM adv_u_l l LEFT JOIN adv_u_r r USING (k1) WHERE k1 IS NULL",
    ),
    QueryCase(
        qid="A47",
        suite="Adversarial",
        category="LEFT JOIN USING WHERE right key = const",
        title="Null-rejecting r.k1 = 1 drops unmatched LEFT JOIN rows",
        sql="SELECT * FROM adv_u_l l LEFT JOIN adv_u_r r USING (k1) WHERE r.k1 = 1",
    ),
    QueryCase(
        qid="A48",
        suite="Adversarial",
        category="USING with table wildcards",
        title="d.* and e.* keep each side's qualified USING column",
        sql="SELECT l.*, r.* FROM adv_u_l l JOIN adv_u_r r USING (k1)",
    ),
    QueryCase(
        qid="A49",
        suite="Adversarial",
        category="USING over derived subquery",
        title="JOIN USING between a derived table and base table",
        sql="""SELECT s.k1, s.lv, r.rv
FROM (SELECT k1, lv FROM adv_u_l WHERE k1 IS NOT NULL) AS s
JOIN adv_u_r r USING (k1)""",
    ),
    QueryCase(
        qid="A50",
        suite="Adversarial",
        category="USING + LEFT JOIN + GROUP BY/HAVING",
        title="Grouped aggregate over LEFT JOIN USING with HAVING",
        sql="""SELECT l.k1, COUNT(*) AS cnt, SUM(CASE WHEN r.rv IS NULL THEN 1 ELSE 0 END) AS nulls
FROM adv_u_l l
LEFT JOIN adv_u_r r USING (k1)
GROUP BY l.k1
HAVING COUNT(*) >= 1""",
    ),
    QueryCase(
        qid="A51",
        suite="Adversarial",
        category="USING + ORDER BY select alias",
        title="ORDER BY alias of unqualified merged USING column",
        sql="""SELECT k1 AS kk, r.rv
FROM adv_u_l l
JOIN adv_u_r r USING (k1)
ORDER BY kk ASC, r.rv ASC""",
    ),
    QueryCase(
        qid="A52",
        suite="Adversarial",
        category="USING case-insensitive identifier",
        title="USING (K1) matches lowercase column k1",
        sql="SELECT k1, COUNT(*) FROM adv_u_l l JOIN adv_u_r r USING (K1) GROUP BY k1",
    ),
    QueryCase(
        qid="A53",
        suite="Adversarial",
        category="CROSS JOIN ... USING",
        title="CROSS JOIN with USING behaves as equi-join (SQLite-compatible)",
        sql="SELECT * FROM adv_u_l l CROSS JOIN adv_u_r r USING (k1)",
    ),
    # --- Non-Recursive CTE (`WITH ... AS (...)`) ---
    QueryCase(
        qid="A54",
        suite="Adversarial",
        category="CTE Single + Join",
        title="Single CTE filtered on salary joined to base table",
        sql="""WITH high_earners AS (
  SELECT e_id, d_id, salary FROM adv_emp WHERE salary >= 100
)
SELECT h.e_id, h.salary, d.d_name
FROM high_earners h
JOIN adv_dept d ON h.d_id = d.d_id
ORDER BY h.e_id ASC""",
    ),
    QueryCase(
        qid="A55",
        suite="Adversarial",
        category="CTE Chained + Aggregate",
        title="Chained CTEs with GROUP BY and outer HAVING-style filter",
        sql="""WITH dept_totals AS (
  SELECT d_id, COUNT(*) AS cnt, SUM(salary) AS total
  FROM adv_emp
  WHERE d_id IS NOT NULL
  GROUP BY d_id
),
big_depts AS (
  SELECT d_id, cnt, total FROM dept_totals WHERE cnt >= 2
)
SELECT b.d_id, b.cnt, b.total
FROM big_depts b
ORDER BY b.d_id ASC""",
    ),
    QueryCase(
        qid="A56",
        suite="Adversarial",
        category="CTE Self-Join (Two Refs)",
        title="Same CTE referenced twice with aliases produces fresh column identities",
        sql="""WITH emp_pairs AS (
  SELECT e_id, d_id FROM adv_emp WHERE d_id IS NOT NULL
)
SELECT a.e_id AS e1, b.e_id AS e2
FROM emp_pairs a
JOIN emp_pairs b ON a.d_id = b.d_id AND a.e_id < b.e_id
ORDER BY a.e_id ASC, b.e_id ASC""",
    ),
    QueryCase(
        qid="A57",
        suite="Adversarial",
        category="CTE ORDER BY + LIMIT",
        title="CTE with ORDER BY/LIMIT consumed by outer scalar aggregation",
        sql="""WITH top_sal AS (
  SELECT e_id, salary FROM adv_emp WHERE salary IS NOT NULL ORDER BY salary DESC LIMIT 3
)
SELECT COUNT(*) AS n, SUM(salary) AS s FROM top_sal""",
    ),
    QueryCase(
        qid="A58",
        suite="Adversarial",
        category="CTE + NULL/3VL Filter",
        title="CTE over BOOL predicate with outer IS NULL OR equality filter",
        sql="""WITH active_emp AS (
  SELECT e_id, d_id, active, tier FROM adv_emp WHERE active = TRUE
)
SELECT a.e_id, a.tier
FROM active_emp a
WHERE a.d_id IS NULL OR a.tier = 'SR'
ORDER BY a.e_id ASC""",
    ),
    QueryCase(
        qid="A59",
        suite="Adversarial",
        category="Nested WITH in IN Subquery",
        title="WITH clause nested inside an IN subquery",
        sql="""SELECT e_id FROM adv_emp
WHERE d_id IN (WITH d AS (SELECT d_id FROM adv_dept WHERE budget > 0) SELECT d_id FROM d)
ORDER BY e_id ASC""",
    ),
    # --- Set operations: UNION [ALL] / INTERSECT / EXCEPT ---
    QueryCase(
        qid="A60",
        suite="Adversarial",
        category="Set Op: UNION NULL Dedup",
        title="UNION deduplicates rows and treats NULL as equal to NULL",
        sql="SELECT k FROM adv_null_list UNION SELECT k FROM adv_null_list ORDER BY 1 ASC",
        sqlite_sql="SELECT k FROM adv_null_list UNION SELECT k FROM adv_null_list ORDER BY 1 ASC NULLS LAST",
    ),
    QueryCase(
        qid="A61",
        suite="Adversarial",
        category="Set Op: UNION ALL Bag",
        title="UNION ALL preserves duplicate rows and NULL multiplicities",
        sql="SELECT k FROM adv_null_list UNION ALL SELECT k FROM adv_null_list ORDER BY 1 ASC",
        sqlite_sql="SELECT k FROM adv_null_list UNION ALL SELECT k FROM adv_null_list ORDER BY 1 ASC NULLS LAST",
    ),
    QueryCase(
        qid="A62",
        suite="Adversarial",
        category="Set Op: INTERSECT NULL Equality",
        title="INTERSECT matches NULL with NULL and removes duplicates",
        sql="SELECT k FROM adv_null_list INTERSECT SELECT k FROM adv_null_list ORDER BY 1 ASC",
        sqlite_sql="SELECT k FROM adv_null_list INTERSECT SELECT k FROM adv_null_list ORDER BY 1 ASC NULLS LAST",
    ),
    QueryCase(
        qid="A63",
        suite="Adversarial",
        category="Set Op: EXCEPT Keeps NULL",
        title="EXCEPT removes matching non-null keys while preserving unmatched NULL",
        sql="SELECT k FROM adv_null_list EXCEPT SELECT k FROM adv_nonnull_list ORDER BY 1 ASC",
        sqlite_sql="SELECT k FROM adv_null_list EXCEPT SELECT k FROM adv_nonnull_list ORDER BY 1 ASC NULLS LAST",
    ),
    QueryCase(
        qid="A64",
        suite="Adversarial",
        category="Set Op: EXCEPT Empty Result",
        title="EXCEPT returns zero rows when left is a subset of right",
        sql="SELECT k FROM adv_nonnull_list EXCEPT SELECT k FROM adv_null_list ORDER BY 1 ASC",
    ),
    QueryCase(
        qid="A65",
        suite="Adversarial",
        category="Set Op: UNION Column Names",
        title="UNION takes output column names from the leftmost SELECT",
        sql="SELECT d_id AS x FROM adv_dept UNION SELECT e_id AS y FROM adv_emp ORDER BY x ASC",
    ),
    QueryCase(
        qid="A66",
        suite="Adversarial",
        category="Set Op: Compound ORDER/LIMIT/OFFSET",
        title="UNION with compound ORDER BY DESC, LIMIT and OFFSET",
        sql="SELECT d_id AS x FROM adv_dept UNION SELECT e_id FROM adv_emp ORDER BY x DESC LIMIT 3 OFFSET 1",
    ),
    QueryCase(
        qid="A67",
        suite="Adversarial",
        category="Set Op: UNION ALL Tail Slice",
        title="UNION ALL with compound ORDER BY ASC, LIMIT and OFFSET",
        sql="SELECT d_id AS x FROM adv_dept UNION ALL SELECT d_id FROM adv_dept ORDER BY x ASC LIMIT 5 OFFSET 2",
    ),
    QueryCase(
        qid="A68",
        suite="Adversarial",
        category="Set Op: Left-Associative Chain",
        title="Compound operators evaluate left-to-right (UNION then INTERSECT)",
        sql="SELECT 1 AS x UNION SELECT 2 INTERSECT SELECT 2 ORDER BY x ASC",
    ),
    QueryCase(
        qid="A69",
        suite="Adversarial",
        category="Set Op: EXCEPT then UNION",
        title="Chained EXCEPT followed by UNION preserves distinct semantics",
        sql="SELECT d_id FROM adv_dept EXCEPT SELECT d_id FROM adv_emp UNION SELECT 99 ORDER BY 1 ASC",
    ),
    QueryCase(
        qid="A70",
        suite="Adversarial",
        category="Set Op: Aggregates in Branches",
        title="UNION ALL combines scalar aggregate branches with compound ORDER BY",
        sql="SELECT COUNT(*) AS c FROM adv_emp WHERE salary IS NOT NULL UNION ALL SELECT COUNT(*) FROM adv_dept WHERE budget IS NOT NULL ORDER BY c ASC",
    ),
    QueryCase(
        qid="A71",
        suite="Adversarial",
        category="Set Op: INTERSECT Dedup Left",
        title="INTERSECT removes duplicate left rows before emitting matches",
        sql="SELECT d_id FROM adv_emp INTERSECT SELECT d_id FROM adv_dept ORDER BY 1 ASC",
    ),
    QueryCase(
        qid="A72",
        suite="Adversarial",
        category="Set Op: EXCEPT Dedup Left",
        title="EXCEPT emits unmatched NULL once despite duplicate left rows",
        sql="SELECT d_id FROM adv_emp EXCEPT SELECT d_id FROM adv_dept ORDER BY 1 ASC",
        sqlite_sql="SELECT d_id FROM adv_emp EXCEPT SELECT d_id FROM adv_dept ORDER BY 1 ASC NULLS LAST",
    ),
    # --- LIMIT / OFFSET Boundary Cases ---
    QueryCase(
        qid="A73",
        suite="Adversarial",
        category="LIMIT 0 (No ORDER BY)",
        title="LIMIT 0 on an unordered join returns zero rows with projected arity",
        sql="""SELECT e.e_id, d.d_name
FROM adv_emp e
JOIN adv_dept d ON e.d_id = d.d_id
LIMIT 0""",
    ),
    QueryCase(
        qid="A74",
        suite="Adversarial",
        category="LIMIT INT32_MAX + OFFSET",
        title="LIMIT 2147483647 with OFFSET 2 must not overflow s_lo + limit",
        sql="""SELECT e_id, name
FROM adv_emp
ORDER BY e_id ASC
LIMIT 2147483647 OFFSET 2""",
    ),
    QueryCase(
        qid="A75",
        suite="Adversarial",
        category="OFFSET INT32_MAX",
        title="OFFSET 2147483647 past row count returns zero rows without wraparound",
        sql="""SELECT e_id
FROM adv_emp
ORDER BY e_id ASC
LIMIT 2147483647 OFFSET 2147483647""",
    ),
    QueryCase(
        qid="A76",
        suite="Adversarial",
        category="LIMIT 0 + OFFSET",
        title="LIMIT 0 with non-zero OFFSET returns zero rows",
        sql="""SELECT e_id
FROM adv_emp
ORDER BY e_id ASC
LIMIT 0 OFFSET 3""",
    ),
    QueryCase(
        qid="A77",
        suite="Adversarial",
        category="OFFSET == Row Count",
        title="OFFSET equal to total row count returns zero rows",
        sql="""SELECT e_id, name
FROM adv_emp
ORDER BY e_id ASC
LIMIT 5 OFFSET 6""",
    ),
    # --- NULL Ordering & Multi-Key Tie-Breaking ---
    QueryCase(
        qid="A78",
        suite="Adversarial",
        category="Multi-Key Nullable ORDER BY + Slice",
        title="Multi-key ORDER BY with NULLs and ties aligns ASC NULLS LAST / DESC NULLS FIRST",
        sql="""SELECT e_id, bonus, salary
FROM adv_emp
ORDER BY bonus ASC, salary DESC, e_id ASC
LIMIT 4 OFFSET 1""",
        sqlite_sql="""SELECT e_id, bonus, salary
FROM adv_emp
ORDER BY bonus ASC NULLS LAST, salary DESC NULLS FIRST, e_id ASC
LIMIT 4 OFFSET 1""",
    ),
    QueryCase(
        qid="A79",
        suite="Adversarial",
        category="Nullable String ORDER BY + Slice",
        title="Nullable string ORDER BY ASC (NULLS LAST) with tie-break and OFFSET",
        sql="""SELECT s_id, code
FROM adv_strings
ORDER BY code ASC, s_id DESC
LIMIT 5 OFFSET 2""",
        sqlite_sql="""SELECT s_id, code
FROM adv_strings
ORDER BY code ASC NULLS LAST, s_id DESC
LIMIT 5 OFFSET 2""",
    ),
    QueryCase(
        qid="A80",
        suite="Adversarial",
        category="Nullable String ORDER BY DESC (NULLS FIRST)",
        title="Nullable string ORDER BY DESC places NULLs first with LIMIT",
        sql="""SELECT s_id, code
FROM adv_strings
ORDER BY code DESC, s_id ASC
LIMIT 4""",
        sqlite_sql="""SELECT s_id, code
FROM adv_strings
ORDER BY code DESC NULLS FIRST, s_id ASC
LIMIT 4""",
    ),
    # --- Empty Table / Empty Join ---
    QueryCase(
        qid="A81",
        suite="Adversarial",
        category="Inner Join Empty Table",
        title="INNER JOIN against an empty table yields zero rows",
        sql="""SELECT e.e_id, x.id
FROM adv_emp e
JOIN adv_empty x ON e.e_id = x.id
ORDER BY e.e_id ASC""",
    ),
    QueryCase(
        qid="A82",
        suite="Adversarial",
        category="LEFT JOIN Empty Table",
        title="LEFT JOIN against an empty table preserves all outer rows with NULL extension",
        sql="""SELECT e.e_id, x.id, x.v, x.label
FROM adv_emp e
LEFT JOIN adv_empty x ON e.e_id = x.id
ORDER BY e.e_id ASC""",
    ),
    QueryCase(
        qid="A83",
        suite="Adversarial",
        category="Scalar Agg over Empty Join",
        title="Scalar COUNT/SUM over an empty inner join emits one summary row",
        sql="""SELECT COUNT(*) AS c_star, COUNT(x.id) AS c_id, SUM(x.v) AS s_v
FROM adv_emp e
JOIN adv_empty x ON e.e_id = x.id""",
    ),
    QueryCase(
        qid="A84",
        suite="Adversarial",
        category="Empty Table Scalar Aggregation",
        title="Scalar COUNT/SUM/AVG/MIN/MAX over a truly empty table emits one row",
        sql="""SELECT COUNT(*) AS c_star, COUNT(v) AS c_v, SUM(v) AS s_v, AVG(v) AS a_v, MIN(v) AS min_v, MAX(v) AS max_v
FROM adv_empty""",
    ),
    QueryCase(
        qid="A85",
        suite="Adversarial",
        category="Empty Table DISTINCT + ORDER BY",
        title="DISTINCT with ORDER BY and LIMIT over an empty table yields zero rows",
        sql="""SELECT DISTINCT v
FROM adv_empty
ORDER BY v ASC
LIMIT 5""",
    ),
    # --- Duplicate Keys & Many-to-Many Joins ---
    QueryCase(
        qid="A86",
        suite="Adversarial",
        category="Duplicate Keys Self-Join",
        title="Many-to-many self-join on duplicate keys emits all 3x3 pairs",
        sql="""SELECT n1.n_id AS a_id, n2.n_id AS b_id
FROM adv_nums n1
JOIN adv_nums n2 ON n1.grp = n2.grp
WHERE n1.grp = -10
ORDER BY n1.n_id ASC, n2.n_id ASC""",
    ),
    QueryCase(
        qid="A87",
        suite="Adversarial",
        category="Duplicate Keys Join + GROUP BY",
        title="Duplicate-key join aggregated by group excludes NULL join keys",
        sql="""SELECT n1.grp, COUNT(*) AS pairs
FROM adv_nums n1
JOIN adv_nums n2 ON n1.grp = n2.grp
GROUP BY n1.grp
ORDER BY n1.grp ASC""",
    ),
    QueryCase(
        qid="A88",
        suite="Adversarial",
        category="LEFT JOIN Duplicate Keys + NULL Extension",
        title="LEFT JOIN to duplicate-key table preserves unmatched outer rows with NULLs",
        sql="""SELECT d.d_id, n.n_id
FROM adv_dept d
LEFT JOIN adv_nums n ON d.d_id = n.grp
ORDER BY d.d_id ASC, n.n_id ASC""",
        sqlite_sql="""SELECT d.d_id, n.n_id
FROM adv_dept d
LEFT JOIN adv_nums n ON d.d_id = n.grp
ORDER BY d.d_id ASC, n.n_id ASC NULLS LAST""",
    ),
    QueryCase(
        qid="A89",
        suite="Adversarial",
        category="Duplicate Keys + NULL Join Key Non-Match",
        title="INNER JOIN on duplicate keys never matches NULL = NULL",
        sql="""SELECT e.e_id, n.n_id
FROM adv_emp e
JOIN adv_nums n ON e.d_id = n.grp
ORDER BY e.e_id ASC, n.n_id ASC""",
    ),
    # --- String Boundaries & Empty Strings ---
    QueryCase(
        qid="A90",
        suite="Adversarial",
        category="String Boundary Empty & Lexical Range",
        title="Lexical range ['' , 'B') includes empty string and numeric strings before 'A'",
        sql="""SELECT s_id, code
FROM adv_strings
WHERE code >= '' AND code < 'B'
ORDER BY code ASC, s_id ASC""",
    ),
    QueryCase(
        qid="A91",
        suite="Adversarial",
        category="Empty String vs NULL Predicate",
        title="code = '' OR code IS NULL separates empty string from NULL values",
        sql="""SELECT s_id, code
FROM adv_strings
WHERE code = '' OR code IS NULL
ORDER BY s_id ASC""",
    ),
    QueryCase(
        qid="A92",
        suite="Adversarial",
        category="GROUP BY Empty String & NULL Keys",
        title="GROUP BY keeps empty string and NULL as distinct groups",
        sql="""SELECT code, COUNT(*) AS cnt
FROM adv_strings
GROUP BY code
ORDER BY code ASC""",
        sqlite_sql="""SELECT code, COUNT(*) AS cnt
FROM adv_strings
GROUP BY code
ORDER BY code ASC NULLS LAST""",
    ),
    QueryCase(
        qid="A93",
        suite="Adversarial",
        category="LIKE '%' Matches Empty String",
        title="LIKE '%' matches empty string but excludes NULL",
        sql="""SELECT s_id, code
FROM adv_strings
WHERE code LIKE '%'
ORDER BY s_id ASC""",
    ),
    # --- Duplicate IN Lists & HAVING Slice ---
    QueryCase(
        qid="A94",
        suite="Adversarial",
        category="Duplicate IN List Values",
        title="IN list with duplicate literals does not duplicate matching rows",
        sql="""SELECT e_id, d_id
FROM adv_emp
WHERE d_id IN (1, 1, 2, 2)
ORDER BY e_id ASC""",
    ),
    QueryCase(
        qid="A95",
        suite="Adversarial",
        category="Duplicate NOT IN List Values",
        title="NOT IN list with duplicate literals keeps 3VL NULL rejection",
        sql="""SELECT e_id, d_id
FROM adv_emp
WHERE d_id NOT IN (1, 1, 2)
ORDER BY e_id ASC""",
    ),
    QueryCase(
        qid="A96",
        suite="Adversarial",
        category="HAVING + LIMIT/OFFSET on Grouped Agg",
        title="HAVING filter combined with nullable GROUP BY ordering and LIMIT/OFFSET",
        sql="""SELECT grp, COUNT(*) AS cnt
FROM adv_nums
GROUP BY grp
HAVING COUNT(*) >= 2
ORDER BY grp ASC
LIMIT 2 OFFSET 1""",
        sqlite_sql="""SELECT grp, COUNT(*) AS cnt
FROM adv_nums
GROUP BY grp
HAVING COUNT(*) >= 2
ORDER BY grp ASC NULLS LAST
LIMIT 2 OFFSET 1""",
    ),

    # --- Round 10: RIGHT JOIN / FULL OUTER JOIN (A97-A109) ---
    QueryCase(
        qid="A97",
        suite="Adversarial",
        category="RIGHT JOIN / Basic ON",
        title="RIGHT JOIN 基础 ON",
        sql="""SELECT l.k AS lk, l.lv, r.k AS rk, r.rv
FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k
ORDER BY COALESCE(r.k, 999) ASC, r.rv ASC, COALESCE(l.lv, '') ASC""",
    ),
    QueryCase(
        qid="A98",
        suite="Adversarial",
        category="RIGHT JOIN / ON Predicate 3VL",
        title="RIGHT JOIN ON 非键过滤 + 3VL",
        sql="""SELECT l.k AS lk, r.k AS rk, r.rv
FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k AND l.lv <> 'L2b'
ORDER BY COALESCE(r.k, 999) ASC, r.rv ASC, COALESCE(l.lv, '') ASC""",
    ),
    QueryCase(
        qid="A99",
        suite="Adversarial",
        category="RIGHT JOIN / WHERE Null-Rejecting Left",
        title="RIGHT JOIN + WHERE 左表 null-rejecting",
        sql="""SELECT l.k, r.k, r.rv
FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k
WHERE l.k IS NOT NULL
ORDER BY r.k ASC, r.rv ASC""",
    ),
    QueryCase(
        qid="A100",
        suite="Adversarial",
        category="RIGHT JOIN / WHERE Preserved Side Filter",
        title="RIGHT JOIN + WHERE 右表过滤",
        sql="""SELECT l.k, r.k, r.rv
FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k
WHERE r.k >= 3
ORDER BY r.k ASC, r.rv ASC""",
    ),
    QueryCase(
        qid="A101",
        suite="Adversarial",
        category="RIGHT JOIN / USING (single col)",
        title="RIGHT JOIN USING 单列",
        sql="""SELECT * FROM adv_rj_l l RIGHT JOIN adv_rj_r r USING (k)
ORDER BY COALESCE(k, 999) ASC, COALESCE(lv, '') ASC, COALESCE(rv, '') ASC""",
        check_columns=True,
    ),
    QueryCase(
        qid="A102",
        suite="Adversarial",
        category="RIGHT JOIN / USING (multi col)",
        title="RIGHT JOIN USING 多列",
        sql="""SELECT * FROM adv_u_l l RIGHT JOIN adv_u_r r USING (k1, k2)
ORDER BY COALESCE(k1, 999) ASC, COALESCE(k2, 999) ASC, COALESCE(rv, '') ASC""",
        check_columns=True,
    ),
    QueryCase(
        qid="A103",
        suite="Adversarial",
        category="RIGHT JOIN / Chained 3-Way",
        title="RIGHT JOIN 链式 3 表",
        sql="""SELECT l.k AS lk, r.k AS rk, m.k1 AS mk, m.mv
FROM adv_rj_l l
RIGHT JOIN adv_rj_r r ON l.k = r.k
RIGHT JOIN adv_u_m m ON r.k = m.k1
ORDER BY COALESCE(m.k1, 999) ASC, COALESCE(r.rv, '') ASC, COALESCE(l.lv, '') ASC""",
    ),
    QueryCase(
        qid="A104",
        suite="Adversarial",
        category="FULL OUTER JOIN / Basic ON",
        title="FULL OUTER JOIN 基础 ON",
        sql="""SELECT l.k AS lk, l.lv, r.k AS rk, r.rv
FROM adv_rj_l l FULL OUTER JOIN adv_rj_r r ON l.k = r.k
ORDER BY COALESCE(l.k, r.k, 999) ASC, COALESCE(l.lv, '') ASC, COALESCE(r.rv, '') ASC""",
    ),
    QueryCase(
        qid="A105",
        suite="Adversarial",
        category="FULL OUTER JOIN / USING",
        title="FULL OUTER JOIN USING",
        sql="""SELECT * FROM adv_rj_l l FULL OUTER JOIN adv_rj_r r USING (k)
ORDER BY COALESCE(k, 999) ASC, COALESCE(lv, '') ASC, COALESCE(rv, '') ASC""",
        check_columns=True,
    ),
    QueryCase(
        qid="A106",
        suite="Adversarial",
        category="FULL OUTER JOIN / WHERE Unmatched Only",
        title="FULL OUTER JOIN WHERE 仅未匹配行",
        sql="""SELECT l.k AS lk, r.k AS rk
FROM adv_rj_l l FULL OUTER JOIN adv_rj_r r ON l.k = r.k
WHERE l.k IS NULL OR r.k IS NULL
ORDER BY COALESCE(l.k, r.k, 999) ASC, COALESCE(l.lv, '') ASC, COALESCE(r.rv, '') ASC""",
    ),
    QueryCase(
        qid="A107",
        suite="Adversarial",
        category="FULL OUTER JOIN / Aggregate + NULL Group",
        title="FULL OUTER JOIN + 聚合 + NULL 分组",
        sql="""SELECT COALESCE(l.k, r.k) AS k, COUNT(*) AS cnt, COUNT(l.lv) AS lcnt, COUNT(r.rv) AS rcnt
FROM adv_rj_l l FULL OUTER JOIN adv_rj_r r ON l.k = r.k
GROUP BY COALESCE(l.k, r.k)
ORDER BY COALESCE(l.k, r.k, 999) ASC""",
    ),
    QueryCase(
        qid="A108",
        suite="Adversarial",
        category="FULL OUTER JOIN / Empty Right Table",
        title="FULL OUTER JOIN 空表",
        sql="""SELECT l.k, l.lv, x.id
FROM adv_rj_l l FULL OUTER JOIN adv_empty x ON l.k = x.id
ORDER BY COALESCE(l.k, 999) ASC, COALESCE(l.lv, '') ASC""",
    ),
    QueryCase(
        qid="A109",
        suite="Adversarial",
        category="RIGHT JOIN / Empty Right Table",
        title="RIGHT JOIN 空表",
        sql="""SELECT l.k, l.lv, x.id
FROM adv_rj_l l RIGHT JOIN adv_empty x ON l.k = x.id
ORDER BY COALESCE(l.k, 999) ASC""",
        check_columns=True,
    ),
    # --- Round 10: CREATE VIEW / INSERT ... SELECT (A110-A117) ---
    QueryCase(
        qid="A110",
        suite="Adversarial",
        category="VIEW / Basic + WHERE",
        title="CREATE VIEW 基础 + WHERE",
        sql="SELECT id, grp, val FROM adv_v_high ORDER BY id ASC",
        check_columns=True,
    ),
    QueryCase(
        qid="A111",
        suite="Adversarial",
        category="VIEW / Column List + Aggregate",
        title="CREATE VIEW 列名表 + 聚合",
        sql="SELECT g, total, n FROM adv_v_grp ORDER BY COALESCE(g, 'zzz') ASC",
        check_columns=True,
    ),
    QueryCase(
        qid="A112",
        suite="Adversarial",
        category="VIEW / Join View with Base Table",
        title="视图 JOIN 基表",
        setup_sql="""CREATE VIEW adv_v_join AS
SELECT e.e_id, e.name, d.d_name
FROM adv_emp e JOIN adv_dept d ON e.d_id = d.d_id;""",
        sql="""SELECT v.e_id, v.name, v.d_name
FROM adv_v_join v JOIN adv_dept d ON v.d_name = d.d_name
WHERE d.d_id <= 2
ORDER BY v.e_id ASC""",
        check_columns=True,
    ),
    QueryCase(
        qid="A113",
        suite="Adversarial",
        category="VIEW / Nested View",
        title="嵌套视图",
        setup_sql="""CREATE VIEW adv_v_nested AS
SELECT id, grp, val FROM adv_v_high WHERE grp IS NOT NULL;""",
        sql="SELECT id, grp, val FROM adv_v_nested ORDER BY id ASC",
        check_columns=True,
    ),
    QueryCase(
        qid="A114",
        suite="Adversarial",
        category="VIEW / Live Re-evaluation",
        title="视图实时性（基表 INSERT 后可见）",
        setup_sql="""CREATE TABLE adv_v_live (id INT NOT NULL, v INT);
INSERT INTO adv_v_live VALUES (1,10),(2,20);
CREATE VIEW adv_v_live_sum AS SELECT COUNT(*) AS c, SUM(v) AS s FROM adv_v_live;
INSERT INTO adv_v_live VALUES (3,30);""",
        sql="SELECT c, s FROM adv_v_live_sum",
        check_columns=True,
    ),
    QueryCase(
        qid="A115",
        suite="Adversarial",
        category="INSERT SELECT / Column List + View Source",
        title="INSERT ... SELECT 列名表 + 视图源",
        setup_sql="""CREATE TABLE adv_ins_1 (id INT NOT NULL, grp TEXT, val INT);
INSERT INTO adv_ins_1 (id, val)
SELECT id, val FROM adv_v_high WHERE val >= 20;""",
        sql="SELECT id, grp, val FROM adv_ins_1 ORDER BY id ASC",
        check_columns=True,
    ),
    QueryCase(
        qid="A116",
        suite="Adversarial",
        category="INSERT SELECT / Aggregate + GROUP BY",
        title="INSERT ... SELECT 聚合 + GROUP BY",
        setup_sql="""CREATE TABLE adv_ins_2 (grp TEXT, total INT, n INT);
INSERT INTO adv_ins_2
SELECT grp, SUM(val), COUNT(*) FROM adv_view_base GROUP BY grp;""",
        sql="SELECT grp, total, n FROM adv_ins_2 ORDER BY COALESCE(grp, 'zzz') ASC",
        check_columns=True,
    ),
    QueryCase(
        qid="A117",
        suite="Adversarial",
        category="INSERT SELECT / Self-Insert + Zero Rows",
        title="INSERT ... SELECT 自插入 + 0 行插入",
        setup_sql="""CREATE TABLE adv_ins_3 (id INT NOT NULL, v INT);
INSERT INTO adv_ins_3 VALUES (1,10),(2,20);
INSERT INTO adv_ins_3 SELECT id + 10, v * 2 FROM adv_ins_3;
INSERT INTO adv_ins_3 SELECT id, v FROM adv_ins_3 WHERE 1 = 0;""",
        sql="SELECT id, v FROM adv_ins_3 ORDER BY id ASC",
        check_columns=True,
    ),
    # --- Round 10: Window functions (A118-A135) ---
    QueryCase(
        qid="A118",
        suite="Adversarial",
        category="Window / ROW_NUMBER PARTITION BY",
        title="ROW_NUMBER 分区排序",
        sql="""SELECT id, grp, ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k ASC, id ASC) AS rn
FROM adv_win ORDER BY id ASC""",
    ),
    QueryCase(
        qid="A119",
        suite="Adversarial",
        category="Window / RANK Ties & Gaps",
        title="RANK 并列与跳号",
        sql="""SELECT id, grp, k, RANK() OVER (PARTITION BY grp ORDER BY k ASC) AS rk
FROM adv_win ORDER BY id ASC""",
    ),
    QueryCase(
        qid="A120",
        suite="Adversarial",
        category="Window / RANK Global Nullable Key",
        title="RANK 全局 + 可空分组键（NULLS LAST 对齐）",
        sql="SELECT id, grp, RANK() OVER (ORDER BY grp ASC) AS rk FROM adv_win ORDER BY id ASC",
        # sqlite_sql: align SQLite default ASC NULLS FIRST to sqlopt ASC NULLS LAST.
        sqlite_sql="SELECT id, grp, RANK() OVER (ORDER BY grp ASC NULLS LAST) AS rk FROM adv_win ORDER BY id ASC",
    ),
    QueryCase(
        qid="A121",
        suite="Adversarial",
        category="Window / SUM Default RANGE Frame Peers",
        title="SUM OVER 默认 RANGE 帧（peers 包含）",
        sql="""SELECT id, grp, k, SUM(v) OVER (PARTITION BY grp ORDER BY k ASC) AS s
FROM adv_win ORDER BY id ASC""",
    ),
    QueryCase(
        qid="A122",
        suite="Adversarial",
        category="Window / SUM Whole Partition",
        title="SUM OVER 整分区（无 ORDER BY）",
        sql="SELECT id, grp, SUM(v) OVER (PARTITION BY grp) AS s FROM adv_win ORDER BY id ASC",
    ),
    QueryCase(
        qid="A123",
        suite="Adversarial",
        category="Window / SUM OVER ()",
        title="SUM OVER () 全结果集",
        sql="SELECT id, SUM(v) OVER () AS total FROM adv_win ORDER BY id ASC",
    ),
    QueryCase(
        qid="A124",
        suite="Adversarial",
        category="Window / AVG Cumulative + NULL",
        title="AVG OVER 累计 + NULL/浮点",
        sql="""SELECT id, grp, AVG(v) OVER (PARTITION BY grp ORDER BY k ASC) AS a
FROM adv_win ORDER BY id ASC""",
    ),
    QueryCase(
        qid="A125",
        suite="Adversarial",
        category="Window / COUNT(*) vs COUNT(col)",
        title="COUNT(*) 与 COUNT(col) OVER 整分区",
        sql="""SELECT id, grp,
  COUNT(*) OVER (PARTITION BY grp) AS c_all,
  COUNT(v) OVER (PARTITION BY grp) AS c_v
FROM adv_win ORDER BY id ASC""",
    ),
    QueryCase(
        qid="A126",
        suite="Adversarial",
        category="Window / COUNT(*) Cumulative Peers",
        title="COUNT(*) OVER 累计（peers）",
        sql="""SELECT id, grp, COUNT(*) OVER (PARTITION BY grp ORDER BY k ASC) AS c
FROM adv_win ORDER BY id ASC""",
    ),
    QueryCase(
        qid="A127",
        suite="Adversarial",
        category="Window / ROW_NUMBER DESC Tie-Breaker",
        title="ROW_NUMBER ORDER BY DESC + 决胜键",
        sql="""SELECT id, grp, ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k DESC, id ASC) AS rn
FROM adv_win ORDER BY id ASC""",
    ),
    QueryCase(
        qid="A128",
        suite="Adversarial",
        category="Window / Nullable ORDER BY ASC",
        title="可空窗口 ORDER BY ASC（NULLS LAST 对齐）",
        sql="""SELECT id, grp, k, ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k ASC, id ASC) AS rn
FROM adv_win_null ORDER BY id ASC""",
        # sqlite_sql: align SQLite default ASC NULLS FIRST to sqlopt ASC NULLS LAST.
        sqlite_sql="""SELECT id, grp, k, ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k ASC NULLS LAST, id ASC) AS rn
FROM adv_win_null ORDER BY id ASC""",
    ),
    QueryCase(
        qid="A129",
        suite="Adversarial",
        category="Window / Nullable ORDER BY DESC RANK",
        title="可空窗口 ORDER BY DESC + RANK（NULLS FIRST 对齐）",
        sql="""SELECT id, grp, k, RANK() OVER (PARTITION BY grp ORDER BY k DESC) AS rk
FROM adv_win_null ORDER BY id ASC""",
        # sqlite_sql: align SQLite default DESC NULLS LAST to sqlopt DESC NULLS FIRST.
        sqlite_sql="""SELECT id, grp, k, RANK() OVER (PARTITION BY grp ORDER BY k DESC NULLS FIRST) AS rk
FROM adv_win_null ORDER BY id ASC""",
    ),
    QueryCase(
        qid="A130",
        suite="Adversarial",
        category="Window / WHERE Before Window",
        title="WHERE 先于窗口",
        sql="""SELECT id, grp, SUM(v) OVER (PARTITION BY grp ORDER BY k ASC) AS s
FROM adv_win WHERE id <= 3 ORDER BY id ASC""",
    ),
    QueryCase(
        qid="A131",
        suite="Adversarial",
        category="Window / Outer ORDER BY LIMIT OFFSET",
        title="窗口 + 外层 ORDER BY / LIMIT / OFFSET",
        sql="""SELECT id, ROW_NUMBER() OVER (ORDER BY id ASC) AS rn
FROM adv_win ORDER BY id DESC LIMIT 3 OFFSET 1""",
    ),
    QueryCase(
        qid="A132",
        suite="Adversarial",
        category="Window / Over GROUP BY Aggregate",
        title="窗口作用于 GROUP BY 聚合结果",
        sql="""SELECT grp, SUM(v) AS sv, RANK() OVER (ORDER BY SUM(v) DESC) AS rk
FROM adv_win GROUP BY grp
ORDER BY rk ASC, COALESCE(grp, 'zzz') ASC""",
    ),
    QueryCase(
        qid="A133",
        suite="Adversarial",
        category="Window / Derived Top-N per Partition",
        title="派生表 Top-N per Group",
        sql="""SELECT id, grp, k, rn FROM (
  SELECT id, grp, k,
    ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k DESC, id ASC) AS rn
  FROM adv_win
) t
WHERE rn <= 2
ORDER BY COALESCE(grp, 'zzz') ASC, rn ASC""",
    ),
    QueryCase(
        qid="A134",
        suite="Adversarial",
        category="Window / Empty Input",
        title="空输入窗口",
        sql="SELECT id, ROW_NUMBER() OVER (ORDER BY id) AS rn FROM adv_empty ORDER BY id ASC",
        check_columns=True,
    ),
    QueryCase(
        qid="A135",
        suite="Adversarial",
        category="Window / Expression Arg + Float AVG",
        title="窗口表达式参数 + 浮点 AVG",
        sql="""SELECT id, grp,
  SUM(v + 1) OVER (PARTITION BY grp) AS s,
  AVG(f) OVER (PARTITION BY grp) AS af
FROM adv_win ORDER BY id ASC""",
    ),
    # --- Round 10: Optimizer rule correctness (A136-A151) ---
    QueryCase(
        qid="A136",
        suite="Adversarial",
        category="IN List / 3VL with NULL Literal",
        title="IN-list 3VL（NULL 字面量）",
        sql="""SELECT e_id,
  CASE
    WHEN d_id IN (1, 2, NULL) THEN 'T'
    WHEN NOT (d_id IN (1, 2, NULL)) THEN 'F'
    ELSE 'U'
  END AS tri
FROM adv_emp ORDER BY e_id ASC""",
    ),
    QueryCase(
        qid="A137",
        suite="Adversarial",
        category="IN List / Large Hash Set Path",
        title="大 IN-list（128 元素 + 重复/负数）",
        sql="SELECT n_id FROM adv_nums WHERE n_id IN (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 42, 43, 44, 45, 46, 47, 48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 58, 59, 60, 61, 62, 63, 64, 65, 66, 67, 68, 69, 70, 71, 72, 73, 74, 75, 76, 77, 78, 79, 80, 81, 82, 83, 84, 85, 86, 87, 88, 89, 90, 91, 92, 93, 94, 95, 96, 97, 98, 99, 100, 101, 102, 103, 104, 105, 106, 107, 108, 109, 110, 111, 112, 113, 114, 115, 116, 117, 118, 119, 120, 121, 122, 123, 124, 125, 126, 127, 128, -1, 1, 2) ORDER BY n_id ASC",
    ),
    QueryCase(
        qid="A138",
        suite="Adversarial",
        category="IN List / TEXT Equality",
        title="TEXT IN-list（大小写敏感 + 重复 + 空串）",
        sql="""SELECT s_id, code FROM adv_strings
WHERE code IN ('A', 'a', '10', '2', 'A', '')
ORDER BY s_id ASC""",
    ),
    QueryCase(
        qid="A139",
        suite="Adversarial",
        category="IN List / FLOAT Equality",
        title="FLOAT IN-list",
        sql="""SELECT n_id, f FROM adv_nums
WHERE f IN (-3.5, 0.0, 20.0, 0.0)
ORDER BY n_id ASC""",
    ),
    QueryCase(
        qid="A140",
        suite="Adversarial",
        category="LIKE Prefix / Basic Range Rewrite",
        title="LIKE prefix 基础",
        sql="SELECT id, s FROM adv_like WHERE s LIKE 'ab%' ORDER BY id ASC",
    ),
    QueryCase(
        qid="A141",
        suite="Adversarial",
        category="LIKE Prefix / NOT LIKE 3VL",
        title="NOT LIKE prefix 3VL",
        sql="""SELECT id,
  CASE
    WHEN s NOT LIKE 'ab%' THEN 'T'
    WHEN NOT (s NOT LIKE 'ab%') THEN 'F'
    ELSE 'U'
  END AS tri
FROM adv_like ORDER BY id ASC""",
    ),
    QueryCase(
        qid="A142",
        suite="Adversarial",
        category="LIKE Prefix / Non-Prefix Fallback",
        title="非前缀 LIKE 回退 + 大小写 + 空模式",
        sql="""SELECT id, s FROM adv_like
WHERE s LIKE 'a_c' OR s LIKE 'a%c' OR s LIKE 'A%' OR s LIKE ''
ORDER BY id ASC""",
    ),
    QueryCase(
        qid="A143",
        suite="Adversarial",
        category="LIKE Prefix / Exact & Underscore Fallback",
        title="精确 LIKE + 下划线通配回退",
        sql="SELECT id, s FROM adv_like WHERE s LIKE 'ab' OR s LIKE 'ab_' ORDER BY id ASC",
    ),
    QueryCase(
        qid="A144",
        suite="Adversarial",
        category="IS NULL / Nullable FK Probe",
        title="IS NULL 基础",
        sql="SELECT e_id, d_id FROM adv_emp WHERE d_id IS NULL ORDER BY e_id ASC",
    ),
    QueryCase(
        qid="A145",
        suite="Adversarial",
        category="IS NULL / IS NOT NULL Conjunction",
        title="IS NOT NULL + IS NULL 组合",
        sql="""SELECT n_id, grp, a FROM adv_nums
WHERE grp IS NOT NULL AND a IS NULL
ORDER BY n_id ASC""",
    ),
    QueryCase(
        qid="A146",
        suite="Adversarial",
        category="IS NULL / TEXT Column",
        title="IS NULL 字符串列",
        sql="SELECT s_id, code FROM adv_strings WHERE code IS NULL ORDER BY s_id ASC",
    ),
    QueryCase(
        qid="A147",
        suite="Adversarial",
        category="IS NULL / NOT NULL PK Probe",
        title="IS NULL 非空主键（空结果）",
        sql="SELECT d_id, d_name FROM adv_dept WHERE d_id IS NULL ORDER BY d_id ASC",
        check_columns=True,
    ),
    QueryCase(
        qid="A148",
        suite="Adversarial",
        category="Top-K / DESC NULLS FIRST + OFFSET",
        title="Top-K DESC + NULLS FIRST + OFFSET",
        sql="SELECT e_id, salary FROM adv_emp ORDER BY salary DESC, e_id ASC LIMIT 3 OFFSET 1",
        # sqlite_sql: align SQLite default DESC NULLS LAST to sqlopt DESC NULLS FIRST.
        sqlite_sql="SELECT e_id, salary FROM adv_emp ORDER BY salary DESC NULLS FIRST, e_id ASC LIMIT 3 OFFSET 1",
    ),
    QueryCase(
        qid="A149",
        suite="Adversarial",
        category="Top-K / ASC NULLS LAST + Ties",
        title="Top-K ASC + NULLS LAST + ties",
        sql="SELECT e_id, bonus FROM adv_emp ORDER BY bonus ASC, e_id ASC LIMIT 4",
        # sqlite_sql: align SQLite default ASC NULLS FIRST to sqlopt ASC NULLS LAST.
        sqlite_sql="SELECT e_id, bonus FROM adv_emp ORDER BY bonus ASC NULLS LAST, e_id ASC LIMIT 4",
    ),
    QueryCase(
        qid="A150",
        suite="Adversarial",
        category="Top-K / Capacity > Rows + OFFSET",
        title="Top-K 容量大于输入 + OFFSET",
        sql="SELECT e_id FROM adv_emp ORDER BY e_id ASC LIMIT 100 OFFSET 2",
    ),
    QueryCase(
        qid="A151",
        suite="Adversarial",
        category="Top-K / String Key + NULLS FIRST",
        title="Top-K 字符串键 + NULLS FIRST",
        sql="SELECT s_id, code FROM adv_strings ORDER BY code DESC, s_id ASC LIMIT 3",
        # sqlite_sql: align SQLite default DESC NULLS LAST to sqlopt DESC NULLS FIRST.
        sqlite_sql="SELECT s_id, code FROM adv_strings ORDER BY code DESC NULLS FIRST, s_id ASC LIMIT 3",
    ),
    # --- Round 10: Syntax closure & legacy fixes (A152-A168) ---
    QueryCase(
        qid="A152",
        suite="Adversarial",
        category="NATURAL JOIN / Inner Multi-Common",
        title="NATURAL JOIN 内连接（多公共列）",
        sql="""SELECT * FROM adv_nat_l NATURAL JOIN adv_nat_r
ORDER BY a ASC, b ASC, x ASC, c ASC, y ASC""",
        check_columns=True,
    ),
    QueryCase(
        qid="A153",
        suite="Adversarial",
        category="NATURAL JOIN / Left Outer",
        title="NATURAL LEFT JOIN 未匹配行",
        sql="""SELECT * FROM adv_nat_l NATURAL LEFT JOIN adv_nat_r
ORDER BY a ASC, b ASC, x ASC, COALESCE(c, 999) ASC, COALESCE(y, '') ASC""",
        check_columns=True,
    ),
    QueryCase(
        qid="A154",
        suite="Adversarial",
        category="NATURAL JOIN / No Common Columns",
        title="NATURAL JOIN 无公共列（笛卡尔积）",
        sql="""SELECT * FROM adv_nat_l NATURAL JOIN adv_nat_none
ORDER BY a ASC, b ASC, x ASC, z ASC""",
        check_columns=True,
    ),
    QueryCase(
        qid="A155",
        suite="Adversarial",
        category="NATURAL JOIN / Qualified & Unqualified Access",
        title="NATURAL JOIN 限定名/非限定名 + WHERE",
        sql="""SELECT b, l.a, l.x, r.y
FROM adv_nat_l l NATURAL JOIN adv_nat_r r
WHERE b = 3
ORDER BY l.a ASC, l.x ASC, r.y ASC""",
    ),
    QueryCase(
        qid="A156",
        suite="Adversarial",
        category="WITH / Column Aliases",
        title="WITH 列别名基础",
        sql="""WITH t(a, b) AS (SELECT 1, 2 UNION ALL SELECT 3, 4)
SELECT a, b FROM t ORDER BY a ASC""",
    ),
    QueryCase(
        qid="A157",
        suite="Adversarial",
        category="WITH / Column Aliases over Table",
        title="WITH 列别名 + 过滤",
        sql="""WITH emp(eid, sal) AS (
  SELECT e_id, salary FROM adv_emp WHERE salary IS NOT NULL
)
SELECT eid, sal FROM emp ORDER BY eid ASC""",
    ),
    QueryCase(
        qid="A158",
        suite="Adversarial",
        category="WITH / Multiple CTEs + Join",
        title="多 CTE 列别名 + JOIN",
        sql="""WITH a(x, y) AS (SELECT d_id, d_name FROM adv_dept),
     b(k, c) AS (SELECT d_id, COUNT(*) FROM adv_emp WHERE d_id IS NOT NULL GROUP BY d_id)
SELECT a.x, a.y, b.c FROM a JOIN b ON a.x = b.k ORDER BY a.x ASC""",
    ),
    QueryCase(
        qid="A159",
        suite="Adversarial",
        category="Set Op / UNION DISTINCT",
        title="UNION DISTINCT 基础",
        sql="SELECT k FROM adv_null_list UNION DISTINCT SELECT k FROM adv_null_list ORDER BY 1 ASC",
        # sqlite_sql: SQLite 3.45.1 lacks UNION DISTINCT; UNION has identical distinct semantics, plus NULLS LAST alignment.
        sqlite_sql="SELECT k FROM adv_null_list UNION SELECT k FROM adv_null_list ORDER BY 1 ASC NULLS LAST",
    ),
    QueryCase(
        qid="A160",
        suite="Adversarial",
        category="Set Op / UNION DISTINCT Compound Tail",
        title="UNION DISTINCT + 复合 ORDER/LIMIT/OFFSET",
        sql="""SELECT d_id AS x FROM adv_dept UNION DISTINCT SELECT e_id FROM adv_emp
ORDER BY x DESC LIMIT 3 OFFSET 1""",
        # sqlite_sql: SQLite 3.45.1 lacks UNION DISTINCT; UNION is equivalent, plus DESC NULLS FIRST alignment.
        sqlite_sql="SELECT d_id AS x FROM adv_dept UNION SELECT e_id FROM adv_emp ORDER BY x DESC NULLS FIRST LIMIT 3 OFFSET 1",
    ),
    QueryCase(
        qid="A161",
        suite="Adversarial",
        category="WITH RECURSIVE / Linear UNION ALL",
        title="WITH RECURSIVE 线性 UNION ALL",
        sql="""WITH RECURSIVE cnt(x) AS (
  SELECT 1 UNION ALL SELECT x + 1 FROM cnt WHERE x < 5
)
SELECT x FROM cnt ORDER BY x ASC""",
    ),
    QueryCase(
        qid="A162",
        suite="Adversarial",
        category="WITH RECURSIVE / UNION Cycle Termination",
        title="WITH RECURSIVE UNION 去重终止",
        sql="""WITH RECURSIVE cnt(x) AS (
  SELECT 1 UNION SELECT (x % 3) + 1 FROM cnt
)
SELECT x FROM cnt ORDER BY x ASC""",
    ),
    QueryCase(
        qid="A163",
        suite="Adversarial",
        category="WITH RECURSIVE / Hierarchy Traversal",
        title="WITH RECURSIVE 层级遍历",
        sql="""WITH RECURSIVE tree(id, name, depth) AS (
  SELECT id, name, 0 FROM adv_tree WHERE parent IS NULL
  UNION ALL
  SELECT t.id, t.name, tree.depth + 1
  FROM adv_tree t JOIN tree ON t.parent = tree.id
)
SELECT id, name, depth FROM tree ORDER BY depth ASC, id ASC""",
    ),
    QueryCase(
        qid="A164",
        suite="Adversarial",
        category="WITH RECURSIVE / Multi-Column Fibonacci",
        title="WITH RECURSIVE 多列 + 表达式",
        sql="""WITH RECURSIVE fib(n, a, b) AS (
  SELECT 1, 0, 1
  UNION ALL
  SELECT n + 1, b, a + b FROM fib WHERE n < 6
)
SELECT n, a FROM fib ORDER BY n ASC""",
    ),
    QueryCase(
        qid="A165",
        suite="Adversarial",
        category="LIMIT/OFFSET / Negative OFFSET",
        title="负 OFFSET",
        sql="SELECT e_id FROM adv_emp ORDER BY e_id ASC LIMIT 2 OFFSET -1",
    ),
    QueryCase(
        qid="A166",
        suite="Adversarial",
        category="LIMIT/OFFSET / Negative LIMIT",
        title="负 LIMIT",
        sql="SELECT e_id FROM adv_emp ORDER BY e_id ASC LIMIT -1 OFFSET 2",
    ),
    QueryCase(
        qid="A167",
        suite="Adversarial",
        category="Duplicate Columns / SELECT * Join",
        title="重复列名（SELECT * JOIN）",
        sql="SELECT * FROM adv_emp e JOIN adv_dept d ON e.d_id = d.d_id ORDER BY e.e_id ASC",
        check_columns=True,
    ),
    QueryCase(
        qid="A168",
        suite="Adversarial",
        category="CLI JSON / Escaping",
        title="CLI JSON 转义（引号/反斜杠/换行/制表/CR/控制字符/UTF-8/特殊列别名）",
        setup_sql="""CREATE TABLE adv_json (id INT NOT NULL, s TEXT);
INSERT INTO adv_json VALUES
  (1, 'a"b'),
  (2, 'a\\b'),
  (3, 'line1\nline2'),
  (4, 'tab\there'),
  (5, 'cr\rhere'),
  (6, 'ctrl\x01char'),
  (7, '中文🚀');""",
        sql="SELECT id, s, id AS \"weird\"\"col\" FROM adv_json ORDER BY id ASC",
        check_columns=True,
    ),
    # --- Ranking and aggregate windows (A169-A174) ---
    QueryCase(
        qid="A169",
        suite="Adversarial",
        category="Window / DENSE_RANK vs RANK",
        title="按组排名，含并列与 NULL 分区键",
        sql="""SELECT id, DENSE_RANK() OVER (PARTITION BY grp ORDER BY k) AS dr,
       RANK() OVER (PARTITION BY grp ORDER BY k) AS rk
FROM adv_win ORDER BY id""",
        check_columns=True,
    ),
    QueryCase(
        qid="A170",
        suite="Adversarial",
        category="Window / DENSE_RANK Nullable Peers",
        title="同一批 NULL 排序键在升序排末尾，降序排开头",
        sql="""SELECT id, DENSE_RANK() OVER (PARTITION BY grp ORDER BY k) AS up,
       DENSE_RANK() OVER (PARTITION BY grp ORDER BY k DESC) AS down
FROM adv_win_null ORDER BY id""",
        sqlite_sql="""SELECT id, DENSE_RANK() OVER (PARTITION BY grp ORDER BY k NULLS LAST) AS up,
       DENSE_RANK() OVER (PARTITION BY grp ORDER BY k DESC NULLS FIRST) AS down
FROM adv_win_null ORDER BY id""",
    ),
    QueryCase(
        qid="A171",
        suite="Adversarial",
        category="Window / DENSE_RANK Without Ordering",
        title="无窗口排序时所有行并列第一",
        sql="""SELECT id, DENSE_RANK() OVER () AS global_rank,
       DENSE_RANK() OVER (PARTITION BY grp) AS group_rank
FROM adv_win ORDER BY id""",
    ),
    QueryCase(
        qid="A172",
        suite="Adversarial",
        category="Window / DENSE_RANK Empty Partitioned Input",
        title="空输入保留排名列名，不产生结果行",
        sql="SELECT id, DENSE_RANK() OVER (PARTITION BY label ORDER BY v) AS dr FROM adv_empty",
        check_columns=True,
    ),
    QueryCase(
        qid="A173",
        suite="Adversarial",
        category="Window / DISTINCT Ranks + Pagination",
        title="先计算稠密排名，再去重与分页",
        sql="""WITH ranks AS (
  SELECT DENSE_RANK() OVER (ORDER BY k) AS dr FROM adv_win WHERE grp = 'A'
)
SELECT DISTINCT dr FROM ranks ORDER BY dr LIMIT 2 OFFSET 1""",
    ),
    QueryCase(
        qid="A174",
        suite="Adversarial",
        category="Window / All-NULL Aggregate Partition",
        title="全 NULL 分区的 SUM、AVG 为空，COUNT 为零",
        sql="""SELECT n_id, SUM(a) OVER (PARTITION BY grp) AS s,
       AVG(a) OVER (PARTITION BY grp) AS mean_a,
       COUNT(a) OVER (PARTITION BY grp) AS n
FROM adv_nums ORDER BY n_id""",
    ),
    # --- Outer joins and three-valued logic (A175-A178) ---
    QueryCase(
        qid="A175",
        suite="Adversarial",
        category="FULL JOIN / Multi-Key USING + NULLs",
        title="两个 USING 键中的 NULL 不匹配，保留左右未匹配行与重复匹配",
        sql="SELECT k1, k2, lv, rv FROM adv_u_l FULL OUTER JOIN adv_u_r USING (k1, k2)",
        check_columns=True,
    ),
    QueryCase(
        qid="A176",
        suite="Adversarial",
        category="RIGHT JOIN / Empty Left Input",
        title="左侧为空时保留右侧全部键，包括 NULL",
        sql="SELECT e.id, r.k, r.rv FROM adv_empty e RIGHT JOIN adv_rj_r r ON e.v = r.k",
    ),
    QueryCase(
        qid="A177",
        suite="Adversarial",
        category="FULL JOIN / Filter in ON",
        title="ON 过滤重复键中的一行，该行仍作为未匹配行保留",
        sql="""SELECT l.k, l.lv, r.k, r.rv FROM adv_rj_l l FULL OUTER JOIN adv_rj_r r
ON l.k = r.k AND l.lv <> 'L2b'""",
    ),
    QueryCase(
        qid="A178",
        suite="Adversarial",
        category="FULL JOIN / Filter in WHERE",
        title="相同条件放到 WHERE 后，移除假值与 UNKNOWN 行",
        sql="""SELECT l.k, l.lv, r.k, r.rv FROM adv_rj_l l FULL OUTER JOIN adv_rj_r r
ON l.k = r.k WHERE l.lv <> 'L2b'""",
    ),
    # --- Views and INSERT SELECT (A179-A181) ---
    QueryCase(
        qid="A179",
        suite="Adversarial",
        category="VIEW / Nested Aggregate After Insert",
        title="列名表与嵌套聚合视图反映基表追加的数据",
        setup_sql="""CREATE TABLE live_items (g TEXT, v INT);
INSERT INTO live_items VALUES ('A', 1), ('B', NULL);
CREATE VIEW totals(team, score) AS SELECT g, SUM(v) FROM live_items GROUP BY g;
CREATE VIEW leaders AS SELECT team, score FROM totals WHERE score >= 5;
INSERT INTO live_items VALUES ('A', 4), ('B', 8);""",
        sql="SELECT team, score FROM leaders ORDER BY team",
        check_columns=True,
    ),
    QueryCase(
        qid="A180",
        suite="Adversarial",
        category="INSERT SELECT / Ranked Snapshot",
        title="从窗口查询按指定列序插入，省略的列保留 NULL",
        setup_sql="""CREATE TABLE ranked_copy (id INT NOT NULL, note TEXT, position INT);
INSERT INTO ranked_copy (position, id)
SELECT DENSE_RANK() OVER (PARTITION BY grp ORDER BY k), id FROM adv_win;""",
        sql="SELECT id, note, position FROM ranked_copy ORDER BY id",
        check_columns=True,
    ),
    QueryCase(
        qid="A181",
        suite="Adversarial",
        category="INSERT SELECT / Self-Insert Through View",
        title="通过视图读写同一张表时仅复制语句开始时可见的行",
        setup_sql="""CREATE TABLE copy_src (id INT NOT NULL, v INT);
INSERT INTO copy_src VALUES (1, 8), (2, NULL);
CREATE VIEW copy_v AS SELECT id, v FROM copy_src WHERE id < 30;
INSERT INTO copy_src SELECT id + 10, v FROM copy_v;""",
        sql="SELECT id, v FROM copy_src ORDER BY id",
    ),
    # --- Predicate, bitmap and Top-K boundaries (A182-A187) ---
    QueryCase(
        qid="A182",
        suite="Adversarial",
        category="IN List / Duplicates, Negative Keys + NULL",
        title="大整数集合中重复的负数与 NULL 对命中和未命中的影响",
        sql="""SELECT n_id, a IN (-7, -7, -1, 0, 2, 4, 6, 8, 10, NULL) AS hit
FROM adv_nums ORDER BY n_id""",
    ),
    QueryCase(
        qid="A183",
        suite="Adversarial",
        category="LIKE Prefix / No Finite Upper Bound",
        title="U+FFFF 前缀不能通过末位加一生成上界",
        setup_sql="""CREATE TABLE max_prefix (id INT, s TEXT);
INSERT INTO max_prefix VALUES (1, '\uffff'), (2, '\uffffx'), (3, '\ufffe'), (4, NULL), (5, '\ufffd');""",
        sql="SELECT id FROM max_prefix WHERE s LIKE '\uffff%' ORDER BY id",
        # SQLite's LIKE decoder maps both U+FFFE and U+FFFF to U+FFFD.
        # instr compares the literal prefix without that normalization.
        sqlite_sql="SELECT id FROM max_prefix WHERE instr(s, '\uffff') = 1 ORDER BY id",
    ),
    QueryCase(
        qid="A184",
        suite="Adversarial",
        category="LIKE Prefix / Emoji + Literal Backslash",
        title="非 BMP 字符与字面反斜杠前缀",
        setup_sql=r"""CREATE TABLE emoji_prefix (id INT, s TEXT);
INSERT INTO emoji_prefix VALUES (1, '🚀\a'), (2, '🚀b'), (3, '🚀\'), (4, NULL);""",
        sql=r"SELECT id FROM emoji_prefix WHERE s LIKE '🚀\%' ORDER BY id",
    ),
    QueryCase(
        qid="A185",
        suite="Adversarial",
        category="IS NULL / Bitmap Word Boundary",
        title="位图第 63、64、65 行与末尾残块的空值",
        setup_sql=bitmap_setup_sql("bitmap_rows"),
        sql="SELECT id FROM bitmap_rows WHERE v IS NULL ORDER BY id",
    ),
    QueryCase(
        qid="A186",
        suite="Adversarial",
        category="IS NOT NULL / Bitmap Tail",
        title="跨两条 64 行边界计数，尾部填充位不参与聚合",
        setup_sql=bitmap_setup_sql("bitmap_nonnull"),
        sql="SELECT COUNT(*), SUM(id) FROM bitmap_nonnull WHERE v IS NOT NULL",
    ),
    QueryCase(
        qid="A187",
        suite="Adversarial",
        category="Top-K / Float Keys + Negative Offset",
        title="浮点键降序，NULL 优先，负 OFFSET 归零",
        sql="SELECT n_id, f FROM adv_nums ORDER BY f DESC, n_id LIMIT 6 OFFSET -2",
        sqlite_sql="SELECT n_id, f FROM adv_nums ORDER BY f DESC NULLS FIRST, n_id LIMIT 6 OFFSET -2",
    ),
    QueryCase(
        qid="A188",
        suite="Adversarial",
        category="WITH RECURSIVE / Term Limit + Offset",
        title="跳过前两项仍参与递推，限制递归表的输出行数",
        sql="""WITH RECURSIVE seq(n) AS (
  SELECT 1 UNION ALL SELECT n + 1 FROM seq WHERE n < 12 LIMIT 4 OFFSET 2
)
SELECT n FROM seq ORDER BY n""",
    ),
    # --- Explicit aggregate window frames (A189-A200) ---
    QueryCase(
        qid="A189",
        suite="Adversarial",
        category="Window / ROWS Partition Edges",
        title="相邻三行按分区截断，NULL 分区独立计算",
        sql="""SELECT id, SUM(v) OVER (
  PARTITION BY grp ORDER BY id ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING
) AS s FROM adv_win ORDER BY id""",
    ),
    QueryCase(
        qid="A190",
        suite="Adversarial",
        category="Window / ROWS Stable Ties",
        title="同键行按输入顺序编号，物理相邻行各自求和",
        sql="""SELECT id, SUM(v) OVER (ORDER BY k ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING)
FROM adv_win ORDER BY id""",
    ),
    QueryCase(
        qid="A191",
        suite="Adversarial",
        category="Window / ROWS Empty and NULL",
        title="反向偏移产生空帧，NULL 行计入 COUNT(*)",
        sql="""SELECT id,
  COUNT(*) OVER (ORDER BY id ROWS BETWEEN CURRENT ROW AND 1 FOLLOWING),
  COUNT(v) OVER (ORDER BY id ROWS BETWEEN CURRENT ROW AND 1 FOLLOWING),
  AVG(f) OVER (ORDER BY id ROWS BETWEEN 1 PRECEDING AND 2 PRECEDING),
  SUM(v) OVER (ORDER BY id ROWS BETWEEN 2 FOLLOWING AND 1 FOLLOWING)
FROM adv_win ORDER BY id""",
    ),
    QueryCase(
        qid="A192",
        suite="Adversarial",
        category="Window / ROWS Suffix",
        title="降序后缀帧忽略 NULL 并排除当前行",
        sql="""SELECT id, AVG(f) OVER (
  PARTITION BY grp ORDER BY id DESC ROWS BETWEEN 1 FOLLOWING AND UNBOUNDED FOLLOWING
) FROM adv_win ORDER BY id""",
    ),
    QueryCase(
        qid="A193",
        suite="Adversarial",
        category="Window / ROWS Without Ordering",
        title="未排序分区内使用物理位置，包含单行分区",
        sql="""SELECT id, COUNT(*) OVER (PARTITION BY grp ROWS BETWEEN 2 PRECEDING AND 1 PRECEDING)
FROM adv_win_null ORDER BY id""",
    ),
    QueryCase(
        qid="A194",
        suite="Adversarial",
        category="Window / ROWS vs RANGE Peers",
        title="相同排序下默认帧与显式 RANGE 一致，ROWS 按行累积",
        sql="""SELECT id,
  SUM(v) OVER (ORDER BY k),
  SUM(v) OVER (ORDER BY k RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW),
  SUM(v) OVER (ORDER BY k ROWS UNBOUNDED PRECEDING)
FROM adv_win ORDER BY id""",
    ),
    QueryCase(
        qid="A195",
        suite="Adversarial",
        category="Window / RANGE Descending Offsets",
        title="降序区间反转数值方向，边界包含所有并列行",
        sql="""SELECT id,
  SUM(v) OVER (ORDER BY k DESC RANGE BETWEEN 9 PRECEDING AND 10 FOLLOWING),
  COUNT(*) OVER (ORDER BY k DESC RANGE BETWEEN 10 FOLLOWING AND 10 FOLLOWING)
FROM adv_win ORDER BY id""",
    ),
    QueryCase(
        qid="A196",
        suite="Adversarial",
        category="Window / RANGE TEXT Peers",
        title="文本与 NULL 键的数值偏移使用同值组",
        sql="""SELECT id, COUNT(*) OVER (ORDER BY grp RANGE BETWEEN 2 PRECEDING AND 1 FOLLOWING)
FROM adv_win ORDER BY id""",
        sqlite_sql="""SELECT id, COUNT(*) OVER (ORDER BY grp NULLS LAST RANGE BETWEEN 2 PRECEDING AND 1 FOLLOWING)
FROM adv_win ORDER BY id""",
    ),
    QueryCase(
        qid="A197",
        suite="Adversarial",
        category="Window / RANGE NULL Boundaries",
        title="可空数值键的升降序区间与无界末端",
        sql="""SELECT id,
  COUNT(*) OVER (ORDER BY k DESC RANGE BETWEEN CURRENT ROW AND 10 FOLLOWING),
  SUM(v) OVER (ORDER BY k RANGE BETWEEN 10 PRECEDING AND UNBOUNDED FOLLOWING)
FROM adv_win_null ORDER BY id""",
        sqlite_sql="""SELECT id,
  COUNT(*) OVER (ORDER BY k DESC NULLS FIRST RANGE BETWEEN CURRENT ROW AND 10 FOLLOWING),
  SUM(v) OVER (ORDER BY k NULLS LAST RANGE BETWEEN 10 PRECEDING AND UNBOUNDED FOLLOWING)
FROM adv_win_null ORDER BY id""",
    ),
    QueryCase(
        qid="A198",
        suite="Adversarial",
        category="Window / RANGE Decimal Rounding",
        title="0.1 偏移按 SQLite 运算顺序比较边界",
        setup_sql="""CREATE TABLE adv_ticks (id INT, k FLOAT);
INSERT INTO adv_ticks VALUES (1,0.1),(2,0.2),(3,0.3),(4,0.4);""",
        sql="""SELECT id,
  COUNT(*) OVER (ORDER BY k RANGE 0.1 PRECEDING),
  COUNT(*) OVER (ORDER BY k DESC RANGE 0.1 PRECEDING),
  COUNT(*) OVER (ORDER BY k RANGE BETWEEN 0.1 FOLLOWING AND 0.1 FOLLOWING)
FROM adv_ticks ORDER BY id""",
        # Before SQLite 3.55, DESC could subtract the offset from the
        # candidate. Reverse the order and bounds to preserve addition as
        # specified in https://sqlite.org/windowfunctions.html#frame_boundaries.
        sqlite_sql="""SELECT id,
  COUNT(*) OVER (ORDER BY k RANGE 0.1 PRECEDING),
  COUNT(*) OVER (ORDER BY k RANGE BETWEEN CURRENT ROW AND 0.1 FOLLOWING),
  COUNT(*) OVER (ORDER BY k RANGE BETWEEN 0.1 FOLLOWING AND 0.1 FOLLOWING)
FROM adv_ticks ORDER BY id""" if sqlite3.sqlite_version_info < (3, 55, 0) else None,
    ),
    QueryCase(
        qid="A199",
        suite="Adversarial",
        category="Window / RANGE Composite and Empty Keys",
        title="无偏移时允许多键和零键排序",
        sql="""SELECT id,
  COUNT(*) OVER (ORDER BY k, grp RANGE BETWEEN CURRENT ROW AND CURRENT ROW),
  AVG(v) OVER (RANGE CURRENT ROW)
FROM adv_win ORDER BY id""",
    ),
    QueryCase(
        qid="A200",
        suite="Adversarial",
        category="Window / Frame in ORDER BY",
        title="排序子句直接引用帧，限制结果数量",
        sql="""SELECT id FROM adv_win
ORDER BY COUNT(v) OVER (ORDER BY id ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) DESC, id
LIMIT 4""",
    ),
]


# ---------------------------------------------------------------------------
# 3. Top-Level ORDER BY Detection & Tolerance-Aware Equivalence Engine
# ---------------------------------------------------------------------------


def has_top_level_order_by(sql: str) -> bool:
    """Return True iff `sql` has a top-level `ORDER BY` clause (outside parens)."""
    n = len(sql)
    i = 0
    depth = 0
    top_words: list[str] = []
    while i < n:
        ch = sql[i]
        # Line comment `-- ...`
        if ch == "-" and i + 1 < n and sql[i + 1] == "-":
            i += 2
            while i < n and sql[i] != "\n":
                i += 1
            continue
        # Block comment `/* ... */`
        if ch == "/" and i + 1 < n and sql[i + 1] == "*":
            i += 2
            while i + 1 < n and not (sql[i] == "*" and sql[i + 1] == "/"):
                i += 1
            i += 2
            continue
        # Single-quoted string literal
        if ch == "'":
            i += 1
            while i < n:
                if sql[i] == "'":
                    if i + 1 < n and sql[i + 1] == "'":
                        i += 2
                    else:
                        i += 1
                        break
                else:
                    i += 1
            continue
        # Double-quoted identifier
        if ch == '"':
            i += 1
            while i < n:
                if sql[i] == '"':
                    if i + 1 < n and sql[i + 1] == '"':
                        i += 2
                    else:
                        i += 1
                        break
                else:
                    i += 1
            continue
        if ch == "(":
            depth += 1
            i += 1
            continue
        if ch == ")":
            depth = max(0, depth - 1)
            i += 1
            continue
        if ch.isalpha() or ch == "_":
            start = i
            while i < n and (sql[i].isalnum() or sql[i] == "_"):
                i += 1
            if depth == 0:
                top_words.append(sql[start:i].upper())
            continue
        i += 1

    for idx in range(len(top_words) - 1):
        if top_words[idx] == "ORDER" and top_words[idx + 1] == "BY":
            return True
    return False


def is_numeric_non_bool(v: Any) -> bool:
    """Return True for `int` or `float`, excluding `bool`."""
    return isinstance(v, (int, float)) and not isinstance(v, bool)


def cells_equal(a: Any, b: Any) -> tuple[bool, float]:
    """Compare two SQL cells, returning `(matched, scaled_float_diff)`.

    - `None`, `int` (when both are `int`), and `str` require exact equality.
    - `bool` matches `bool` exactly, and also matches SQLite's `INTEGER` 0/1
      representation of `BOOL` columns (`TRUE`/`FALSE` are stored as 1/0).
    - Floating-point values use `abs(a - b) <= FLOAT_TOL * max(1.0, abs(a), abs(b))` (FLOAT_TOL = 1e-9).
      Also permits `(int, float)` comparison via the same formula in case an
      integer-valued float (`100.0`) was serialized in JSON without `.0`.
    """
    if a is None or b is None:
        return (a is None and b is None, 0.0)
    if isinstance(a, bool) or isinstance(b, bool):
        if isinstance(a, bool) and isinstance(b, bool):
            return (a == b, 0.0)
        if isinstance(a, bool) and isinstance(b, int):
            return (int(a) == b, 0.0)
        if isinstance(b, bool) and isinstance(a, int):
            return (a == int(b), 0.0)
        return (False, 0.0)
    if isinstance(a, str) or isinstance(b, str):
        return (isinstance(a, str) and isinstance(b, str) and a == b, 0.0)
    if isinstance(a, int) and isinstance(b, int):
        return (a == b, 0.0)
    if is_numeric_non_bool(a) and is_numeric_non_bool(b):
        fa = float(a)
        fb = float(b)
        if math.isnan(fa) or math.isnan(fb):
            return (math.isnan(fa) and math.isnan(fb), 0.0)
        if math.isinf(fa) or math.isinf(fb):
            return (fa == fb, 0.0)
        diff = abs(fa - fb)
        scale = max(1.0, abs(fa), abs(fb))
        return (diff <= FLOAT_TOL * scale, diff / scale)
    return (False, 0.0)


def rows_equal(ra: list[Any], rb: list[Any]) -> tuple[bool, float]:
    """Compare two SQL rows of identical arity."""
    if len(ra) != len(rb):
        return (False, 0.0)
    max_diff = 0.0
    for ca, cb in zip(ra, rb):
        ok, d = cells_equal(ca, cb)
        if not ok:
            return (False, max_diff)
        if d > max_diff:
            max_diff = d
    return (True, max_diff)


def _non_numeric_bucket_key(row: list[Any]) -> tuple[Any, ...]:
    """Exact partition key over non-numeric cells (`None`, `bool`, `str`)."""
    parts: list[Any] = [len(row)]
    for idx, v in enumerate(row):
        if v is None:
            parts.append((idx, "N"))
        elif isinstance(v, bool):
            parts.append((idx, "B", v))
        elif isinstance(v, str):
            parts.append((idx, "S", v))
        elif is_numeric_non_bool(v):
            parts.append((idx, "NUM"))
        else:
            parts.append((idx, "OTHER", repr(v)))
    return tuple(parts)


def _canonical_row_sort_key(row: list[Any]) -> tuple[Any, ...]:
    """Total sort key placing NULLs last, mirroring value_order_cmp(asc=True)."""
    key: list[Any] = []
    for v in row:
        if v is None:
            key.append((4, 0))
        elif isinstance(v, bool):
            key.append((1, int(v)))
        elif is_numeric_non_bool(v):
            fv = float(v)
            key.append((2, 1 if math.isnan(fv) else 0, 0.0 if math.isnan(fv) else fv))
        elif isinstance(v, str):
            key.append((3, v))
        else:
            key.append((5, repr(v)))
    return tuple(key)


def _match_bucket_bipartite(
    la: list[list[Any]], lb: list[list[Any]]
) -> tuple[bool, float]:
    """Exact bipartite matching fallback for buckets with near-tied floats."""
    m = len(la)
    adj: list[list[tuple[int, float]]] = [[] for _ in range(m)]
    for i in range(m):
        for j in range(m):
            ok, d = rows_equal(la[i], lb[j])
            if ok:
                adj[i].append((j, d))
        if not adj[i]:
            return (False, 0.0)

    match_r: list[int] = [-1] * m
    match_d: list[float] = [0.0] * m

    def dfs(u: int, seen: list[bool]) -> bool:
        for v, d in adj[u]:
            if seen[v]:
                continue
            seen[v] = True
            if match_r[v] == -1 or dfs(match_r[v], seen):
                match_r[v] = u
                match_d[v] = d
                return True
        return False

    for u in range(m):
        seen = [False] * m
        if not dfs(u, seen):
            return (False, 0.0)
    return (True, max(match_d, default=0.0))


def results_equal(
    expected: QueryExecResult,
    actual: QueryExecResult,
    *,
    ordered: bool,
    check_columns: bool = False,
) -> tuple[bool, float, str]:
    """Compare two QueryExecResults under ordered or multiset semantics."""
    if check_columns and expected.columns != actual.columns:
        return (
            False,
            0.0,
            f"column name mismatch: expected {expected.columns!r}, got {actual.columns!r}",
        )
    if len(expected.rows) != len(actual.rows):
        return (
            False,
            0.0,
            f"row count mismatch: expected {len(expected.rows)}, got {len(actual.rows)}",
        )
    if len(expected.rows) == 0:
        if len(expected.columns) != len(actual.columns):
            return (
                False,
                0.0,
                f"empty-result column arity mismatch: expected {len(expected.columns)}, got {len(actual.columns)}",
            )
        return (True, 0.0, "")

    if len(expected.rows[0]) != len(actual.rows[0]):
        return (
            False,
            0.0,
            f"column arity mismatch: expected {len(expected.rows[0])}, got {len(actual.rows[0])}",
        )

    if ordered:
        max_diff = 0.0
        for idx, (ra, rb) in enumerate(zip(expected.rows, actual.rows)):
            ok, d = rows_equal(ra, rb)
            if not ok:
                return (
                    False,
                    max_diff,
                    f"ordered row[{idx}] mismatch: expected {ra!r}, got {rb!r}",
                )
            if d > max_diff:
                max_diff = d
        return (True, max_diff, "")

    # Unordered multiset comparison
    buckets_a: dict[tuple[Any, ...], list[list[Any]]] = defaultdict(list)
    buckets_b: dict[tuple[Any, ...], list[list[Any]]] = defaultdict(list)
    for r in expected.rows:
        buckets_a[_non_numeric_bucket_key(r)].append(r)
    for r in actual.rows:
        buckets_b[_non_numeric_bucket_key(r)].append(r)

    if set(buckets_a.keys()) != set(buckets_b.keys()):
        only_a = next(iter(set(buckets_a.keys()) - set(buckets_b.keys())), None)
        sample = buckets_a[only_a][0] if only_a is not None else actual.rows[0]
        return (
            False,
            0.0,
            f"multiset partition mismatch on row signature (sample row: {sample!r})",
        )

    max_diff = 0.0
    for bkey, la in buckets_a.items():
        lb = buckets_b[bkey]
        if len(la) != len(lb):
            return (
                False,
                max_diff,
                f"multiset multiplicity mismatch: expected {len(la)} vs got {len(lb)} for {la[0]!r}",
            )
        sa = sorted(la, key=_canonical_row_sort_key)
        sb = sorted(lb, key=_canonical_row_sort_key)
        fast_ok = True
        bucket_diff = 0.0
        for ra, rb in zip(sa, sb):
            ok, d = rows_equal(ra, rb)
            if not ok:
                fast_ok = False
                break
            if d > bucket_diff:
                bucket_diff = d
        if fast_ok:
            if bucket_diff > max_diff:
                max_diff = bucket_diff
            continue

        # Fallback for near-tied floats within FLOAT_TOL
        bip_ok, bip_diff = _match_bucket_bipartite(sa, sb)
        if not bip_ok:
            return (
                False,
                max_diff,
                f"multiset value mismatch in bucket: expected {sa[0]!r}, got {sb[0]!r}",
            )
        if bip_diff > max_diff:
            max_diff = bip_diff

    return (True, max_diff, "")


# ---------------------------------------------------------------------------
# 4. Subprocess Invocation & SQLite 3.45+ In-Memory Oracle Setup
# ---------------------------------------------------------------------------


def resolve_default_binary(repo_root: Path) -> Path:
    """Locate the native release `main.exe` binary under `_build/`."""
    candidates = [
        repo_root / "_build" / "native" / "release" / "build" / "cmd" / "main" / "main.exe",
        repo_root / "_build" / "native" / "release" / "build" / "cmd" / "main" / "main",
        repo_root / "_build" / "native" / "debug" / "build" / "cmd" / "main" / "main.exe",
        repo_root / "_build" / "native" / "debug" / "build" / "cmd" / "main" / "main",
    ]
    for cand in candidates:
        if cand.is_file():
            return cand
    return candidates[0]


def build_command_prefix(bin_path: Path) -> list[str]:
    """Support native executables as well as `.py` / `.js` test shims."""
    suffix = bin_path.suffix.lower()
    if suffix == ".py":
        return [sys.executable, str(bin_path)]
    if suffix in (".js", ".mjs"):
        return ["node", str(bin_path)]
    return [str(bin_path)]


def run_sqlopt_dump_tpch(bin_path: Path, scale: int) -> dict[str, Any]:
    """Invoke `main.exe --dump-tpch <scale>` and parse the catalog JSON."""
    cmd = [*build_command_prefix(bin_path), "--dump-tpch", str(scale)]
    proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
    if proc.returncode != 0:
        raise RuntimeError(
            f"`--dump-tpch {scale}` failed (exit {proc.returncode}):\n"
            f"stdout: {proc.stdout[:500]}\nstderr: {proc.stderr[:500]}"
        )
    out = proc.stdout.strip()
    if not out:
        raise RuntimeError("`--dump-tpch` produced empty stdout")
    # Parse last non-empty JSON line in case banner output precedes JSON
    lines = [ln.strip() for ln in out.splitlines() if ln.strip()]
    try:
        data = json.loads(lines[-1])
    except json.JSONDecodeError as exc:
        raise RuntimeError(
            f"`--dump-tpch` output is not valid JSON ({exc}): {lines[-1][:300]!r}"
        ) from exc
    if not isinstance(data, dict) or "tables" not in data:
        raise RuntimeError(
            f"`--dump-tpch` JSON missing 'tables' key: {list(data.keys()) if isinstance(data, dict) else type(data)}"
        )
    return data


def run_sqlopt_conformance_batch(
    bin_path: Path,
    scale: int,
    level: str,
    setup_sql: str,
    queries: list[str],
    batch_size: int,
    query_setups: list[str | None] | None = None,
) -> list[QueryExecResult]:
    """Run queries in chunks via `main.exe --conformance <scale> <level> ...`."""
    all_results: list[QueryExecResult] = []
    step = max(1, batch_size)
    for start in range(0, len(queries), step):
        chunk = queries[start : start + step]
        cmd = [*build_command_prefix(bin_path), "--conformance", str(scale), level]
        if setup_sql.strip():
            cmd.extend(["--setup", setup_sql])
        for offset, query in enumerate(chunk):
            if query_setups is not None:
                case_setup = query_setups[start + offset]
                if case_setup is not None and case_setup.strip():
                    cmd.append("SETUP:" + case_setup)
            cmd.append(query)
        proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
        if proc.returncode != 0:
            raise RuntimeError(
                f"`--conformance {scale} {level}` failed (exit {proc.returncode}):\n"
                f"stdout: {proc.stdout[:500]}\nstderr: {proc.stderr[:500]}"
            )
        json_lines = [
            ln.strip()
            for ln in proc.stdout.splitlines()
            if ln.strip().startswith("{")
        ]
        if len(json_lines) != len(chunk):
            raise RuntimeError(
                f"`--conformance {scale} {level}` expected {len(chunk)} JSON lines, "
                f"got {len(json_lines)}.\nRaw stdout:\n{proc.stdout[:800]}"
            )
        for q_offset, raw_line in enumerate(json_lines):
            payload = json.loads(raw_line)
            if not payload.get("ok", False):
                err_msg = payload.get("error", "unknown error")
                raise RuntimeError(
                    f"sqlopt {level} error on query #{start + q_offset + 1}: {err_msg}"
                )
            all_results.append(
                QueryExecResult(
                    columns=list(payload.get("columns", [])),
                    rows=[list(r) for r in payload.get("rows", [])],
                )
            )
    return all_results


def build_sqlite_oracle(tpch_dump: dict[str, Any], setup_sql: str) -> sqlite3.Connection:
    """Populate an in-memory SQLite 3.45+ connection with TPC-H + adversarial data."""
    conn = sqlite3.connect(":memory:")
    # Match sqlopt's standard ANSI case-sensitive LIKE semantics
    conn.execute("PRAGMA case_sensitive_like = ON;")

    sqlite_type_map = {
        "INT": "INTEGER",
        "INTEGER": "INTEGER",
        "FLOAT": "REAL",
        "REAL": "REAL",
        "DOUBLE": "REAL",
        "TEXT": "TEXT",
        "STR": "TEXT",
        "BOOL": "INTEGER",
        "BOOLEAN": "INTEGER",
    }

    for tbl in tpch_dump["tables"]:
        tname = tbl["name"]
        col_defs: list[str] = []
        for col in tbl["columns"]:
            cname = col["name"]
            ctype = sqlite_type_map.get(str(col["type"]).upper(), "TEXT")
            not_null = " NOT NULL" if col.get("nullable") is False else ""
            col_defs.append(f'"{cname}" {ctype}{not_null}')
        ddl = f'CREATE TABLE "{tname}" ({", ".join(col_defs)});'
        conn.execute(ddl)
        rows = tbl.get("rows", [])
        if rows:
            placeholders = ", ".join(["?"] * len(tbl["columns"]))
            conn.executemany(
                f'INSERT INTO "{tname}" VALUES ({placeholders});',
                rows,
            )

    if setup_sql.strip():
        conn.executescript(setup_sql)
    conn.commit()
    return conn


def run_sqlite_query(conn: sqlite3.Connection, sql: str) -> QueryExecResult:
    """Execute a SELECT statement on the SQLite oracle."""
    cur = conn.execute(sql)
    cols = [desc[0] for desc in (cur.description or [])]
    rows = [list(r) for r in cur.fetchall()]
    return QueryExecResult(columns=cols, rows=rows)


# ---------------------------------------------------------------------------
# 5. Markdown Report Generator (`--markdown-report CONFORMANCE.md`)
# ---------------------------------------------------------------------------


def format_markdown_report(
    verdicts: list[CaseVerdict],
    levels: list[str],
    scale: int,
    tpch_table_counts: list[tuple[str, int]],
    elapsed_s: float,
) -> str:
    """Render a clean Markdown differential conformance table (`CONFORMANCE.md`)."""
    total = len(verdicts)
    passed = sum(1 for v in verdicts if v.passed)
    tpch_v = [v for v in verdicts if v.case.suite == "TPC-H"]
    adv_v = [v for v in verdicts if v.case.suite == "Adversarial"]
    tpch_pass = sum(1 for v in tpch_v if v.passed)
    adv_pass = sum(1 for v in adv_v if v.passed)
    max_drift = max((v.max_scaled_diff for v in verdicts), default=0.0)
    total_tpch_rows = sum(cnt for _, cnt in tpch_table_counts)
    status_badge = "PASS (100%)" if passed == total else f"FAIL ({passed}/{total})"

    lines: list[str] = [
        "# SQLite Differential Conformance Report",
        "",
        f"- **Overall Verdict**: **{status_badge}** ({passed}/{total} queries verified)",
        f"- **Reference Oracle**: SQLite `{sqlite3.sqlite_version}` (Python `{platform.python_version()}` stdlib `sqlite3`, `PRAGMA case_sensitive_like = ON`)",
        f"- **Verified Engine Tiers**: {', '.join(f'`{lv}`' for lv in levels)}",
        f"- **TPC-H Analytical Suite (`scale={scale}`)**: **{tpch_pass}/{len(tpch_v)}** passed ({total_tpch_rows:,} catalog rows across {len(tpch_table_counts)} tables)",
        f"- **Adversarial Edge-Case Suite**: **{adv_pass}/{len(adv_v)}** passed (3VL `NOT IN`, `EXISTS`/`NOT EXISTS`, `LEFT JOIN` ON vs WHERE, `NULL=NULL`, `COALESCE`, `CASE WHEN`, `HAVING` w/ NULL `SUM`/`AVG`, `ORDER BY` + `LIMIT`/`OFFSET`, lexical strings, `DISTINCT`, empty scalar vs grouped agg, negative div/mod, Kleene 3VL, `JOIN ... USING`, CTEs, `UNION`/`INTERSECT`/`EXCEPT`, `LIMIT` overflow boundaries; Round 10: `RIGHT`/`FULL OUTER JOIN`, `CREATE VIEW`/`INSERT ... SELECT`, window functions, IN-list hash set/LIKE prefix/IS NULL probe/Top-K heap, `NATURAL JOIN`/`WITH` column aliases/`UNION DISTINCT`/`WITH RECURSIVE`/negative `OFFSET`/duplicate columns/CLI JSON escaping, dense ranking and explicit `ROWS`/`RANGE` frames)",
        f"- **Equivalence Rules**: Float tolerance `abs(a - b) <= {FLOAT_TOL:.0e} * max(1.0, abs(a), abs(b))` (max observed scaled drift: `{max_drift:.2e}`); exact match for `int`, `str`, `None`; multiset bag equality when no top-level `ORDER BY`; PostgreSQL `NULLS LAST` (`ASC`) / `NULLS FIRST` (`DESC`) aligned via SQLite `NULLS LAST`/`NULLS FIRST` on nullable `ORDER BY` tests.",
        "- **Oracle adjustment (A183)**: SQLite 3.45.1 `LIKE` maps U+FFFE and U+FFFF to U+FFFD. This case checks sqlopt's literal U+FFFF prefix against SQLite `instr(s, prefix) = 1`. Native `LIKE` results differ for these characters.",
        "- **Decimal RANGE (A198)**: For SQLite before 3.55 the descending frame is checked in ascending order with reversed bounds to follow the documented addition rules. See [window frames](docs/audits/window-frames.md).",
        f"- **Total Verification Wall Time**: `{elapsed_s * 1000.0:.1f} ms`",
        "",
        "## Query-by-Query Differential Results",
        "",
    ]

    lvl_headers = " | ".join(f"`sqlopt {lv}`" for lv in levels)
    lvl_align = " | ".join(":---:" for _ in levels)
    lines.append(
        f"| ID | Suite | Category | Rows | Order | SQLite `{sqlite3.sqlite_version}` | {lvl_headers} | Max Float Drift | Status |"
    )
    lines.append(
        f"| :--- | :--- | :--- | ---: | :---: | :---: | {lvl_align} | ---: | :---: |"
    )

    for v in verdicts:
        order_tag = "Ordered" if v.ordered else "Multiset"
        lvl_cells = " | ".join(
            f"{'OK' if v.level_ok[lv] else 'FAIL'} ({v.level_rows[lv]})"
            for lv in levels
        )
        drift_str = "0" if v.max_scaled_diff == 0.0 else f"{v.max_scaled_diff:.2e}"
        verdict_str = "PASS" if v.passed else "FAIL"
        lines.append(
            f"| `{v.case.qid}` | {v.case.suite} | {v.case.category} | {v.sqlite_rows} | "
            f"{order_tag} | OK ({v.sqlite_rows}) | {lvl_cells} | `{drift_str}` | **{verdict_str}** |"
        )

    lines.append("")
    return "\n".join(lines)


# ---------------------------------------------------------------------------
# 6. Main Entrypoint
# ---------------------------------------------------------------------------


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    repo_root = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(
        description="Verify sqlopt (O0..O8) conformance against Python stdlib SQLite 3.45+."
    )
    parser.add_argument(
        "--bin",
        type=Path,
        default=resolve_default_binary(repo_root),
        help="Path to sqlopt CLI executable (_build/native/release/build/cmd/main/main.exe).",
    )
    parser.add_argument(
        "--scale",
        type=int,
        default=2,
        help="TPC-H catalog scale factor (default: 2).",
    )
    parser.add_argument(
        "--levels",
        type=str,
        default="O0,O7,O8",
        help="Comma-separated sqlopt optimization tiers to verify (default: O0,O7,O8).",
    )
    parser.add_argument(
        "--batch-size",
        type=int,
        default=64,
        help="Number of SQL queries per CLI invocation batch (default: 64).",
    )
    parser.add_argument(
        "--markdown-report",
        type=Path,
        default=None,
        help="Optional path to emit a Markdown conformance report (e.g. CONFORMANCE.md).",
    )
    parser.add_argument(
        "--quiet",
        action="store_true",
        help="Suppress per-query progress lines on stdout.",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    t0 = time.perf_counter()

    bin_path: Path = args.bin.resolve()
    if not bin_path.is_file():
        print(
            f"[ERROR] sqlopt binary not found at: {bin_path}\n"
            "Build it first with `moon build --target native --release` or pass `--bin <path>`.",
            file=sys.stderr,
        )
        return 2

    levels = [lv.strip() for lv in args.levels.split(",") if lv.strip()]
    if not levels:
        print("[ERROR] At least one optimization level must be specified via --levels.", file=sys.stderr)
        return 2

    cases: list[QueryCase] = [*TPCH_QUERIES, *ADVERSARIAL_QUERIES]
    sqlopt_queries = [c.sql for c in cases]

    # 1. Export deterministic TPC-H catalog from sqlopt and populate SQLite oracle
    tpch_dump = run_sqlopt_dump_tpch(bin_path, args.scale)
    tpch_table_counts = [
        (str(t["name"]), len(t.get("rows", []))) for t in tpch_dump["tables"]
    ]
    conn = build_sqlite_oracle(tpch_dump, ADVERSARIAL_SETUP_SQL)

    try:
        sqlite_results: list[QueryExecResult] = []
        for c in cases:
            if c.setup_sql is not None and c.setup_sql.strip():
                conn.executescript(c.setup_sql)
            sqlite_results.append(
                run_sqlite_query(conn, c.sqlite_sql if c.sqlite_sql is not None else c.sql)
            )
    finally:
        conn.close()

    # 2. Execute identical workload across each requested sqlopt optimization level
    level_results: dict[str, list[QueryExecResult]] = {}
    for lv in levels:
        level_results[lv] = run_sqlopt_conformance_batch(
            bin_path=bin_path,
            scale=args.scale,
            level=lv,
            setup_sql=ADVERSARIAL_SETUP_SQL,
            queries=sqlopt_queries,
            batch_size=args.batch_size,
            query_setups=[c.setup_sql for c in cases],
        )

    # 3. Perform 3-way differential verification (SQLite === O0 === O7)
    verdicts: list[CaseVerdict] = []
    ref_level = levels[0]
    for idx, case in enumerate(cases):
        ordered = has_top_level_order_by(case.sql)
        sq_res = sqlite_results[idx]
        lv_rows: dict[str, int] = {}
        lv_ok: dict[str, bool] = {}
        max_diff = 0.0
        details: list[str] = []

        for lv in levels:
            so_res = level_results[lv][idx]
            lv_rows[lv] = len(so_res.rows)
            ok, diff, msg = results_equal(
                sq_res, so_res, ordered=ordered, check_columns=case.check_columns
            )
            lv_ok[lv] = ok
            if diff > max_diff:
                max_diff = diff
            if not ok:
                details.append(f"[SQLite vs {lv}] {msg}")

        # Direct cross-tier check (e.g. O0_Baseline === O7_HolisticFusion)
        cross_ok = True
        ref_res = level_results[ref_level][idx]
        for lv in levels[1:]:
            ok_x, diff_x, msg_x = results_equal(
                ref_res,
                level_results[lv][idx],
                ordered=ordered,
                check_columns=case.check_columns,
            )
            if diff_x > max_diff:
                max_diff = diff_x
            if not ok_x:
                cross_ok = False
                details.append(f"[{ref_level} vs {lv}] {msg_x}")

        verdict = CaseVerdict(
            case=case,
            ordered=ordered,
            sqlite_rows=len(sq_res.rows),
            level_rows=lv_rows,
            level_ok=lv_ok,
            cross_o0_ok=cross_ok,
            max_scaled_diff=max_diff,
            detail="; ".join(details),
        )
        verdicts.append(verdict)

        if not args.quiet:
            tag = "PASS" if verdict.passed else "FAIL"
            mode = "ordered" if ordered else "multiset"
            drift = "0" if max_diff == 0.0 else f"{max_diff:.2e}"
            print(
                f"[{tag}] {case.qid} ({case.suite:<11} | {mode:<8} | rows={verdict.sqlite_rows:<4} | drift={drift}): {case.title}"
            )
            if not verdict.passed:
                print(f"       -> {verdict.detail}", file=sys.stderr)

    elapsed_s = time.perf_counter() - t0
    passed_cnt = sum(1 for v in verdicts if v.passed)
    tpch_cnt = sum(1 for v in verdicts if v.case.suite == "TPC-H" and v.passed)
    adv_cnt = sum(1 for v in verdicts if v.case.suite == "Adversarial" and v.passed)

    if args.markdown_report is not None:
        report_md = format_markdown_report(
            verdicts=verdicts,
            levels=levels,
            scale=args.scale,
            tpch_table_counts=tpch_table_counts,
            elapsed_s=elapsed_s,
        )
        args.markdown_report.parent.mkdir(parents=True, exist_ok=True)
        args.markdown_report.write_text(report_md, encoding="utf-8")
        if not args.quiet:
            print(f"\nWrote Markdown conformance report to: {args.markdown_report}")

    print(
        f"\nConformance Summary (SQLite {sqlite3.sqlite_version} vs sqlopt {','.join(levels)} at scale={args.scale}): "
        f"{passed_cnt}/{len(verdicts)} passed "
        f"(TPC-H: {tpch_cnt}/{len(TPCH_QUERIES)}, Adversarial: {adv_cnt}/{len(ADVERSARIAL_QUERIES)}) "
        f"in {elapsed_s * 1000.0:.1f} ms."
    )
    return 0 if passed_cnt == len(verdicts) else 1


if __name__ == "__main__":
    sys.exit(main())
