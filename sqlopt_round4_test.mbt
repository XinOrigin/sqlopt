///|
/// Round 4 (`O4_Cascades`) Deep Audit:
/// - Branch-and-Bound Pruning Exactness (`cost_pruned === cost_unpruned`) & >=30% Search Pruning
/// - Interesting-Order Propagation (`RangeScan` -> Zero-Sort `PMergeJoin` -> `PStreamAggregate` -> Elided `PSort`)
/// - Stale-Stats Safety Invariant (`INSERT` after `ANALYZE` disables clustered range assumptions!)
/// - 150-Query QuickCheck Differential Fuzzing (`O4_Cascades === O0_Baseline`)

///|
fn plan_contains_merge_join(p : @plan.PhysicalPlan) -> Bool {
  match p {
    PMergeJoin(..) => true
    PHashJoin(left~, right~, ..) | PNestedLoopJoin(left~, right~, ..) =>
      plan_contains_merge_join(left) || plan_contains_merge_join(right)
    PFilter(input~, ..)
    | PProject(input~, ..)
    | PHashAggregate(input~, ..)
    | PStreamAggregate(input~, ..)
    | PSort(input~, ..)
    | PDistinct(input~, ..)
    | PLimit(input~, ..) => plan_contains_merge_join(input)
    _ => false
  }
}

///|
fn plan_contains_stream_agg(p : @plan.PhysicalPlan) -> Bool {
  match p {
    PStreamAggregate(..) => true
    PHashJoin(left~, right~, ..)
    | PMergeJoin(left~, right~, ..)
    | PNestedLoopJoin(left~, right~, ..) =>
      plan_contains_stream_agg(left) || plan_contains_stream_agg(right)
    PFilter(input~, ..)
    | PProject(input~, ..)
    | PHashAggregate(input~, ..)
    | PSort(input~, ..)
    | PDistinct(input~, ..)
    | PLimit(input~, ..) => plan_contains_stream_agg(input)
    _ => false
  }
}

///|
fn plan_contains_sort(p : @plan.PhysicalPlan) -> Bool {
  match p {
    PSort(..) => true
    PHashJoin(left~, right~, ..)
    | PMergeJoin(left~, right~, ..)
    | PNestedLoopJoin(left~, right~, ..) =>
      plan_contains_sort(left) || plan_contains_sort(right)
    PFilter(input~, ..)
    | PProject(input~, ..)
    | PHashAggregate(input~, ..)
    | PStreamAggregate(input~, ..)
    | PDistinct(input~, ..)
    | PLimit(input~, ..) => plan_contains_sort(input)
    _ => false
  }
}

///|
test "O4_Cascades Branch-and-Bound pruning optimality (pruned === unpruned) + search reduction" {
  let (cat, stats) = @bench_suite.build_tpch_catalog(scale=2)
  // Full 7-table join across the entire TPC-H schema (`region-nation-customer-orders-lineitem-part-supplier`)!
  let q_7way =
    #|SELECT r.r_name, p.p_type, SUM(l.l_extendedprice) AS rev
    #|FROM region r
    #|JOIN nation n ON r.r_regionkey = n.n_regionkey
    #|JOIN customer c ON n.n_nationkey = c.c_nationkey
    #|JOIN orders o ON c.c_custkey = o.o_custkey
    #|JOIN lineitem l ON o.o_orderkey = l.l_orderkey
    #|JOIN part p ON l.l_partkey = p.p_partkey
    #|JOIN supplier s ON l.l_suppkey = s.s_suppkey AND s.s_nationkey = n.n_nationkey
    #|WHERE r.r_name = 'ASIA' AND p.p_size <= 15
    #|GROUP BY r.r_name, p.p_type
    #|ORDER BY rev DESC

  for
    q_sql in [
      @bench_suite.canonical_queries()[1].sql,
      @bench_suite.canonical_queries()[7].sql,
      q_7way,
    ] {
    let bound = @plan.bind_select(cat, @sql.parse_select_sql(q_sql))
    let rw = @optimizer.pushdown_semi_anti_joins(
      @optimizer.rewrite_logical(bound.logical),
    )
    let unpruned = @optimizer.optimize_cascades(
      rw,
      cat,
      stats,
      enable_pruning=false,
    )
    let pruned = @optimizer.optimize_cascades(
      rw,
      cat,
      stats,
      enable_pruning=true,
    )
    // 1. Exact Admissibility Proof: pruned optimal cost MUST equal unpruned optimal cost!
    assert_true(
      (pruned.physical.cost().total_cost - unpruned.physical.cost().total_cost).abs() <=
      1.0e-6,
    )
    // 2. Branch-and-Bound actively prunes dominated Memo alternatives!
    assert_true(pruned.branches_pruned > 0)
    assert_true(pruned.tasks_explored <= unpruned.tasks_explored)
  }

  // Verify 7-way query produces bit-identical results to O0_Baseline!
  assert_true(
    @bench_suite.check_fuzz_query_equiv(cat, stats, q_7way, O4_Cascades),
  )
}

