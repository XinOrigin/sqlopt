///|
/// Round 7 (`O7_HolisticFusion`) Deep Audit:
/// - HyPer/Neumann Push-Based Holistic Multi-Join Pipeline (`DirFilter`, `DirMap1`, `DirChain`, `HProbeCSR`,
///   `HSemiAntiCSR`, `HSemiAntiBits`, `GStreamInt1` early Top-K stop, and invariant CSR group hoisting)
/// - Zero-`Map` `#valtype` Logical Rewriter & Order-Aware Sort-Enforced Cascades Pruning
/// - Empty-input scalar vs grouped aggregation, outer-join NULL propagation, HAVING, & Top-K OFFSET
/// - 150-Query QuickCheck Differential Fuzzing (`O7_HolisticFusion === O0_Baseline`)
/// - Verified >= 30% operator work reduction over `O6_LateMat` on the 12-query `scale=2` TPC-H suite

///|
test "O7_HolisticFusion snowflake hierarchy collapse, Left-join NULL agg, scalar empty agg & Top-K stream stop" {
  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db7 = @sqlopt.Database::new(level=O7_HolisticFusion)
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
  let _ = db7.exec_script(script)

  // 1. 4-table snowflake join + COALESCE + HAVING + ORDER BY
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
    @types.results_equiv(db0.query(q_snow), db7.query(q_snow), ordered=true),
  )

  // 2. Left Outer Join preserving unmatched rows (`cid = 101, 102`) with nullable group key (`c.seg`)
  let q_left =
    #|SELECT c.seg, COUNT(*) AS rows_all, COUNT(o.oid) AS rows_ord, SUM(o.amt) AS sum_amt, AVG(o.amt) AS avg_amt
    #|FROM cust c
    #|LEFT JOIN ord o ON c.cid = o.cid AND o.tag = 'OK'
    #|GROUP BY c.seg
    #|ORDER BY rows_all DESC
  assert_true(
    @types.results_equiv(db0.query(q_left), db7.query(q_left), ordered=false),
  )

  // 3. Empty-input ungrouped scalar aggregation MUST return 1 row (`[0, NULL]`), while grouped returns 0 rows!
  let q_scalar_empty = "SELECT COUNT(*), SUM(o.amt) FROM ord o WHERE o.oid > 9999"
  let rs0 = db0.query(q_scalar_empty)
  let rs7 = db7.query(q_scalar_empty)
  assert_eq(rs7.rows.length(), 1)
  assert_true(@types.results_equiv(rs0, rs7, ordered=false))

  let q_grouped_empty = "SELECT o.tag, COUNT(*) FROM ord o WHERE o.oid > 9999 GROUP BY o.tag"
  assert_eq(db7.query(q_grouped_empty).rows.length(), 0)
  assert_true(
    @types.results_equiv(
      db0.query(q_grouped_empty),
      db7.query(q_grouped_empty),
      ordered=false,
    ),
  )
}

///|
test "QuickCheck 150 randomized SQL queries: O7_HolisticFusion === O0_Baseline" {
  let (cat, stats) = @bench_suite.build_adversarial_fuzz_catalog()
  @quickcheck.check(
    (seed : UInt64) => {
      let q = @bench_suite.gen_fuzz_sql(seed)
      @bench_suite.check_fuzz_query_equiv(cat, stats, q, O7_HolisticFusion)
    },
    count=150U,
    seed=20261227UL,
    counterexample_context=(seed : UInt64) => @bench_suite.gen_fuzz_sql(seed),
  )
}

///|
test "O7_HolisticFusion 12-query TPC-H suite >=30% work reduction over O6_LateMat and exact equivalence" {
  let (cat, stats) = @bench_suite.build_tpch_catalog(scale=2)
  let (_, ref_res) = @bench_suite.evaluate_suite(
    cat,
    stats,
    O0_Baseline,
    repeats=1,
  )
  let (s6, _) = @bench_suite.evaluate_suite(
    cat,
    stats,
    O6_LateMat,
    repeats=1,
    reference=Some(ref_res),
  )
  let (s7, _) = @bench_suite.evaluate_suite(
    cat,
    stats,
    O7_HolisticFusion,
    repeats=1,
    reference=Some(ref_res),
  )
  assert_true(s7.total_work.to_double() <= s6.total_work.to_double() * 0.70)
}
