///|
/// Deterministic TPC-H & Join-Order-Benchmark (JOB) analytical workload generator
/// and 12-query multi-round evaluation harness.

///|
#derive(@debug.Debug)
pub(all) struct BenchmarkQuery {
  id : String
  title : String
  category : String
  sql : String
}

///|
#derive(@debug.Debug)
pub(all) struct QueryEvalReport {
  query_id : String
  level : @plan.OptLevel
  est_cost : Double
  est_rows : Double
  output_rows : Int32
  total_work : Int32
  logical_work : Int32
  rows_scanned : Int32
  join_comparisons : Int32
  hash_probes : Int32
  subquery_evals : Int32
  sort_comparisons : Int32
  plan_time_us : Double
  exec_time_us : Double
}

///|
#derive(@debug.Debug)
pub(all) struct SuiteSummary {
  level : @plan.OptLevel
  queries : Array[QueryEvalReport]
  total_est_cost : Double
  total_work : Int32
  total_logical_work : Int32
  total_plan_time_us : Double
  total_exec_time_us : Double
}

///|
priv struct DetRng {
  mut state : UInt64
}

///|
fn DetRng::new(seed : UInt64) -> DetRng {
  { state: seed ^ 0x9e3779b97f4a7c15UL, }
}

///|
fn DetRng::next_u32(self : DetRng) -> Int32 {
  self.state = self.state * 6364136223846793005UL + 1442695040888963407UL
  ((self.state >> 33).to_uint() & 0x7fffffffU).reinterpret_as_int()
}

///|
fn DetRng::range(self : DetRng, lo : Int32, hi_exclusive : Int32) -> Int32 {
  if hi_exclusive <= lo {
    lo
  } else {
    lo + self.next_u32() % (hi_exclusive - lo)
  }
}

