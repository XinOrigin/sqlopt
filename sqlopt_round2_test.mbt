///|
/// Round 2 (`O2_Physical`) Deep Audit & Differential Equivalence Suite.

///|
test "O2_Physical Audit-2-Bug-1 regression: cross-type Int/Float HashJoin and composite NULL keys" {
  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db2 = @sqlopt.Database::new(level=O2_Physical)
  let setup =
    #|CREATE TABLE t_int (k1 INT NOT NULL, k2 INT, label TEXT NOT NULL);
    #|CREATE TABLE t_flt (f1 FLOAT NOT NULL, f2 INT, tag TEXT NOT NULL);
    #|INSERT INTO t_int VALUES (5, 10, 'five_ten'), (5, NULL, 'five_null_L'), (0, 1, 'zero_L');
    #|INSERT INTO t_flt VALUES (5.0, 10, 'match_five_ten'), (5.0, NULL, 'five_null_R'), (-0.0, 1, 'neg_zero_R'), (5.5, 10, 'frac');
    #|ANALYZE;
  let _ = db0.exec_script(setup)
  let _ = db2.exec_script(setup)

  // 1. Cross-type `Int(5) = Float(5.0)` and `Int(0) = Float(-0.0)` MUST hash to identical buckets!
  let q_cross = "SELECT i.label, f.tag FROM t_int i JOIN t_flt f ON i.k1 = f.f1 ORDER BY i.label ASC, f.tag ASC"
  let r0_c = db0.query(q_cross)
  let r2_c = db2.query(q_cross)
  assert_eq(r0_c.rows.length(), 5)
  assert_true(@types.results_equiv(r0_c, r2_c, ordered=true))
  assert_true(r2_c.stats.hash_probes > 0)

  // 2. Composite `(5, NULL) = (5, NULL)` MUST NOT match in PHashJoin (only `(5, 10)` and `(0, 1)` match -> 2 rows)!
  let q_comp = "SELECT i.label, f.tag FROM t_int i JOIN t_flt f ON i.k1 = f.f1 AND i.k2 = f.f2 ORDER BY i.label ASC"
  let r0_comp = db0.query(q_comp)
  let r2_comp = db2.query(q_comp)
  assert_eq(r0_comp.rows.length(), 2)
  assert_true(@types.results_equiv(r0_comp, r2_comp, ordered=true))

  // 3. Composite `(5, NULL)` MUST group together in PHashAggregate (`GROUP BY k1, k2`)!
  let _ = db0.exec_script("INSERT INTO t_int VALUES (5, NULL, 'five_null_L2');")
  let _ = db2.exec_script("INSERT INTO t_int VALUES (5, NULL, 'five_null_L2');")
  let q_grp = "SELECT k1, k2, COUNT(*) AS cnt FROM t_int GROUP BY k1, k2 ORDER BY k1 ASC, cnt DESC"
  assert_true(
    @types.results_equiv(db0.query(q_grp), db2.query(q_grp), ordered=true),
  )
}

///|
test "O2_Physical Audit-2-Bug-2 regression: PMergeJoin DESC NULLS FIRST with right-side NULLs" {
  let cat = @types.Catalog::new()
  let tl = cat.create_table("ml", [
    { name: "k", col_type: TInt, nullable: true, },
    { name: "v", col_type: TStr, nullable: false, },
  ])
  let tr = cat.create_table("mr", [
    { name: "k", col_type: TInt, nullable: true, },
    { name: "w", col_type: TStr, nullable: false, },
  ])
  // Sorted DESC (`NULLS FIRST`): NULL comes first on BOTH sides!
  for
    r in [
      [@types.Value::Null, Str("ln")],
      [Int(20), Str("l20")],
      [Int(10), Str("l10")],
    ] {
    tl.insert_row(r)
  }
  for
    r in [
      [@types.Value::Null, Str("rn1")],
      [Null, Str("rn2")],
      [Int(20), Str("r20")],
      [Int(5), Str("r5")],
    ] {
    tr.insert_row(r)
  }
  let zc = @plan.PlanCost::zero()
  let scan_l = @plan.PhysicalPlan::PSeqScan(
    table_name="ml",
    table_alias="ml",
    col_indices=[0, 1],
    pushed_preds=[],
    scan_range=None,
    use_columnar=false,
    cost=zc,
  )
  let scan_r = @plan.PhysicalPlan::PSeqScan(
    table_name="mr",
    table_alias="mr",
    col_indices=[0, 1],
    pushed_preds=[],
    scan_range=None,
    use_columnar=false,
    cost=zc,
  )
  for kind in [@sql.JoinKind::Inner, Left, Semi, Anti] {
    let mj = @plan.PhysicalPlan::PMergeJoin(
      left=scan_l,
      right=scan_r,
      kind~,
      left_keys=[0],
      right_keys=[0],
      key_asc=[false],
      left_arity=2,
      right_arity=2,
      residual=None,
      cost=zc,
    )
    let nl = @plan.PhysicalPlan::PNestedLoopJoin(
      left=scan_l,
      right=scan_r,
      kind~,
      left_arity=2,
      right_arity=2,
      cond=Some(PBinary(op=Eq, PSlot(0), PSlot(2))),
      cost=zc,
    )
    let cols = if kind == Semi || kind == Anti {
      ["k", "v"]
    } else {
      ["lk", "v", "rk", "w"]
    }
    let res_mj = @exec.execute_physical(mj, cols, cat)
    let res_nl = @exec.execute_physical(nl, cols, cat)
    assert_true(@types.results_equiv(res_nl, res_mj, ordered=false))
  }
}

///|
test "O2_Physical 12-query TPC-H suite exact equivalence + >=30% work reduction over O1_Rewrite" {
  let (cat, stats) = @bench_suite.build_tpch_catalog(scale=1)
  let (_, ref_res) = @bench_suite.evaluate_suite(
    cat,
    stats,
    O0_Baseline,
    repeats=1,
  )
  let (s1, _) = @bench_suite.evaluate_suite(
    cat,
    stats,
    O1_Rewrite,
    repeats=1,
    reference=Some(ref_res),
  )
  let (s2, _) = @bench_suite.evaluate_suite(
    cat,
    stats,
    O2_Physical,
    repeats=1,
    reference=Some(ref_res),
  )
  // Mandate: O2_Physical must reduce total work by >= 30% over O1_Rewrite!
  assert_true(s2.total_work.to_int64() * 10L <= s1.total_work.to_int64() * 7L)
}

///|
test "QuickCheck 150 randomized SQL queries: O2_Physical === O0_Baseline" {
  let (cat, stats) = @bench_suite.build_adversarial_fuzz_catalog()
  @quickcheck.check(
    (seed : UInt64) => {
      let q = @bench_suite.gen_fuzz_sql(seed)
      @bench_suite.check_fuzz_query_equiv(cat, stats, q, O2_Physical)
    },
    count=150U,
    seed=20261220UL,
    counterexample_context=(seed : UInt64) => @bench_suite.gen_fuzz_sql(seed),
  )
}
