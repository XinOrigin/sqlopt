///|
/// Round 10 (`R10-7`): quiet-machine `O7_HolisticFusion` vs `O8_CompiledPipeline`
/// interleaved per-query median benchmark.
///
/// Protocol:
/// - `parse_select_sql` + `bind_select` once per query.
/// - Plan latency: `reps` interleaved `optimize_bound` calls per level, per-query
///   median (warmup not counted).
/// - Execution latency: `warmup` discarded executions per level, then `reps`
///   interleaved single-execution samples (`rep % 2 == 0` runs O7 first, odd
///   reps run O8 first) to cancel order / thermal drift; per-query median.
/// - Hard checks on the first measured pair: `results_equiv` (ordered when the
///   query has a top-level `ORDER BY`) and `total_work()` / `logical_work()`
///   equality between O7 and O8. Any mismatch raises `ExecError`.
/// - `reps < 1` is clamped to `1`; `warmup < 0` is clamped to `0`.

///|
#derive(@debug.Debug)
pub(all) struct O8BenchQueryResult {
  query_id : String
  o7_exec_us : Double
  o8_exec_us : Double
  o7_plan_us : Double
  o8_plan_us : Double
  o7_work : Int32
  o8_work : Int32
  o7_logical : Int32
  o8_logical : Int32
  holistic : Bool
  exact_match : Bool
  o7_samples : Array[Double]
  o8_samples : Array[Double]
}

///|
fn o8_bench_finite(v : Double) -> Bool {
  !v.is_nan() && !v.is_inf()
}

///|
fn o8_bench_double_cmp(a : Double, b : Double) -> Int32 {
  if a < b {
    -1
  } else if a > b {
    1
  } else {
    0
  }
}

///|
/// Per-query median in microseconds. Non-finite samples (timer anomalies) are
/// filtered out; an empty (or all-non-finite) sample set returns `0.0`.
/// Odd count takes the middle value; even count averages the two middle values.
pub fn median_us(samples : Array[Double]) -> Double {
  let clean : Array[Double] = []
  for s in samples {
    if o8_bench_finite(s) {
      clean.push(s)
    }
  }
  let n = clean.length()
  if n == 0 {
    return 0.0
  }
  clean.sort_by(o8_bench_double_cmp)
  let mid = n / 2
  if n % 2 == 1 {
    clean[mid]
  } else {
    (clean[mid - 1] + clean[mid]) / 2.0
  }
}

///|
/// Hard O7/O8 equivalence + deterministic work check used by the interleaved
/// benchmark (also directly testable with synthetic results).
pub fn check_o7_o8_equiv(
  query_id : String,
  o7_res : @types.QueryResult,
  o8_res : @types.QueryResult,
  ordered : Bool,
) -> Unit raise @types.SqlOptError {
  if !@types.results_equiv(o7_res, o8_res, ordered~) {
    raise @types.ExecError(
      "O7/O8 result mismatch on " +
      query_id +
      ": expected " +
      o7_res.rows.length().to_string() +
      " rows, got " +
      o8_res.rows.length().to_string(),
    )
  }
  let w7 = o7_res.stats.total_work()
  let w8 = o8_res.stats.total_work()
  let l7 = o7_res.stats.logical_work()
  let l8 = o8_res.stats.logical_work()
  if w7 != w8 || l7 != l8 {
    raise @types.ExecError(
      "O7/O8 work mismatch on " +
      query_id +
      ": work " +
      w7.to_string() +
      " vs " +
      w8.to_string() +
      ", logical " +
      l7.to_string() +
      " vs " +
      l8.to_string(),
    )
  }
}