///|
/// Build a deterministic 7-table TPC-H-inspired analytical catalog with
/// realistic Zipfian hot-key skew, orphan dimension rows, and nullable fields.
///
/// Default `scale = 2` yields:
/// - `region`: 5 rows
/// - `nation`: 25 rows
/// - `supplier`: 60 rows
/// - `part`: 120 rows
/// - `customer`: 160 rows (~25% dormant customers with 0 orders)
/// - `orders`: 480 rows (clustered ascending on `o_orderkey`)
/// - `lineitem`: 1,200 rows (clustered ascending on `l_orderkey`)
pub fn build_tpch_catalog(
  scale~ : Int32 = 2,
) -> (@types.Catalog, @stats.StatsCatalog) raise @types.SqlOptError {
  let s = if scale < 1 { 1 } else { scale }
  let cat = @types.Catalog::new()
  let rng = DetRng::new(20261219UL)

  // 1. `region` (5 rows)
  let region = cat.create_table("region", [
    { name: "r_regionkey", col_type: TInt, nullable: false, },
    { name: "r_name", col_type: TStr, nullable: false, },
    { name: "r_comment", col_type: TStr, nullable: true, },
  ])
  let rnames = ["AFRICA", "AMERICA", "ASIA", "EUROPE", "MIDDLE EAST"]
  for i in 0..<5 {
    region.insert_row([
      Int(i),
      Str(rnames[i]),
      Str("Region commentary #" + i.to_string()),
    ])
  }

  // 2. `nation` (25 rows)
  let nation = cat.create_table("nation", [
    { name: "n_nationkey", col_type: TInt, nullable: false, },
    { name: "n_name", col_type: TStr, nullable: false, },
    { name: "n_regionkey", col_type: TInt, nullable: false, },
    { name: "n_comment", col_type: TStr, nullable: true, },
  ])
  for i in 0..<25 {
    nation.insert_row([
      Int(i),
      Str("NATION_" + i.to_string()),
      Int(i % 5),
      Str("Nation tier " + (i / 5).to_string()),
    ])
  }

  // 3. `supplier` (30 * s rows)
  let n_supp = 30 * s
  let supplier = cat.create_table("supplier", [
    { name: "s_suppkey", col_type: TInt, nullable: false, },
    { name: "s_name", col_type: TStr, nullable: false, },
    { name: "s_nationkey", col_type: TInt, nullable: false, },
    { name: "s_acctbal", col_type: TFloat, nullable: false, },
    { name: "s_tier", col_type: TStr, nullable: false, },
    { name: "s_comment", col_type: TStr, nullable: true, },
  ])
  let tiers = ["GOLD", "SILVER", "BRONZE", "STANDARD"]
  for i in 1..<=n_supp {
    let nkey = rng.range(0, 25)
    let bal = (rng.range(-500, 9500) * 10).to_double() / 10.0
    supplier.insert_row([
      Int(i),
      Str("Supplier#" + i.to_string()),
      Int(nkey),
      Float(bal),
      Str(tiers[i % 4]),
      if i % 9 == 0 {
        Null
      } else {
        Str("verified supplier")
      },
    ])
  }

  // 4. `part` (60 * s rows — includes skewed `p_container`: 2 rare `'RARE_BOX'` rows vs Zipfian `'SM_CASE'`)
  let n_part = 60 * s
  let part = cat.create_table("part", [
    { name: "p_partkey", col_type: TInt, nullable: false, },
    { name: "p_name", col_type: TStr, nullable: false, },
    { name: "p_brand", col_type: TStr, nullable: false, },
    { name: "p_type", col_type: TStr, nullable: false, },
    { name: "p_size", col_type: TInt, nullable: false, },
    { name: "p_container", col_type: TStr, nullable: false, },
    { name: "p_retailprice", col_type: TFloat, nullable: false, },
  ])
  let ptypes = ["STEEL", "COPPER", "BRASS", "TIN", "NICKEL"]
  for i in 1..<=n_part {
    let brand = "Brand#" + (10 + i % 15).to_string()
    let container = if i <= 2 {
      "RARE_BOX"
    } else if i % 3 != 0 {
      "SM_CASE"
    } else if i % 2 == 0 {
      "LG_DRUM"
    } else {
      "MED_BAG"
    }
    part.insert_row([
      Int(i),
      Str("Part_" + i.to_string()),
      Str(brand),
      Str(ptypes[i % 5]),
      Int(1 + i % 50),
      Str(container),
      Float(90.0 + (i % 80).to_double() * 1.5),
    ])
  }

  // 5. `customer` (80 * s rows — customers `1 .. 60*s` are active, `60*s+1 .. 80*s` are dormant!)
  let n_cust = 80 * s
  let active_cust = 60 * s
  let customer = cat.create_table("customer", [
    { name: "c_custkey", col_type: TInt, nullable: false, },
    { name: "c_name", col_type: TStr, nullable: false, },
    { name: "c_nationkey", col_type: TInt, nullable: false, },
    { name: "c_mktsegment", col_type: TStr, nullable: false, },
    { name: "c_acctbal", col_type: TFloat, nullable: false, },
    { name: "c_vip", col_type: TStr, nullable: true, },
  ])
  let segments = [
    "AUTOMOBILE", "BUILDING", "FURNITURE", "MACHINERY", "HOUSEHOLD",
  ]
  for i in 1..<=n_cust {
    let nkey = rng.range(0, 25)
    let bal = (rng.range(-200, 9800) * 10).to_double() / 10.0
    customer.insert_row([
      Int(i),
      Str("Customer#" + i.to_string()),
      Int(nkey),
      Str(segments[i % 5]),
      Float(bal),
      if i % 7 == 0 {
        Str("VIP")
      } else {
        Null
      },
    ])
  }

  // 6. `orders` (240 * s rows, clustered ascending by `o_orderkey`)
  let n_orders = 240 * s
  let orders = cat.create_table("orders", [
    { name: "o_orderkey", col_type: TInt, nullable: false, },
    { name: "o_custkey", col_type: TInt, nullable: false, },
    { name: "o_orderstatus", col_type: TStr, nullable: false, },
    { name: "o_totalprice", col_type: TFloat, nullable: false, },
    { name: "o_orderdate", col_type: TInt, nullable: false, },
    { name: "o_orderpriority", col_type: TStr, nullable: false, },
    { name: "o_comment", col_type: TStr, nullable: true, },
  ])
  let statuses = ["O", "F", "P"]
  let priorities = [
    "1-URGENT", "2-HIGH", "3-MEDIUM", "4-NOT SPECIFIED", "5-LOW",
  ]
  for i in 1..<=n_orders {
    // Zipf-like hot customer bias: 50% of orders go to top 15% of active customers
    let ckey = if rng.range(0, 100) < 50 {
      rng.range(1, 1 + active_cust / 6)
    } else {
      rng.range(1, active_cust + 1)
    }
    let odate = rng.range(1, 366)
    let price = 150.0 + rng.range(10, 2500).to_double() * 1.25
    orders.insert_row([
      Int(i),
      Int(ckey),
      Str(statuses[i % 3]),
      Float(price),
      Int(odate),
      Str(priorities[i % 5]),
      if i % 6 == 0 {
        Null
      } else {
        Str("order_batch_" + (i % 12).to_string())
      },
    ])
  }

  // 7. `lineitem` (600 * s rows, clustered ascending by `l_orderkey`)
  let n_lines = 600 * s
  let lineitem = cat.create_table("lineitem", [
    { name: "l_orderkey", col_type: TInt, nullable: false, },
    { name: "l_linenumber", col_type: TInt, nullable: false, },
    { name: "l_partkey", col_type: TInt, nullable: false, },
    { name: "l_suppkey", col_type: TInt, nullable: false, },
    { name: "l_quantity", col_type: TInt, nullable: false, },
    { name: "l_extendedprice", col_type: TFloat, nullable: false, },
    { name: "l_discount", col_type: TFloat, nullable: false, },
    { name: "l_tax", col_type: TFloat, nullable: true, },
    { name: "l_returnflag", col_type: TStr, nullable: false, },
    { name: "l_shipdate", col_type: TInt, nullable: false, },
    { name: "l_commitdate", col_type: TInt, nullable: false, },
    { name: "l_receiptdate", col_type: TInt, nullable: false, },
  ])
  let rflags = ["N", "A", "R"]
  for idx in 0..<n_lines {
    // Monotone non-decreasing `l_orderkey` (`1 .. n_orders`)
    let okey = 1 + idx * n_orders / n_lines
    // Zipf-like part distribution: rare parts 1..2 appear very rarely (~1%), hot parts appear frequently
    let pkey = if idx % 97 == 0 {
      1 + idx % 2
    } else if rng.range(0, 100) < 55 {
      rng.range(3, 3 + n_part / 5)
    } else {
      rng.range(3, n_part + 1)
    }
    let skey = rng.range(1, n_supp + 1)
    let qty = rng.range(1, 51)
    let disc = rng.range(0, 11).to_double() * 0.01
    let tax : @types.Value = if idx % 11 == 0 {
      Null
    } else {
      Float(rng.range(1, 9).to_double() * 0.01)
    }
    let ship = rng.range(10, 380)
    let commit = ship + rng.range(-10, 20)
    let receipt = ship + rng.range(1, 25)
    let ext_price = qty.to_double() * (100.0 + (pkey % 40).to_double())
    lineitem.insert_row([
      Int(okey),
      Int(1 + idx % 4),
      Int(pkey),
      Int(skey),
      Int(qty),
      Float(ext_price),
      Float(disc),
      tax,
      Str(rflags[idx % 3]),
      Int(ship),
      Int(commit),
      Int(receipt),
    ])
  }

  let stats = @stats.StatsCatalog::new()
  stats.analyze_catalog(cat)
  (cat, stats)
}

