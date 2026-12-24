///|
/// Generalized anti-overfit analytical workload (`G01`–`G30`) built on the same
/// deterministic 7-table TPC-H catalog (`build_tpch_catalog`).
///
/// Deliberately covers query shapes that are NOT represented (or only lightly
/// represented) in the canonical 12-query suite so Round 9 optimizations cannot
/// overfit `Q01`–`Q12`:
/// - `SELECT DISTINCT` + `ORDER BY` + `LIMIT`/`OFFSET`
/// - `COUNT(DISTINCT)` / `SUM(DISTINCT)` and scalar (ungrouped) aggregation
/// - multi-key `GROUP BY` (2–3 keys) with `HAVING` (`AND`/`OR`/`IS NULL`/aliases)
/// - 4-table snowflake joins in both fact-first and dimension-first orientations
/// - `LEFT JOIN` (ON predicates, chained outer joins, `IS NULL` anti-pattern)
/// - correlated `EXISTS` / `NOT EXISTS`, uncorrelated `IN` / `NOT IN` subqueries
/// - lexical string filters (`LIKE`, `<`, `>=`, `<>`, `IN` list, `IS NULL`)
/// - derived table in `FROM`, comma cross-join rewrite, multi-branch `CASE WHEN`
/// - bounded Top-K with `OFFSET` and deterministic tie-breakers
/// - Round 10 shapes: RIGHT/FULL OUTER/NATURAL JOIN, window functions
///   (`ROW_NUMBER`/`RANK`/`SUM`/`AVG`/`COUNT OVER`), large `IN` lists, `LIKE`
///   prefix ranges, `IS NULL` probes, Top-K heaps, CTE column aliases and
///   `UNION DISTINCT`

