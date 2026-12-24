///|
/// Generalized anti-overfit workload (`G01`–`G30`) built on `build_tpch_catalog`.
///
/// Round 9 gate:
/// 1. `O7_HolisticFusion === O0_Baseline` bit-exact on every generalized query.
/// 2. Track `O7` exec / planner wall-clock (`moon bench`) and operator work
///    (`evaluate_generic_suite`) so Round 9 optimizations must improve (or at
///    least not regress) shapes outside the canonical 12-query TPC-H suite.

///|
test "generic 30-query suite: O7_HolisticFusion === O0_Baseline (scale=1)" {
  let (cat, stats) = @bench_suite.build_tpch_catalog(scale=1)
  let (s0, ref_res) = @bench_suite.evaluate_generic_suite(
    cat,
    stats,
    O0_Baseline,
    repeats=1,
  )
  let (s7, _) = @bench_suite.evaluate_generic_suite(
    cat,
    stats,
    O7_HolisticFusion,
    repeats=1,
    reference=Some(ref_res),
  )
  assert_eq(s0.queries.length(), 30)
  assert_eq(s7.queries.length(), 30)
  assert_true(s7.total_work <= s0.total_work)
  assert_true(s7.total_logical_work <= s0.total_logical_work)
}

///|
test "generic 30-query suite: O8_CompiledPipeline === O0_Baseline (scale=1)" {
  let (cat, stats) = @bench_suite.build_tpch_catalog(scale=1)
  let (_, ref_res) = @bench_suite.evaluate_generic_suite(
    cat,
    stats,
    O0_Baseline,
    repeats=1,
  )
  let (s7, _) = @bench_suite.evaluate_generic_suite(
    cat,
    stats,
    O7_HolisticFusion,
    repeats=1,
    reference=Some(ref_res),
  )
  let (s8, _) = @bench_suite.evaluate_generic_suite(
    cat,
    stats,
    O8_CompiledPipeline,
    repeats=1,
    reference=Some(ref_res),
  )
  assert_eq(s8.queries.length(), 30)
  assert_eq(s8.total_work, s7.total_work)
  assert_eq(s8.total_logical_work, s7.total_logical_work)
  for i in 0..<s8.queries.length() {
    assert_eq(s8.queries[i].query_id, s7.queries[i].query_id)
    assert_eq(s8.queries[i].output_rows, s7.queries[i].output_rows)
    assert_eq(s8.queries[i].total_work, s7.queries[i].total_work)
    assert_eq(s8.queries[i].logical_work, s7.queries[i].logical_work)
  }
}

///|
fn run_generic_suite_bench_scale(
  b : @bench.T,
  level : @plan.OptLevel,
  scale : Int32,
) -> Unit raise @types.SqlOptError {
  let (cat, stats) = @bench_suite.build_tpch_catalog(scale~)
  let queries = @bench_suite.generic_queries()
  let plans : Array[(@plan.PhysicalPlan, Array[String])] = []
  for q in queries {
    let sel = @sql.parse_select_sql(q.sql)
    let bound = @plan.bind_select(cat, sel)
    let opt = @optimizer.optimize_bound(bound, cat, stats, level)
    plans.push((opt.physical, opt.out_names))
  }
  b.bench(fn() {
    let mut total_out = 0
    for p in plans {
      let r = try! @exec.execute_physical(p.0, p.1, cat)
      total_out += r.rows.length()
    }
    b.keep(total_out)
  })
}

///|
test "bench generic 30-query suite O7_HolisticFusion (scale=20)" (b : @bench.T) {
  run_generic_suite_bench_scale(b, O7_HolisticFusion, 20)
}

///|
test "bench generic 30-query suite O7_HolisticFusion (scale=50)" (b : @bench.T) {
  run_generic_suite_bench_scale(b, O7_HolisticFusion, 50)
}

///|
fn run_generic_planner_bench_scale(
  b : @bench.T,
  level : @plan.OptLevel,
  scale : Int32,
) -> Unit raise @types.SqlOptError {
  let (cat, stats) = @bench_suite.build_tpch_catalog(scale~)
  let queries = @bench_suite.generic_queries()
  let bounds : Array[@plan.BoundQuery] = []
  for q in queries {
    let sel = @sql.parse_select_sql(q.sql)
    bounds.push(@plan.bind_select(cat, sel))
  }
  b.bench(fn() {
    let mut total_groups = 0
    for bq in bounds {
      let opt = try! @optimizer.optimize_bound(bq, cat, stats, level)
      total_groups += opt.memo_groups + opt.out_names.length()
    }
    b.keep(total_groups)
  })
}

///|
test "bench generic 30-query planner O7_HolisticFusion (scale=50)" (
  b : @bench.T,
) {
  run_generic_planner_bench_scale(b, O7_HolisticFusion, 50)
}
