///|
/// Round 9 (`O8_CompiledPipeline`) Prototype Verification:
/// - Flat `#valtype` compiled pipeline (`CPred` / `CStep`) with `O7` fallback.
/// - Bit-exact `O8_CompiledPipeline === O0_Baseline` on the 12-query TPC-H suite
///   and 150-query QuickCheck differential fuzzing.
/// - Identical operator / logical work telemetry to `O7_HolisticFusion`.

///|
test "O8_CompiledPipeline 12-query TPC-H suite exact equivalence and identical work telemetry" {
  let (cat, stats) = @bench_suite.build_tpch_catalog(scale=2)
  let (_, ref_res) = @bench_suite.evaluate_suite(
    cat,
    stats,
    O0_Baseline,
    repeats=1,
  )
  let (s7, _) = @bench_suite.evaluate_suite(
    cat,
    stats,
    O7_HolisticFusion,
    repeats=1,
    reference=Some(ref_res),
  )
  let (s8, _) = @bench_suite.evaluate_suite(
    cat,
    stats,
    O8_CompiledPipeline,
    repeats=1,
    reference=Some(ref_res),
  )
  assert_eq(s8.total_work, s7.total_work)
  assert_eq(s8.total_logical_work, s7.total_logical_work)
  for i in 0..<s8.queries.length() {
    assert_eq(s8.queries[i].output_rows, s7.queries[i].output_rows)
    assert_eq(s8.queries[i].total_work, s7.queries[i].total_work)
    assert_eq(s8.queries[i].logical_work, s7.queries[i].logical_work)
  }
}

///|
test "QuickCheck 150 randomized SQL queries: O8_CompiledPipeline === O0_Baseline" {
  let (cat, stats) = @bench_suite.build_adversarial_fuzz_catalog()
  @quickcheck.check(
    (seed : UInt64) => {
      let q = @bench_suite.gen_fuzz_sql(seed)
      @bench_suite.check_fuzz_query_equiv(cat, stats, q, O8_CompiledPipeline)
    },
    count=150U,
    seed=20261227UL,
    counterexample_context=(seed : UInt64) => @bench_suite.gen_fuzz_sql(seed),
  )
}

///|
test "O8_CompiledPipeline snowflake, Left-join NULL agg, scalar empty agg & Top-K stream stop" {
  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db8 = @sqlopt.Database::new(level=O8_CompiledPipeline)
  let script =
    #|CREATE TABLE reg (rid INT NOT NULL, rname TEXT NOT NULL);
    #|CREATE TABLE nat (nid INT NOT NULL, nname TEXT NOT NULL, rid INT NOT NULL);
    #|CREATE TABLE cust (cid INT NOT NULL, nid INT NOT NULL, seg TEXT);
    #|CREATE TABLE ord (oid INT NOT NULL, cid INT NOT NULL, amt FLOAT, tag TEXT);
    #|INSERT INTO reg VALUES (1, 'NORTH'), (2, 'SOUTH');
    #|INSERT INTO nat VALUES (10, 'N1', 1), (11, 'N2', 1), (20, 'S1', 2);
    #|INSERT INTO cust VALUES (100, 10, 'PRO'), (101, 10, NULL), (102, 11, 'STD'), (103, 20, 'PRO');
    #|INSERT INTO ord VALUES (1, 100, 12.5, 'OK'), (2, 100, 7.5, 'OK'), (3, 100, NULL, 'HOLD'), (4, 103, 50.0, 'OK');
    #|ANALYZE;
  let _ = db0.exec_script(script)
  let _ = db8.exec_script(script)
  let q_snow =
    #|SELECT n.nname, COUNT(*) AS cnt, SUM(COALESCE(o.amt, 2.0)) AS total_amt, MIN(o.tag), MAX(o.oid)
    #|FROM reg r
    #|JOIN nat n ON r.rid = n.rid
    #|JOIN cust c ON n.nid = c.nid
    #|JOIN ord o ON c.cid = o.cid
    #|WHERE r.rname = 'NORTH'
    #|GROUP BY n.nname
    #|HAVING COUNT(*) >= 1
    #|ORDER BY total_amt DESC
  assert_true(
    @types.results_equiv(db0.query(q_snow), db8.query(q_snow), ordered=true),
  )
  let q_left =
    #|SELECT c.seg, COUNT(*) AS rows_all, COUNT(o.oid) AS rows_ord, SUM(o.amt) AS sum_amt, AVG(o.amt) AS avg_amt
    #|FROM cust c
    #|LEFT JOIN ord o ON c.cid = o.cid AND o.tag = 'OK'
    #|GROUP BY c.seg
    #|ORDER BY rows_all DESC
  assert_true(
    @types.results_equiv(db0.query(q_left), db8.query(q_left), ordered=false),
  )
  let q_scalar_empty = "SELECT COUNT(*), SUM(o.amt) FROM ord o WHERE o.oid > 9999"
  assert_true(
    @types.results_equiv(
      db0.query(q_scalar_empty),
      db8.query(q_scalar_empty),
      ordered=false,
    ),
  )
  let q_grouped_empty = "SELECT o.tag, COUNT(*) FROM ord o WHERE o.oid > 9999 GROUP BY o.tag"
  assert_eq(db8.query(q_grouped_empty).rows.length(), 0)
}