///|
/// Return the 12 canonical analytical benchmark queries (`Q1`–`Q12`).
pub fn canonical_queries() -> Array[BenchmarkQuery] {
  let q01 =
    #|SELECT l.l_orderkey, SUM(l.l_extendedprice * (1.0 - l.l_discount)) AS revenue, o.o_orderdate
    #|FROM lineitem l
    #|JOIN orders o ON l.l_orderkey = o.o_orderkey
    #|JOIN customer c ON o.o_custkey = c.c_custkey
    #|WHERE c.c_mktsegment = 'BUILDING'
    #|  AND o.o_orderdate < 140
    #|  AND l.l_shipdate > 150
    #|GROUP BY l.l_orderkey, o.o_orderdate
    #|ORDER BY revenue DESC
    #|LIMIT 10
  let q02 =
    #|SELECT n.n_name, SUM(l.l_extendedprice * (1.0 - l.l_discount)) AS revenue
    #|FROM lineitem l
    #|JOIN orders o ON l.l_orderkey = o.o_orderkey
    #|JOIN customer c ON o.o_custkey = c.c_custkey
    #|JOIN nation n ON c.c_nationkey = n.n_nationkey
    #|JOIN region r ON n.n_regionkey = r.r_regionkey
    #|WHERE r.r_name = 'ASIA'
    #|  AND o.o_orderdate BETWEEN 50 AND 220
    #|GROUP BY n.n_name
    #|ORDER BY revenue DESC
  let q03 =
    #|SELECT o.o_orderpriority, COUNT(*) AS order_count
    #|FROM orders o
    #|WHERE o.o_orderdate BETWEEN 40 AND 200
    #|  AND EXISTS (
    #|    SELECT 1 FROM lineitem l
    #|    WHERE l.l_orderkey = o.o_orderkey AND l.l_receiptdate > l.l_commitdate
    #|  )
    #|GROUP BY o.o_orderpriority
    #|ORDER BY o.o_orderpriority ASC
  let q04 =
    #|SELECT c.c_mktsegment, COUNT(*) AS dormant_cnt, SUM(c.c_acctbal) AS total_bal
    #|FROM customer c
    #|WHERE c.c_acctbal > 5000.0
    #|  AND NOT EXISTS (
    #|    SELECT 1 FROM orders o WHERE o.o_custkey = c.c_custkey
    #|  )
    #|GROUP BY c.c_mktsegment
    #|ORDER BY total_bal DESC
  let q05 =
    #|SELECT p.p_brand, COUNT(*) AS part_cnt, AVG(p.p_retailprice) AS avg_price
    #|FROM part p
    #|WHERE p.p_size <= 20
    #|  AND p.p_partkey IN (
    #|    SELECT l.l_partkey FROM lineitem l WHERE l.l_quantity >= 44
    #|  )
    #|GROUP BY p.p_brand
    #|ORDER BY part_cnt DESC, p.p_brand ASC
  let q06 =
    #|SELECT c.c_mktsegment, COUNT(*) AS cust_rows, COUNT(o.o_orderkey) AS matched_orders
    #|FROM customer c
    #|LEFT JOIN orders o ON c.c_custkey = o.o_custkey AND o.o_orderstatus = 'F'
    #|WHERE c.c_nationkey < 15
    #|GROUP BY c.c_mktsegment
    #|ORDER BY c.c_mktsegment ASC
  let q07 =
    #|SELECT o.o_orderkey, COUNT(*) AS items, SUM(l.l_extendedprice) AS gross
    #|FROM lineitem l
    #|JOIN orders o ON l.l_orderkey = o.o_orderkey
    #|JOIN customer c ON o.o_custkey = c.c_custkey
    #|WHERE c.c_custkey = 3
    #|  AND l.l_quantity >= 1 + 2
    #|GROUP BY o.o_orderkey
    #|ORDER BY o.o_orderkey ASC
  let q08 =
    #|SELECT n.n_name, SUM(l.l_extendedprice * (1.0 - l.l_discount)) AS volume
    #|FROM lineitem l
    #|JOIN orders o ON l.l_orderkey = o.o_orderkey
    #|JOIN part p ON l.l_partkey = p.p_partkey
    #|JOIN supplier s ON l.l_suppkey = s.s_suppkey
    #|JOIN nation n ON s.s_nationkey = n.n_nationkey
    #|JOIN region r ON n.n_regionkey = r.r_regionkey
    #|WHERE p.p_brand = 'Brand#12'
    #|  AND r.r_name = 'EUROPE'
    #|GROUP BY n.n_name
    #|ORDER BY volume DESC
  let q09 =
    #|SELECT s.s_tier, COUNT(*) AS shipments, SUM(l.l_quantity) AS total_qty
    #|FROM lineitem l
    #|JOIN supplier s ON l.l_suppkey = s.s_suppkey
    #|JOIN part p ON l.l_partkey = p.p_partkey
    #|WHERE p.p_container = 'RARE_BOX'
    #|  AND s.s_acctbal > -100.0
    #|GROUP BY s.s_tier
    #|ORDER BY total_qty DESC
  let q10 =
    #|SELECT o.o_orderkey, COUNT(*) AS line_cnt, SUM(l.l_extendedprice) AS total_price
    #|FROM orders o
    #|JOIN lineitem l ON o.o_orderkey = l.l_orderkey
    #|WHERE o.o_orderkey <= 120
    #|GROUP BY o.o_orderkey
    #|ORDER BY o.o_orderkey ASC
    #|LIMIT 15
  let q11 =
    #|SELECT n.n_name, SUM(CASE WHEN s.s_tier = 'GOLD' THEN 1 ELSE 0 END) AS gold_cnt, COUNT(*) AS supp_cnt
    #|FROM supplier s, nation n, region r
    #|WHERE s.s_nationkey = n.n_nationkey
    #|  AND n.n_regionkey = r.r_regionkey
    #|  AND r.r_name = 'AMERICA'
    #|GROUP BY n.n_name
    #|HAVING COUNT(*) >= 1
    #|ORDER BY gold_cnt DESC, n.n_name ASC
  let q12 =
    #|SELECT p.p_type, COUNT(*) AS ret_lines, SUM(COALESCE(l.l_tax, 0.0) * l.l_extendedprice) AS est_tax
    #|FROM lineitem l
    #|JOIN part p ON l.l_partkey = p.p_partkey
    #|JOIN supplier s ON l.l_suppkey = s.s_suppkey
    #|JOIN nation n ON s.s_nationkey = n.n_nationkey
    #|WHERE l.l_returnflag = 'R'
    #|  AND n.n_regionkey = 2
    #|GROUP BY p.p_type
    #|ORDER BY est_tax DESC
  [
    {
      id: "Q01",
      title: "Shipping Priority Revenue (TPC-H Q3)",
      category: "3-Way Star Join + Filter Pushdown",
      sql: q01,
    },
    {
      id: "Q02",
      title: "Local Regional Supplier Volume (TPC-H Q5)",
      category: "5-Way Fact-First Snowflake Reorder",
      sql: q02,
    },
    {
      id: "Q03",
      title: "Late-Delivery Order Priority Audit (TPC-H Q4)",
      category: "Correlated EXISTS Subquery Unnesting",
      sql: q03,
    },
    {
      id: "Q04",
      title: "Dormant High-Balance Customers (TPC-H Q22)",
      category: "Correlated NOT EXISTS Anti-Join",
      sql: q04,
    },
    {
      id: "Q05",
      title: "Bulk-Ordered Small Parts Promotion",
      category: "IN-Subquery Semi-Join Decorrelation",
      sql: q05,
    },
    {
      id: "Q06",
      title: "Customer Order Distribution incl. Zero-Order (TPC-H Q13)",
      category: "Outer Join Preservation + Null-Aware Agg",
      sql: q06,
    },
    {
      id: "Q07",
      title: "Single-Customer Transitive Key Propagation",
      category: "Transitive Equality & Constant Folding",
      sql: q07,
    },
    {
      id: "Q08",
      title: "European Brand#12 Supply Chain Margin (TPC-H Q8/Q9)",
      category: "6-Way Bushy Join Tree (Part+Line ⋈ Region+Nat+Supp+Ord)",
      sql: q08,
    },
    {
      id: "Q09",
      title: "Skewed Rare-Container Supplier Audit",
      category: "MCV + Equi-Depth Histogram Skewed Join",
      sql: q09,
    },
    {
      id: "Q10",
      title: "Clustered Order-Key Merge & Top-K Stream Aggregation",
      category: "Cascades Interesting-Order MergeJoin + StreamAgg",
      sql: q10,
    },
    {
      id: "Q11",
      title: "American Supplier Tier Breakdown",
      category: "Comma Cross-Join to Inner-Join Rewrite + CASE",
      sql: q11,
    },
    {
      id: "Q12",
      title: "Returned-Item Tax Exposure with NULL Coalescing",
      category: "4-Way Join + COALESCE + Three-Valued Logic",
      sql: q12,
    },
  ]
}