///|
/// Return the 30 generalized anti-overfit benchmark queries (`G01`–`G30`).
pub fn generic_queries() -> Array[BenchmarkQuery] {
  let g01 =
    #|SELECT DISTINCT c.c_mktsegment, c.c_nationkey
    #|FROM customer c
    #|WHERE c.c_acctbal > 2000.0
    #|ORDER BY c.c_mktsegment ASC, c.c_nationkey ASC
    #|LIMIT 12 OFFSET 3
  let g02 =
    #|SELECT o.o_orderpriority, o.o_orderstatus, COUNT(*) AS cnt, SUM(o.o_totalprice) AS total
    #|FROM orders o
    #|WHERE o.o_orderdate BETWEEN 30 AND 300
    #|GROUP BY o.o_orderpriority, o.o_orderstatus
    #|HAVING COUNT(*) >= 5 AND SUM(o.o_totalprice) > 1000.0
    #|ORDER BY total DESC, o.o_orderpriority ASC, o.o_orderstatus ASC
  let g03 =
    #|SELECT r.r_name, c.c_mktsegment, COUNT(*) AS orders_cnt, SUM(o.o_totalprice) AS revenue
    #|FROM region r
    #|JOIN nation n ON r.r_regionkey = n.n_regionkey
    #|JOIN customer c ON n.n_nationkey = c.c_nationkey
    #|JOIN orders o ON c.c_custkey = o.o_custkey
    #|WHERE r.r_name IN ('ASIA', 'EUROPE')
    #|  AND o.o_orderdate >= 60
    #|GROUP BY r.r_name, c.c_mktsegment
    #|ORDER BY r.r_name ASC, revenue DESC, c.c_mktsegment ASC
  let g04 =
    #|SELECT c.c_mktsegment, COUNT(*) AS all_cust, COUNT(o.o_orderkey) AS matched, SUM(COALESCE(o.o_totalprice, 0.0)) AS total
    #|FROM customer c
    #|LEFT JOIN orders o ON c.c_custkey = o.o_custkey AND o.o_orderstatus <> 'P'
    #|WHERE c.c_acctbal > 1000.0
    #|GROUP BY c.c_mktsegment
    #|ORDER BY c.c_mktsegment ASC
  let g05 =
    #|SELECT c.c_nationkey, COUNT(*) AS rows_all, COUNT(o.o_orderkey) AS ord_cnt, COUNT(l.l_orderkey) AS line_cnt, SUM(COALESCE(l.l_extendedprice, 0.0)) AS gross
    #|FROM customer c
    #|LEFT JOIN orders o ON c.c_custkey = o.o_custkey
    #|LEFT JOIN lineitem l ON o.o_orderkey = l.l_orderkey
    #|WHERE c.c_custkey <= 120
    #|GROUP BY c.c_nationkey
    #|ORDER BY c.c_nationkey ASC
  let g06 =
    #|SELECT p.p_brand, COUNT(*) AS parts
    #|FROM part p
    #|WHERE p.p_type = 'STEEL'
    #|  AND EXISTS (
    #|    SELECT 1 FROM lineitem l
    #|    WHERE l.l_partkey = p.p_partkey AND l.l_quantity >= 40 AND l.l_returnflag = 'R'
    #|  )
    #|GROUP BY p.p_brand
    #|HAVING COUNT(*) >= 1
    #|ORDER BY parts DESC, p.p_brand ASC
  let g07 =
    #|SELECT c.c_custkey, c.c_name, c.c_acctbal
    #|FROM customer c
    #|WHERE c.c_name LIKE 'Customer#1%'
    #|  AND NOT EXISTS (
    #|    SELECT 1 FROM orders o WHERE o.o_custkey = c.c_custkey AND o.o_orderstatus = 'F'
    #|  )
    #|ORDER BY c.c_acctbal DESC, c.c_custkey ASC
    #|LIMIT 10 OFFSET 2
  let g08 =
    #|SELECT s.s_tier, COUNT(*) AS supp_cnt, AVG(s.s_acctbal) AS avg_bal
    #|FROM supplier s
    #|WHERE s.s_nationkey IN (
    #|  SELECT n.n_nationkey FROM nation n WHERE n.n_regionkey = 1
    #|)
    #|GROUP BY s.s_tier
    #|ORDER BY avg_bal DESC, s.s_tier ASC
  let g09 =
    #|SELECT p.p_type, COUNT(*) AS cnt, MIN(p.p_name) AS first_part, MAX(p.p_name) AS last_part
    #|FROM part p
    #|WHERE p.p_container <> 'RARE_BOX'
    #|  AND p.p_partkey NOT IN (
    #|    SELECT l.l_partkey FROM lineitem l WHERE l.l_quantity >= 45
    #|  )
    #|GROUP BY p.p_type
    #|ORDER BY cnt DESC, p.p_type ASC
  let g10 =
    #|SELECT o.o_orderstatus, COUNT(*) AS cnt, SUM(o.o_totalprice) AS total
    #|FROM orders o
    #|WHERE (o.o_comment IS NULL OR o.o_comment >= 'order_batch_8')
    #|  AND o.o_orderpriority < '3-MEDIUM'
    #|GROUP BY o.o_orderstatus
    #|ORDER BY o.o_orderstatus ASC
  let g11 =
    #|SELECT c.c_mktsegment, c.c_vip, COUNT(*) AS cnt, SUM(c.c_acctbal) AS total_bal
    #|FROM customer c
    #|GROUP BY c.c_mktsegment, c.c_vip
    #|HAVING (c.c_vip IS NOT NULL AND COUNT(*) >= 2) OR SUM(c.c_acctbal) > 50000.0
    #|ORDER BY total_bal DESC, c.c_mktsegment ASC, c.c_vip ASC
  let g12 =
    #|SELECT d.seg, COUNT(*) AS cnt, SUM(d.amt) AS total
    #|FROM (
    #|  SELECT c.c_mktsegment AS seg, o.o_totalprice AS amt
    #|  FROM customer c
    #|  JOIN orders o ON c.c_custkey = o.o_custkey
    #|  WHERE o.o_orderdate <= 120
    #|) d
    #|GROUP BY d.seg
    #|HAVING SUM(d.amt) > 1000.0
    #|ORDER BY total DESC, d.seg ASC
  let g13 =
    #|SELECT n.n_name, SUM(CASE WHEN s.s_tier = 'GOLD' THEN 1 WHEN s.s_tier = 'SILVER' THEN 2 ELSE 0 END) AS tier_score, COUNT(*) AS total
    #|FROM supplier s, nation n, region r
    #|WHERE s.s_nationkey = n.n_nationkey
    #|  AND n.n_regionkey = r.r_regionkey
    #|  AND r.r_name = 'AFRICA'
    #|GROUP BY n.n_name
    #|HAVING COUNT(*) >= 1
    #|ORDER BY tier_score DESC, n.n_name ASC
  let g14 =
    #|SELECT COUNT(*) AS lines, COUNT(DISTINCT l.l_orderkey) AS orders, COUNT(DISTINCT l.l_partkey) AS parts, SUM(l.l_extendedprice) AS gross, AVG(l.l_discount) AS avg_disc, MIN(l.l_returnflag) AS min_flag, MAX(l.l_returnflag) AS max_flag
    #|FROM lineitem l
    #|WHERE l.l_shipdate BETWEEN 100 AND 200
  let g15 =
    #|SELECT o.o_orderkey, COUNT(*) AS line_cnt, SUM(l.l_extendedprice * (1.0 - l.l_discount)) AS net
    #|FROM orders o
    #|JOIN lineitem l ON o.o_orderkey = l.l_orderkey
    #|WHERE o.o_orderdate BETWEEN 50 AND 250
    #|GROUP BY o.o_orderkey
    #|ORDER BY net DESC, o.o_orderkey ASC
    #|LIMIT 15 OFFSET 5
  let g16 =
    #|SELECT DISTINCT s.s_tier, n.n_name
    #|FROM supplier s
    #|JOIN nation n ON s.s_nationkey = n.n_nationkey
    #|WHERE s.s_acctbal > 3000.0
    #|  AND n.n_name >= 'NATION_1'
    #|ORDER BY n.n_name ASC, s.s_tier ASC
    #|LIMIT 20 OFFSET 4
  let g17 =
    #|SELECT c.c_mktsegment, COUNT(*) AS dormant
    #|FROM customer c
    #|LEFT JOIN orders o ON c.c_custkey = o.o_custkey
    #|WHERE o.o_orderkey IS NULL
    #|  AND c.c_acctbal > 2500.0
    #|GROUP BY c.c_mktsegment
    #|ORDER BY dormant DESC, c.c_mktsegment ASC
  let g18 =
    #|SELECT p.p_partkey, p.p_name, p.p_retailprice
    #|FROM part p
    #|WHERE p.p_name LIKE 'Part_1%'
    #|  AND EXISTS (
    #|    SELECT 1 FROM lineitem l
    #|    WHERE l.l_partkey = p.p_partkey
    #|      AND (l.l_returnflag = 'A' OR l.l_quantity > 45)
    #|  )
    #|ORDER BY p.p_retailprice DESC, p.p_partkey ASC
    #|LIMIT 12
  let g19 =
    #|SELECT r.r_name, s.s_tier, COUNT(*) AS lines, SUM(l.l_quantity) AS qty
    #|FROM lineitem l
    #|JOIN supplier s ON l.l_suppkey = s.s_suppkey
    #|JOIN nation n ON s.s_nationkey = n.n_nationkey
    #|JOIN region r ON n.n_regionkey = r.r_regionkey
    #|WHERE l.l_shipdate >= 200
    #|  AND r.r_name <> 'AFRICA'
    #|GROUP BY r.r_name, s.s_tier
    #|HAVING SUM(l.l_quantity) >= 100
    #|ORDER BY qty DESC, r.r_name ASC, s.s_tier ASC
  let g20 =
    #|SELECT c.c_nationkey, COUNT(*) AS cust_cnt, COUNT(o.o_orderkey) AS ord_cnt, SUM(CASE WHEN o.o_orderpriority = '1-URGENT' THEN 1 ELSE 0 END) AS urgent_cnt
    #|FROM customer c
    #|LEFT JOIN orders o ON c.c_custkey = o.o_custkey AND o.o_orderdate BETWEEN 60 AND 300
    #|WHERE c.c_mktsegment IN ('BUILDING', 'MACHINERY')
    #|  AND c.c_acctbal >= 0.0
    #|GROUP BY c.c_nationkey
    #|HAVING COUNT(*) >= 2
    #|ORDER BY urgent_cnt DESC, c.c_nationkey ASC
    #|LIMIT 10 OFFSET 1
  let g21 =
    #|SELECT c.c_mktsegment, COUNT(*) AS rows_all, COUNT(o.o_orderkey) AS ord_cnt, SUM(COALESCE(o.o_totalprice, 0.0)) AS total
    #|FROM orders o
    #|RIGHT JOIN customer c ON o.o_custkey = c.c_custkey AND o.o_orderstatus <> 'P'
    #|WHERE c.c_acctbal > 1000.0
    #|GROUP BY c.c_mktsegment
    #|ORDER BY c.c_mktsegment ASC
  let g22 =
    #|SELECT COALESCE(c.c_nationkey, -1) AS nkey, COUNT(*) AS rows_all, COUNT(c.c_custkey) AS cust_cnt, COUNT(o.o_orderkey) AS ord_cnt, SUM(CASE WHEN c.c_custkey IS NULL THEN 1 ELSE 0 END) AS orphan_orders
    #|FROM customer c
    #|FULL OUTER JOIN orders o ON c.c_custkey = o.o_custkey AND o.o_orderstatus <> 'P'
    #|WHERE c.c_acctbal > 5000.0 OR o.o_totalprice > 2000.0
    #|GROUP BY COALESCE(c.c_nationkey, -1)
    #|ORDER BY nkey ASC
  let g23 =
    #|SELECT l_orderkey, l_linenumber, l_extendedprice, rn
    #|FROM (
    #|  SELECT l_orderkey, l_linenumber, l_extendedprice,
    #|    ROW_NUMBER() OVER (PARTITION BY l_orderkey ORDER BY l_extendedprice DESC, l_linenumber ASC) AS rn
    #|  FROM lineitem
    #|  WHERE l_shipdate >= 100
    #|) t
    #|WHERE rn <= 3
    #|ORDER BY l_orderkey ASC, rn ASC
  let g24 =
    #|SELECT o_orderpriority, o_orderdate, day_total,
    #|  SUM(day_total) OVER (PARTITION BY o_orderpriority ORDER BY o_orderdate ASC) AS cum_total,
    #|  RANK() OVER (PARTITION BY o_orderpriority ORDER BY day_total DESC) AS day_rank
    #|FROM (
    #|  SELECT o_orderpriority, o_orderdate, SUM(o_totalprice) AS day_total
    #|  FROM orders
    #|  WHERE o_orderdate BETWEEN 30 AND 120
    #|  GROUP BY o_orderpriority, o_orderdate
    #|) d
    #|ORDER BY o_orderpriority ASC, o_orderdate ASC
  let g25 =
    #|SELECT c_custkey, c_mktsegment, c_acctbal,
    #|  AVG(c_acctbal) OVER (PARTITION BY c_mktsegment) AS seg_avg,
    #|  COUNT(*) OVER (PARTITION BY c_mktsegment) AS seg_cnt
    #|FROM customer
    #|WHERE c_acctbal > 0.0
    #|ORDER BY c_mktsegment ASC, c_acctbal DESC, c_custkey ASC
    #|LIMIT 25
  let g26 =
    #|SELECT p_brand, COUNT(*) AS cnt, SUM(p_retailprice) AS total
    #|FROM part
    #|WHERE p_partkey IN (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 42, 43, 44, 45, 46, 47, 48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 58, 59, 60, 61, 62, 63, 64, 1, 2, 64, -1, -2)
    #|GROUP BY p_brand
    #|ORDER BY cnt DESC, p_brand ASC
  let g27 =
    #|SELECT p_partkey, p_name, p_retailprice
    #|FROM part
    #|WHERE p_name LIKE 'Part_1%'
    #|  AND p_retailprice >= 100.0
    #|ORDER BY p_retailprice DESC, p_partkey ASC
    #|LIMIT 15
  let g28 =
    #|SELECT o_orderstatus, COUNT(*) AS cnt, SUM(o_totalprice) AS total
    #|FROM orders
    #|WHERE o_comment IS NULL
    #|GROUP BY o_orderstatus
    #|ORDER BY o_orderstatus ASC
  let g29 =
    #|SELECT o.o_orderkey, o.o_custkey, o.o_totalprice, o.o_orderdate
    #|FROM orders o
    #|JOIN customer c ON o.o_custkey = c.c_custkey
    #|WHERE c.c_mktsegment IN ('BUILDING', 'MACHINERY')
    #|  AND o.o_orderdate BETWEEN 50 AND 300
    #|ORDER BY o.o_totalprice DESC, o.o_orderdate ASC, o.o_orderkey ASC
    #|LIMIT 20 OFFSET 5
  let g30 =
    #|WITH seg_cust(k, seg, bal) AS (
    #|  SELECT c_custkey, c_mktsegment, c_acctbal FROM customer WHERE c_acctbal > 2000.0
    #|),
    #|seg_ord(k, total) AS (
    #|  SELECT o_custkey, SUM(o_totalprice) FROM orders WHERE o_orderdate <= 200 GROUP BY o_custkey
    #|)
    #|SELECT k, seg, bal, total
    #|FROM seg_cust NATURAL JOIN seg_ord
    #|WHERE total > 500.0
    #|UNION DISTINCT
    #|SELECT c_custkey, c_mktsegment, c_acctbal, 0.0
    #|FROM customer
    #|WHERE c_custkey <= 5
    #|ORDER BY k ASC
    #|LIMIT 30
  [
    {
      id: "G01",
      title: "Distinct Segment-Nation Pairs with Paged Ordering",
      category: "SELECT DISTINCT + Multi-Key ORDER BY + LIMIT/OFFSET",
      sql: g01,
    },
    {
      id: "G02",
      title: "Order Priority-Status Revenue with Compound HAVING",
      category: "Multi-Key GROUP BY + HAVING AND + SUM",
      sql: g02,
    },
    {
      id: "G03",
      title: "Regional Segment Revenue (4-Table Snowflake)",
      category: "4-Table Snowflake (Region-Nation-Customer-Orders) + IN List",
      sql: g03,
    },
    {
      id: "G04",
      title: "Customer Order Coverage with ON-Predicate Outer Join",
      category: "LEFT JOIN ON <> + COUNT(col) + COALESCE",
      sql: g04,
    },
    {
      id: "G05",
      title: "Chained Customer-Order-Lineitem Outer Join",
      category: "Two-Level LEFT JOIN Chain + Nullable Aggregates",
      sql: g05,
    },
    {
      id: "G06",
      title: "Steel Parts with Returned Bulk Lineitems",
      category: "Correlated EXISTS + String Equality + HAVING",
      sql: g06,
    },
    {
      id: "G07",
      title: "High-Balance Customers Without Fulfilled Orders",
      category: "Correlated NOT EXISTS + LIKE Prefix + Top-K OFFSET",
      sql: g07,
    },
    {
      id: "G08",
      title: "Regional Supplier Tier Balances",
      category: "Uncorrelated IN Subquery + AVG + ORDER BY",
      sql: g08,
    },
    {
      id: "G09",
      title: "Non-Rare Parts Without Bulk Lineitems",
      category: "NOT IN Subquery + MIN/MAX Lexical Strings",
      sql: g09,
    },
    {
      id: "G10",
      title: "Priority Orders with Nullable Comment Range",
      category: "String OR / IS NULL / Lexical Range Filter",
      sql: g10,
    },
    {
      id: "G11",
      title: "Segment-VIP Balance Breakdown with OR HAVING",
      category: "Nullable Group Key + HAVING OR/IS NOT NULL",
      sql: g11,
    },
    {
      id: "G12",
      title: "Derived-Table Segment Revenue",
      category: "Derived Table in FROM + GROUP BY + HAVING",
      sql: g12,
    },
    {
      id: "G13",
      title: "African Supplier Tier Score",
      category: "Comma Cross-Join Rewrite + Multi-Branch CASE WHEN",
      sql: g13,
    },
    {
      id: "G14",
      title: "Lineitem Scalar Aggregate with Distinct Counts",
      category: "Ungrouped Scalar Agg + COUNT(DISTINCT) + String MIN/MAX",
      sql: g14,
    },
    {
      id: "G15",
      title: "Top-K Net Order Revenue with Offset",
      category: "Join + GROUP BY + Top-K OFFSET + Tie-Breaker",
      sql: g15,
    },
    {
      id: "G16",
      title: "Distinct Supplier Tier-Nation Pairs",
      category: "DISTINCT over Join + String Range + LIMIT/OFFSET",
      sql: g16,
    },
    {
      id: "G17",
      title: "Dormant High-Balance Customers via IS NULL",
      category: "LEFT JOIN + WHERE IS NULL Anti-Pattern",
      sql: g17,
    },
    {
      id: "G18",
      title: "Part Prefix with OR-Correlated EXISTS",
      category: "Correlated EXISTS with OR + LIKE + Top-K",
      sql: g18,
    },
    {
      id: "G19",
      title: "Non-African Regional Supplier Volume",
      category: "4-Table Snowflake (Lineitem-Supplier-Nation-Region) + HAVING",
      sql: g19,
    },
    {
      id: "G20",
      title: "Segment Customer Order Urgency by Nation",
      category: "LEFT JOIN BETWEEN ON + IN List + CASE + HAVING + OFFSET",
      sql: g20,
    },
    {
      id: "G21",
      title: "Customer Order Coverage via RIGHT JOIN",
      category: "RIGHT JOIN + ON Filter + Nullable Aggregates",
      sql: g21,
    },
    {
      id: "G22",
      title: "Customer-Order Full Outer Reconciliation",
      category: "FULL OUTER JOIN + ON Filter + COALESCE + CASE",
      sql: g22,
    },
    {
      id: "G23",
      title: "Top-3 Lineitems per Order by Extended Price",
      category: "Window ROW_NUMBER + PARTITION BY + Derived Top-N",
      sql: g23,
    },
    {
      id: "G24",
      title: "Order Priority Daily Revenue Rank with Cumulative Window Sum",
      category: "Window RANK + SUM OVER (PARTITION BY ORDER BY) over Derived Aggregate",
      sql: g24,
    },
    {
      id: "G25",
      title: "Segment Balance vs Segment Average",
      category: "Window AVG/COUNT OVER (PARTITION BY) + Top-K LIMIT",
      sql: g25,
    },
    {
      id: "G26",
      title: "Large Partkey IN-List Promotion",
      category: "Large IN List (64+ literals) + GROUP BY",
      sql: g26,
    },
    {
      id: "G27",
      title: "Part Prefix Range with Top-K",
      category: "LIKE 'prefix%' Range Rewrite + ORDER BY/LIMIT",
      sql: g27,
    },
    {
      id: "G28",
      title: "Orders with Missing Comments by Status",
      category: "IS NULL Index Probe + Grouped Agg",
      sql: g28,
    },
    {
      id: "G29",
      title: "Top-K Segment Orders by Total Price with Offset",
      category: "Top-K Heap + Join + Multi-Key ORDER BY + OFFSET",
      sql: g29,
    },
    {
      id: "G30",
      title: "Segment Customer-Order Natural Join with CTE Aliases and UNION DISTINCT",
      category: "WITH Column Aliases + NATURAL JOIN + UNION DISTINCT",
      sql: g30,
    },
  ]
}

///|
/// Run the 30-query generalized anti-overfit suite at `level`.
pub fn evaluate_generic_suite(
  catalog : @types.Catalog,
  stats : @stats.StatsCatalog,
  level : @plan.OptLevel,
  repeats~ : Int32 = 3,
  reference~ : Array[@types.QueryResult]? = None,
) -> (SuiteSummary, Array[@types.QueryResult]) raise @types.SqlOptError {
  evaluate_queries(
    catalog,
    stats,
    generic_queries(),
    level,
    repeats~,
    reference~,
  )
}