///|
/// Measure O7 vs O8 with interleaved execution samples and per-query medians.
/// `order_log` (optional) records `"O7"` / `"O8"` in measured execution order
/// for audit / tests; warmup executions are not logged.
pub fn measure_o7_o8_interleaved(
  catalog : @types.Catalog,
  stats : @stats.StatsCatalog,
  queries : Array[BenchmarkQuery],
  reps~ : Int32 = 15,
  warmup~ : Int32 = 2,
  order_log~ : Array[String]? = None,
) -> Array[O8BenchQueryResult] raise @types.SqlOptError {
  let n_reps = if reps < 1 { 1 } else { reps }
  let n_warmup = if warmup < 0 { 0 } else { warmup }
  let results : Array[O8BenchQueryResult] = []
  for q in queries {
    let sel = @sql.parse_select_sql(q.sql)
    let bound = @plan.bind_select(catalog, sel)

    // Plan latency: interleaved per-rep optimize_bound samples.
    let o7_plan_samples : Array[Double] = []
    let o8_plan_samples : Array[Double] = []
    let mut opt7 = @optimizer.optimize_bound(
      bound,
      catalog,
      stats,
      O7_HolisticFusion,
    )
    let mut opt8 = @optimizer.optimize_bound(
      bound,
      catalog,
      stats,
      O8_CompiledPipeline,
    )
    for rep in 0..<n_reps {
      if rep % 2 == 0 {
        let t7 = @bench.monotonic_clock_start()
        opt7 = @optimizer.optimize_bound(
          bound,
          catalog,
          stats,
          O7_HolisticFusion,
        )
        o7_plan_samples.push(@bench.monotonic_clock_end(t7))
        let t8 = @bench.monotonic_clock_start()
        opt8 = @optimizer.optimize_bound(
          bound,
          catalog,
          stats,
          O8_CompiledPipeline,
        )
        o8_plan_samples.push(@bench.monotonic_clock_end(t8))
      } else {
        let t8 = @bench.monotonic_clock_start()
        opt8 = @optimizer.optimize_bound(
          bound,
          catalog,
          stats,
          O8_CompiledPipeline,
        )
        o8_plan_samples.push(@bench.monotonic_clock_end(t8))
        let t7 = @bench.monotonic_clock_start()
        opt7 = @optimizer.optimize_bound(
          bound,
          catalog,
          stats,
          O7_HolisticFusion,
        )
        o7_plan_samples.push(@bench.monotonic_clock_end(t7))
      }
    }

    // Warmup executions (discarded).
    for _ in 0..<n_warmup {
      let _ = @exec.execute_physical(opt7.physical, opt7.out_names, catalog)
      let _ = @exec.execute_physical(opt8.physical, opt8.out_names, catalog)
    }

    // Interleaved measured executions.
    let o7_samples : Array[Double] = []
    let o8_samples : Array[Double] = []
    let mut o7_first : @types.QueryResult? = None
    let mut o8_first : @types.QueryResult? = None
    for rep in 0..<n_reps {
      if rep % 2 == 0 {
        let t7 = @bench.monotonic_clock_start()
        let r7 = @exec.execute_physical(opt7.physical, opt7.out_names, catalog)
        o7_samples.push(@bench.monotonic_clock_end(t7))
        match order_log {
          Some(log) => log.push("O7")
          None => ()
        }
        let t8 = @bench.monotonic_clock_start()
        let r8 = @exec.execute_physical(opt8.physical, opt8.out_names, catalog)
        o8_samples.push(@bench.monotonic_clock_end(t8))
        match order_log {
          Some(log) => log.push("O8")
          None => ()
        }
        if rep == 0 {
          o7_first = Some(r7)
          o8_first = Some(r8)
        }
      } else {
        let t8 = @bench.monotonic_clock_start()
        let r8 = @exec.execute_physical(opt8.physical, opt8.out_names, catalog)
        o8_samples.push(@bench.monotonic_clock_end(t8))
        match order_log {
          Some(log) => log.push("O8")
          None => ()
        }
        let t7 = @bench.monotonic_clock_start()
        let r7 = @exec.execute_physical(opt7.physical, opt7.out_names, catalog)
        o7_samples.push(@bench.monotonic_clock_end(t7))
        match order_log {
          Some(log) => log.push("O7")
          None => ()
        }
        if rep == 0 {
          o7_first = Some(r7)
          o8_first = Some(r8)
        }
      }
    }

    let r7 = match o7_first {
      Some(r) => r
      None =>
        raise @types.ExecError("O7 benchmark produced no samples on " + q.id)
    }
    let r8 = match o8_first {
      Some(r) => r
      None =>
        raise @types.ExecError("O8 benchmark produced no samples on " + q.id)
    }
    check_o7_o8_equiv(q.id, r7, r8, opt7.has_order_by)
    let holistic = compiles_to_holistic_program(catalog, stats, q.sql)
    results.push({
      query_id: q.id,
      o7_exec_us: median_us(o7_samples),
      o8_exec_us: median_us(o8_samples),
      o7_plan_us: median_us(o7_plan_samples),
      o8_plan_us: median_us(o8_plan_samples),
      o7_work: r7.stats.total_work(),
      o8_work: r8.stats.total_work(),
      o7_logical: r7.stats.logical_work(),
      o8_logical: r8.stats.logical_work(),
      holistic,
      exact_match: true,
      o7_samples,
      o8_samples,
    })
  }
  results
}