///|
/// Run an arbitrary benchmark query list at `level`, optionally verifying semantic
/// result equivalence against `reference_results` (e.g. `O0_Baseline` oracle).
pub fn evaluate_queries(
  catalog : @types.Catalog,
  stats : @stats.StatsCatalog,
  queries : Array[BenchmarkQuery],
  level : @plan.OptLevel,
  repeats~ : Int32 = 3,
  reference~ : Array[@types.QueryResult]? = None,
) -> (SuiteSummary, Array[@types.QueryResult]) raise @types.SqlOptError {
  let reports : Array[QueryEvalReport] = []
  let results : Array[@types.QueryResult] = []
  let reps = if repeats < 1 { 1 } else { repeats }
  let mut sum_cost = 0.0
  let mut sum_work = 0
  let mut sum_lwork = 0
  let mut sum_plan_us = 0.0
  let mut sum_exec_us = 0.0

  for q_idx in 0..<queries.length() {
    let q = queries[q_idx]
    let sel = @sql.parse_select_sql(q.sql)
    let bound = @plan.bind_select(catalog, sel)

    // Measure planning latency (`repeats` runs)
    let t_plan_start = @bench.monotonic_clock_start()
    let mut opt = @optimizer.optimize_bound(bound, catalog, stats, level)
    for _ in 1..<reps {
      opt = @optimizer.optimize_bound(bound, catalog, stats, level)
    }
    let plan_us = @bench.monotonic_clock_end(t_plan_start) / reps.to_double()

    // Measure execution latency (`repeats` runs)
    let t_exec_start = @bench.monotonic_clock_start()
    let mut res = @exec.execute_physical(opt.physical, opt.out_names, catalog)
    for _ in 1..<reps {
      res = @exec.execute_physical(opt.physical, opt.out_names, catalog)
    }
    let exec_us = @bench.monotonic_clock_end(t_exec_start) / reps.to_double()

    // Differential semantic check against `O0_Baseline` oracle if supplied
    match reference {
      Some(refs) =>
        if !@types.results_equiv(refs[q_idx], res, ordered=opt.has_order_by) {
          raise @types.ExecError(
            "Semantic mismatch on " +
            q.id +
            " at " +
            level.name() +
            ": expected " +
            refs[q_idx].rows.length().to_string() +
            " rows, got " +
            res.rows.length().to_string(),
          )
        }
      None => ()
    }

    let pcost = opt.physical.cost()
    let work = res.stats.total_work()
    let lwork = res.stats.logical_work()
    sum_cost += pcost.total_cost
    sum_work += work
    sum_lwork += lwork
    sum_plan_us += plan_us
    sum_exec_us += exec_us

    reports.push({
      query_id: q.id,
      level,
      est_cost: pcost.total_cost,
      est_rows: pcost.est_rows,
      output_rows: res.stats.output_rows,
      total_work: work,
      logical_work: lwork,
      rows_scanned: res.stats.rows_scanned,
      join_comparisons: res.stats.join_comparisons,
      hash_probes: res.stats.hash_probes,
      subquery_evals: res.stats.subquery_evals,
      sort_comparisons: res.stats.sort_comparisons,
      plan_time_us: plan_us,
      exec_time_us: exec_us,
    })
    results.push(res)
  }

  let summary : SuiteSummary = {
    level,
    queries: reports,
    total_est_cost: sum_cost,
    total_work: sum_work,
    total_logical_work: sum_lwork,
    total_plan_time_us: sum_plan_us,
    total_exec_time_us: sum_exec_us,
  }
  (summary, results)
}

