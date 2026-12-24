///|
/// Round 10 (`R10-7` / `R10-W3-05`): quiet-machine O7/O8 interleaved benchmark
/// helpers — per-query median, interleaved sample counts/order, O7/O8 result
/// and deterministic work checks, fallback query coverage, and boundary params.

///|
fn o8_bench_tiny_query() -> @bench_suite.BenchmarkQuery {
  {
    id: "T01",
    title: "tiny scan",
    category: "test",
    sql: "SELECT p_partkey FROM part WHERE p_partkey <= 5",
  }
}

///|
fn o8_bench_fake_result(
  rows : Array[Array[@types.Value]],
  work : Int32,
  logical : Int32,
) -> @types.QueryResult {
  let stats = @types.ExecStats::new()
  stats.rows_scanned = work
  stats.logical_rows_scanned = logical
  { columns: ["x"], rows, stats, }
}

///|
test "o8 bench median_us edge cases" {
  assert_eq(@bench_suite.median_us([]), 0.0)
  assert_eq(@bench_suite.median_us([7.5]), 7.5)
  assert_eq(@bench_suite.median_us([3.0, 1.0, 2.0]), 2.0)
  assert_eq(@bench_suite.median_us([4.0, 1.0, 3.0, 2.0]), 2.5)
  assert_eq(@bench_suite.median_us([5.0, 1.0, 4.0, 2.0, 3.0]), 3.0)
  let nan = 0.0 / 0.0
  let inf = 1.0 / 0.0
  assert_eq(@bench_suite.median_us([nan, 2.0, inf, 4.0]), 3.0)
  assert_eq(@bench_suite.median_us([nan, inf]), 0.0)
}

///|
test "o8 bench interleaved sample counts and order" {
  let (cat, stats) = @bench_suite.build_tpch_catalog(scale=1)
  let log : Array[String] = []
  let results = @bench_suite.measure_o7_o8_interleaved(
    cat,
    stats,
    [o8_bench_tiny_query()],
    reps=5,
    warmup=1,
    order_log=Some(log),
  )
  assert_eq(results.length(), 1)
  let r = results[0]
  assert_eq(r.o7_samples.length(), 5)
  assert_eq(r.o8_samples.length(), 5)
  assert_eq(log.length(), 10)
  assert_eq(log[0], "O7")
  assert_eq(log[1], "O8")
  assert_eq(log[2], "O8")
  assert_eq(log[3], "O7")
  assert_eq(log[4], "O7")
  assert_eq(log[5], "O8")
  assert_true(r.exact_match)
  assert_eq(r.o7_work, r.o8_work)
  assert_eq(r.o7_logical, r.o8_logical)
}

///|
test "o8 bench check_o7_o8_equiv accepts equal and rejects mismatches" {
  let a = o8_bench_fake_result([[Int(1)], [Int(2)]], 10, 20)
  let b = o8_bench_fake_result([[Int(2)], [Int(1)]], 10, 20)
  @bench_suite.check_o7_o8_equiv("T01", a, b, false)
  @bench_suite.check_o7_o8_equiv("T01", a, a, true)
  let c = o8_bench_fake_result([[Int(1)], [Int(3)]], 10, 20)
  let msg1 = try {
    @bench_suite.check_o7_o8_equiv("T01", a, c, false)
    ""
  } catch {
    e => e.message()
  }
  assert_true(msg1.contains("result mismatch"))
  let d = o8_bench_fake_result([[Int(1)], [Int(2)]], 11, 20)
  let msg2 = try {
    @bench_suite.check_o7_o8_equiv("T01", a, d, false)
    ""
  } catch {
    e => e.message()
  }
  assert_true(msg2.contains("work mismatch"))
  let e = o8_bench_fake_result([[Int(1)], [Int(2)]], 10, 21)
  let msg3 = try {
    @bench_suite.check_o7_o8_equiv("T01", a, e, false)
    ""
  } catch {
    e => e.message()
  }
  assert_true(msg3.contains("work mismatch"))
}

///|
test "o8 bench fallback query still measured and marked" {
  let (cat, stats) = @bench_suite.build_tpch_catalog(scale=1)
  let results = @bench_suite.measure_o7_o8_interleaved(
    cat,
    stats,
    [o8_bench_tiny_query()],
    reps=3,
    warmup=0,
  )
  assert_eq(results.length(), 1)
  let r = results[0]
  assert_false(r.holistic)
  assert_true(r.exact_match)
  assert_eq(r.o7_work, r.o8_work)
  assert_eq(r.o7_logical, r.o8_logical)
  assert_eq(r.o7_samples.length(), 3)
  assert_eq(r.o8_samples.length(), 3)
}

///|
test "o8 bench holistic query measured with equal work" {
  let (cat, stats) = @bench_suite.build_tpch_catalog(scale=1)
  let queries = @bench_suite.generic_queries()
  let results = @bench_suite.measure_o7_o8_interleaved(
    cat,
    stats,
    [queries[1]],
    reps=1,
    warmup=0,
  )
  assert_eq(results.length(), 1)
  let r = results[0]
  assert_true(r.holistic)
  assert_true(r.exact_match)
  assert_eq(r.o7_work, r.o8_work)
  assert_eq(r.o7_logical, r.o8_logical)
}

///|
test "o8 bench boundary params" {
  let (cat, stats) = @bench_suite.build_tpch_catalog(scale=1)
  let q = o8_bench_tiny_query()
  let r0 = @bench_suite.measure_o7_o8_interleaved(
    cat,
    stats,
    [q],
    reps=0,
    warmup=0,
  )
  assert_eq(r0[0].o7_samples.length(), 1)
  assert_eq(r0[0].o8_samples.length(), 1)
  let r1 = @bench_suite.measure_o7_o8_interleaved(
    cat,
    stats,
    [q],
    reps=1,
    warmup=-2,
  )
  assert_eq(r1[0].o7_samples.length(), 1)
  let empty : Array[@bench_suite.BenchmarkQuery] = []
  let r2 = @bench_suite.measure_o7_o8_interleaved(
    cat,
    stats,
    empty,
    reps=3,
    warmup=1,
  )
  assert_eq(r2.length(), 0)
}
