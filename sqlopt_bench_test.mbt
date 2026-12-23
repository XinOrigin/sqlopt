///|
/// Built-in `moon bench` suite measuring end-to-end 12-query TPC-H execution across rounds.

///|
fn run_suite_bench_level(
  b : @bench.T,
  level : @plan.OptLevel,
) -> Unit raise @types.SqlOptError {
  let (cat, stats) = @bench_suite.build_tpch_catalog(scale=1)
  let queries = @bench_suite.canonical_queries()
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
test "bench 12-query TPC-H suite O0_Baseline (scale=1)" (b : @bench.T) {
  run_suite_bench_level(b, O0_Baseline)
}

///|
test "bench 12-query TPC-H suite O1_Rewrite (scale=1)" (b : @bench.T) {
  run_suite_bench_level(b, O1_Rewrite)
}

///|
test "bench 12-query TPC-H suite O2_Physical (scale=1)" (b : @bench.T) {
  run_suite_bench_level(b, O2_Physical)
}

///|
test "bench 12-query TPC-H suite O3_DPhypCBO (scale=1)" (b : @bench.T) {
  run_suite_bench_level(b, O3_DPhypCBO)
}

///|
test "bench 12-query TPC-H suite O4_Cascades (scale=1)" (b : @bench.T) {
  run_suite_bench_level(b, O4_Cascades)
}

///|
test "bench 12-query TPC-H suite O5_Vectorized (scale=1)" (b : @bench.T) {
  run_suite_bench_level(b, O5_Vectorized)
}

///|
test "bench 12-query TPC-H suite O6_LateMat (scale=1)" (b : @bench.T) {
  run_suite_bench_level(b, O6_LateMat)
}

///|
test "bench 12-query TPC-H suite O7_HolisticFusion (scale=1)" (b : @bench.T) {
  run_suite_bench_level(b, O7_HolisticFusion)
}

///|
test "bench 12-query TPC-H suite O8_CompiledPipeline (scale=1)" (b : @bench.T) {
  run_suite_bench_level(b, O8_CompiledPipeline)
}

///|
fn run_planner_bench_level(
  b : @bench.T,
  level : @plan.OptLevel,
) -> Unit raise @types.SqlOptError {
  let (cat, stats) = @bench_suite.build_tpch_catalog(scale=1)
  let queries = @bench_suite.canonical_queries()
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
test "bench 12-query planner O4_Cascades Map-Memo" (b : @bench.T) {
  run_planner_bench_level(b, O4_Cascades)
}

///|
test "bench 12-query planner O5_Vectorized Valtype-Arena" (b : @bench.T) {
  run_planner_bench_level(b, O5_Vectorized)
}

///|
test "bench 12-query planner O7_HolisticFusion OrderLB-FastRewrite" (
  b : @bench.T,
) {
  run_planner_bench_level(b, O7_HolisticFusion)
}

///|
test "bench 12-query planner O8_CompiledPipeline" (b : @bench.T) {
  run_planner_bench_level(b, O8_CompiledPipeline)
}

///|
fn run_suite_bench_scale(
  b : @bench.T,
  level : @plan.OptLevel,
  scale : Int32,
) -> Unit raise @types.SqlOptError {
  let (cat, stats) = @bench_suite.build_tpch_catalog(scale~)
  let queries = @bench_suite.canonical_queries()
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
test "bench 12-query TPC-H suite O6_LateMat (scale=20)" (b : @bench.T) {
  run_suite_bench_scale(b, O6_LateMat, 20)
}

///|
test "bench 12-query TPC-H suite O7_HolisticFusion (scale=20)" (b : @bench.T) {
  run_suite_bench_scale(b, O7_HolisticFusion, 20)
}

///|
test "bench 12-query TPC-H suite O8_CompiledPipeline (scale=20)" (b : @bench.T) {
  run_suite_bench_scale(b, O8_CompiledPipeline, 20)
}

///|
test "bench 12-query TPC-H suite O6_LateMat (scale=50)" (b : @bench.T) {
  run_suite_bench_scale(b, O6_LateMat, 50)
}

///|
test "bench 12-query TPC-H suite O7_HolisticFusion (scale=50)" (b : @bench.T) {
  run_suite_bench_scale(b, O7_HolisticFusion, 50)
}

///|
test "bench 12-query TPC-H suite O8_CompiledPipeline (scale=50)" (b : @bench.T) {
  run_suite_bench_scale(b, O8_CompiledPipeline, 50)
}

///|
fn run_e2e_bench_level(
  b : @bench.T,
  level : @plan.OptLevel,
) -> Unit raise @types.SqlOptError {
  let (cat, stats) = @bench_suite.build_tpch_catalog(scale=1)
  let queries = @bench_suite.canonical_queries()
  b.bench(fn() {
    let mut total_out = 0
    for q in queries {
      let sel = try! @sql.parse_select_sql(q.sql)
      let bound = try! @plan.bind_select(cat, sel)
      let opt = try! @optimizer.optimize_bound(bound, cat, stats, level)
      let r = try! @exec.execute_physical(opt.physical, opt.out_names, cat)
      total_out += r.rows.length()
    }
    b.keep(total_out)
  })
}

///|
test "bench 12-query end-to-end parse+bind+plan+exec O6_LateMat (scale=1)" (
  b : @bench.T,
) {
  run_e2e_bench_level(b, O6_LateMat)
}

///|
test "bench 12-query end-to-end parse+bind+plan+exec O7_HolisticFusion (scale=1)" (
  b : @bench.T,
) {
  run_e2e_bench_level(b, O7_HolisticFusion)
}

///|
test "bench 12-query end-to-end parse+bind+plan+exec O8_CompiledPipeline (scale=1)" (
  b : @bench.T,
) {
  run_e2e_bench_level(b, O8_CompiledPipeline)
}
