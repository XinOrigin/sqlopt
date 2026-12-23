///|
/// Round 1 (`O1_Rewrite`) Deep Audit & Differential Equivalence Suite.

///|
test "O1_Rewrite Audit-1-Bug-1 regression: scalar HAVING 1=0 vs HAVING 1=1" {
  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db1 = @sqlopt.Database::new(level=O1_Rewrite)
  let setup =
    #|CREATE TABLE items (id INT NOT NULL, price FLOAT);
    #|INSERT INTO items VALUES (1, 10.0), (2, NULL), (3, 30.0);
    #|ANALYZE;
  let _ = db0.exec_script(setup)
  let _ = db1.exec_script(setup)

  // Ungrouped scalar aggregation with constant-false HAVING MUST return 0 rows!
  let q_false = "SELECT COUNT(*), SUM(price) FROM items HAVING 1 = 0"
  let r0_f = db0.query(q_false)
  let r1_f = db1.query(q_false)
  assert_eq(r0_f.rows.length(), 0)
  assert_eq(r1_f.rows.length(), 0)

  // Ungrouped scalar aggregation on empty WHERE with HAVING 1=1 MUST return 1 row `[0, NULL]`!
  let q_true = "SELECT COUNT(*), SUM(price) FROM items WHERE id > 999 HAVING 1 = 1"
  let r0_t = db0.query(q_true)
  let r1_t = db1.query(q_true)
  assert_eq(r0_t.rows.length(), 1)
  assert_true(@types.results_equiv(r0_t, r1_t, ordered=false))
}

///|
test "O1_Rewrite symbolic NULL-rejection vs NULL-preserving LEFT JOIN traps" {
  let (cat, stats) = @bench_suite.build_adversarial_fuzz_catalog()
  let traps = [
    // 1. Strict comparison on right-side column rejects NULL -> safely converts LEFT JOIN to INNER JOIN
    "SELECT d.d_id, e.e_sal FROM t_dept d LEFT JOIN t_emp e ON d.d_id = e.e_dept WHERE e.e_sal > 95 ORDER BY d.d_id ASC, e.e_sal ASC",
    // 2. IS NULL on right-side column is NOT null-rejecting -> MUST preserve LEFT JOIN!
     "SELECT d.d_id FROM t_dept d LEFT JOIN t_emp e ON d.d_id = e.e_dept WHERE e.e_id IS NULL ORDER BY d.d_id ASC",
    // 3. COALESCE(right_col, 999) > 100 is NOT null-rejecting -> MUST preserve LEFT JOIN!
     "SELECT d.d_id, COALESCE(e.e_sal, 999) AS s FROM t_dept d LEFT JOIN t_emp e ON d.d_id = e.e_dept WHERE COALESCE(e.e_sal, 999) > 500 ORDER BY d.d_id ASC",
    // 4. Disjunction `(d.d_id = 4 OR e.e_sal > 100)` is NOT null-rejecting -> MUST preserve LEFT JOIN!
     "SELECT d.d_id, COUNT(e.e_id) FROM t_dept d LEFT JOIN t_emp e ON d.d_id = e.e_dept WHERE d.d_id = 4 OR e.e_sal > 100 GROUP BY d.d_id ORDER BY d.d_id ASC",
    // 5. COALESCE(e.e_dept, e.e_mgr) > 0 where BOTH args come from right side IS null-rejecting!
     "SELECT d.d_id, e.e_id FROM t_dept d LEFT JOIN t_emp e ON d.d_id = e.e_dept WHERE COALESCE(e.e_dept, e.e_mgr) > 0 ORDER BY d.d_id ASC, e.e_id ASC",
    // 6. SubqueryTable with inner LIMIT must NEVER absorb outer WHERE predicates below LIMIT!
     "SELECT sub.e_id FROM (SELECT e_id, e_sal FROM t_emp ORDER BY e_id ASC LIMIT 3) sub WHERE sub.e_sal >= 100 ORDER BY sub.e_id ASC",
    // 7. 0-column scan pruning (`COUNT(*)` and `EXISTS (SELECT 1 ...)` touching zero payload columns)
     "SELECT COUNT(*) FROM t_dept d WHERE EXISTS (SELECT 1 FROM t_proj p)",
    // 8. Doubly-nested correlated EXISTS referencing grandparent table `d`!
     "SELECT d.d_id FROM t_dept d WHERE EXISTS (SELECT 1 FROM t_proj p WHERE p.p_dept = d.d_id AND EXISTS (SELECT 1 FROM t_emp e WHERE e.e_id = p.p_lead AND e.e_dept = d.d_id)) ORDER BY d.d_id ASC",
    // 9. 3-table transitive equality propagation (`d.d_id = p.p_dept AND p.p_dept = e.e_dept AND d.d_id = 1`)
     "SELECT e.e_id FROM t_dept d, t_proj p, t_emp e WHERE d.d_id = p.p_dept AND p.p_dept = e.e_dept AND d.d_id = 1 ORDER BY e.e_id ASC",
  ]
  for q in traps {
    assert_true(@bench_suite.check_fuzz_query_equiv(cat, stats, q, O1_Rewrite))
  }
}

///|
test "O1_Rewrite 12-query TPC-H suite exact equivalence + >=30% work reduction over O0_Baseline" {
  let (cat, stats) = @bench_suite.build_tpch_catalog(scale=1)
  let (s0, ref_res) = @bench_suite.evaluate_suite(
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
  // Verify correlated subquery evaluations dropped to 0 on Q03, Q04, Q05!
  assert_eq(s1.queries[2].subquery_evals, 0)
  assert_eq(s1.queries[3].subquery_evals, 0)
  assert_eq(s1.queries[4].subquery_evals, 0)
  // Mandate: O1_Rewrite must reduce total work by >= 30% (i.e. s1.total_work * 10 <= s0.total_work * 7)
  assert_true(s1.total_work.to_int64() * 10L <= s0.total_work.to_int64() * 7L)
}

///|
test "QuickCheck 150 randomized SQL queries: O1_Rewrite === O0_Baseline" {
  let (cat, stats) = @bench_suite.build_adversarial_fuzz_catalog()
  @quickcheck.check(
    (seed : UInt64) => {
      let q = @bench_suite.gen_fuzz_sql(seed)
      @bench_suite.check_fuzz_query_equiv(cat, stats, q, O1_Rewrite)
    },
    count=150U,
    seed=20261219UL,
    counterexample_context=(seed : UInt64) => @bench_suite.gen_fuzz_sql(seed),
  )
}
