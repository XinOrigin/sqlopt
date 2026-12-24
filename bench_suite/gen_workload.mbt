///|
/// Generalized anti-overfit analytical workload (`G01`–`G20`) built on the same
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

///|
/// Return the 20 generalized anti-overfit benchmark queries (`G01`–`G20`).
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
  ]
}

///|
/// Run the 20-query generalized anti-overfit suite at `level`.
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