///|
/// Run all 12 canonical benchmark queries at `level`, optionally verifying semantic
/// result equivalence against `reference_results` (e.g. `O0_Baseline` oracle).
pub fn evaluate_suite(
  catalog : @types.Catalog,
  stats : @stats.StatsCatalog,
  level : @plan.OptLevel,
  repeats~ : Int32 = 3,
  reference~ : Array[@types.QueryResult]? = None,
) -> (SuiteSummary, Array[@types.QueryResult]) raise @types.SqlOptError {
  evaluate_queries(
    catalog,
    stats,
    canonical_queries(),
    level,
    repeats~,
    reference~,
  )
}

///|
/// Format a Markdown comparison report for a `SuiteSummary`.
pub fn format_suite_summary(summary : SuiteSummary) -> String {
  let sb = StringBuilder()
  sb.write_string("### Suite Report: `" + summary.level.name() + "`\n")
  sb.write_string(
    "- Total Tuple/Operator Work: **" +
    summary.total_work.to_string() +
    "** | Logical Work: **" +
    summary.total_logical_work.to_string() +
    "**\n",
  )
  sb.write_string(
    "- Total Plan Time (us): **" +
    ((summary.total_plan_time_us * 100.0).round() / 100.0).to_string() +
    "** | Total Exec Time (us): **" +
    ((summary.total_exec_time_us * 100.0).round() / 100.0).to_string() +
    "**\n\n",
  )
  sb.write_string(
    "| Query | Rows Out | Scanned | Join Cmps | Hash Probes | Subq Evals | Total Work | Logical | Exec (us) |\n",
  )
  sb.write_string(
    "| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |\n",
  )
  for r in summary.queries {
    let us = (r.exec_time_us * 10.0).round() / 10.0
    sb.write_string(
      "| " +
      r.query_id +
      " | " +
      r.output_rows.to_string() +
      " | " +
      r.rows_scanned.to_string() +
      " | " +
      r.join_comparisons.to_string() +
      " | " +
      r.hash_probes.to_string() +
      " | " +
      r.subquery_evals.to_string() +
      " | " +
      r.total_work.to_string() +
      " | " +
      r.logical_work.to_string() +
      " | " +
      us.to_string() +
      " |\n",
    )
  }
  sb.to_string()
}