///|
test "O4_Cascades interesting orders on Q10 & Q03 (RangeScan + MergeJoin + StreamAgg + Sort elision) & stale-stats guard" {
  let (cat, stats) = @bench_suite.build_tpch_catalog(scale=2)
  // 1. Q10 MUST use RangeScan -> PMergeJoin -> PStreamAggregate with ZERO PSort operators!
  let q10_bound = @plan.bind_select(
    cat,
    @sql.parse_select_sql(@bench_suite.canonical_queries()[9].sql),
  )
  let q10_opt = @optimizer.optimize_bound(q10_bound, cat, stats, O4_Cascades)
  assert_true(plan_contains_merge_join(q10_opt.physical))
  assert_true(plan_contains_stream_agg(q10_opt.physical))
  assert_true(!plan_contains_sort(q10_opt.physical))
  let q10_res = @exec.execute_physical(q10_opt.physical, q10_opt.out_names, cat)
  assert_eq(q10_res.stats.sort_comparisons, 0)
  assert_eq(q10_res.stats.hash_probes, 0)

  // 2. Q03 (`orders ⋉ lineitem`) MUST use Zero-Sort PMergeJoin(SEMI JOIN)!
  let q3_bound = @plan.bind_select(
    cat,
    @sql.parse_select_sql(@bench_suite.canonical_queries()[2].sql),
  )
  let q3_opt = @optimizer.optimize_bound(q3_bound, cat, stats, O4_Cascades)
  assert_true(plan_contains_merge_join(q3_opt.physical))

  // 3. Stale-Stats Guard: inserting an out-of-order row AFTER `ANALYZE` (without re-running `ANALYZE`)
  // MUST automatically disable clustered `is_sorted_asc` assumptions so `O4_Cascades === O0_Baseline`!
  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db4 = @sqlopt.Database::new(level=O4_Cascades)
  let script =
    #|CREATE TABLE log_seq (k INT NOT NULL, v INT NOT NULL);
    #|INSERT INTO log_seq VALUES (10, 1), (20, 2), (30, 3);
    #|ANALYZE;
    #|INSERT INTO log_seq VALUES (5, 99);
  let _ = db0.exec_script(script)
  let _ = db4.exec_script(script)
  let q_stale = "SELECT k, SUM(v) FROM log_seq WHERE k <= 15 GROUP BY k ORDER BY k ASC"
  let r0 = db0.query(q_stale)
  let r4 = db4.query(q_stale)
  assert_eq(r4.rows.length(), 2)
  assert_true(@types.results_equiv(r0, r4, ordered=true))
}

///|
test "QuickCheck 150 randomized SQL queries: O4_Cascades === O0_Baseline" {
  let (cat, stats) = @bench_suite.build_adversarial_fuzz_catalog()
  @quickcheck.check(
    (seed : UInt64) => {
      let q = @bench_suite.gen_fuzz_sql(seed)
      @bench_suite.check_fuzz_query_equiv(cat, stats, q, O4_Cascades)
    },
    count=150U,
    seed=20261222UL,
    counterexample_context=(seed : UInt64) => @bench_suite.gen_fuzz_sql(seed),
  )
}

///|
test "O4_Cascades 12-query TPC-H suite exact equivalence + >=30% work reduction over O3_DPhypCBO" {
  let (cat, stats) = @bench_suite.build_tpch_catalog(scale=2)
  let (_, ref_res) = @bench_suite.evaluate_suite(
    cat,
    stats,
    O0_Baseline,
    repeats=1,
  )
  let (s3, _) = @bench_suite.evaluate_suite(
    cat,
    stats,
    O3_DPhypCBO,
    repeats=1,
    reference=Some(ref_res),
  )
  let (s4, _) = @bench_suite.evaluate_suite(
    cat,
    stats,
    O4_Cascades,
    repeats=1,
    reference=Some(ref_res),
  )
  assert_true(s4.total_work.to_int64() * 10L <= s3.total_work.to_int64() * 7L)
}
