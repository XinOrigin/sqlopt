///|
/// Round 5 (`O5_Vectorized`) Deep Audit:
/// - `#valtype` Flat-Array Memo Arena & Carry-Rippling `DPhyp` Equivalence (`O5 === O4` structure, including 3-way hyperedges)
/// - 64-bit SWAR Columnar Execution, Dictionary String Encoding, `COALESCE`/`CASE WHEN`/`HAVING`, & `insert_row` Invalidation Safety
/// - Runtime Cross-Check of `moon prove` Verified Invariants (`@verified`)
/// - 150-Query QuickCheck Differential Fuzzing (`O5_Vectorized === O0_Baseline`)
/// - >= 30% TPC-H Work Reduction Gate over `O4_Cascades`

///|
test "O5_Vectorized Valtype-Arena Memo equivalence on 5-, 6-, 7-way TPC-H & 3-way hyperedge" {
  let (cat, stats) = @bench_suite.build_tpch_catalog(scale=2)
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
    let opt4 = @optimizer.optimize_bound(bound, cat, stats, O4_Cascades)
    let opt5 = @optimizer.optimize_bound(bound, cat, stats, O5_Vectorized)
    assert_eq(opt5.memo_groups, opt4.memo_groups)
    assert_eq(opt5.memo_exprs, opt4.memo_exprs)
    assert_true(@exec.plan_uses_columnar(opt5.physical))
    assert_true(!@exec.plan_uses_columnar(opt4.physical))
    assert_true(
      @bench_suite.check_fuzz_query_equiv(cat, stats, q_sql, O5_Vectorized),
    )
  }

  // Verify 3-way hyperedge (`a.x + b.y = c.z`) also works cleanly in O5_Vectorized!
  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db5 = @sqlopt.Database::new(level=O5_Vectorized)
  let h_setup =
    #|CREATE TABLE ha (x INT NOT NULL);
    #|CREATE TABLE hb (y INT NOT NULL);
    #|CREATE TABLE hc (z INT NOT NULL);
    #|INSERT INTO ha VALUES (1), (2), (3);
    #|INSERT INTO hb VALUES (10), (20);
    #|INSERT INTO hc VALUES (12), (23), (99);
    #|ANALYZE;
  let _ = db0.exec_script(h_setup)
  let _ = db5.exec_script(h_setup)
  let h_sql = "SELECT ha.x, hb.y, hc.z FROM ha JOIN hb ON 1 = 1 JOIN hc ON ha.x + hb.y = hc.z ORDER BY hc.z ASC"
  assert_true(
    @types.results_equiv(db0.query(h_sql), db5.query(h_sql), ordered=true),
  )
}

///|
test "O5_Vectorized SWAR bitmaps, dictionary <> UNSEEN with NULLs, empty joins, & insert invalidation" {
  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db5 = @sqlopt.Database::new(level=O5_Vectorized)
  let setup =
    #|CREATE TABLE items (id INT NOT NULL, tag TEXT, qty INT, price FLOAT);
    #|CREATE TABLE sales (sid INT NOT NULL, item_id INT, note TEXT);
  let _ = db0.exec_script(setup)
  let _ = db5.exec_script(setup)

  // Insert > 64 rows (75 rows spanning 2 SWAR 64-bit bitmap words!) with NULLs
  let sb = StringBuilder()
  sb.write_string("INSERT INTO items VALUES ")
  for i in 1..<=75 {
    if i > 1 {
      sb.write_string(", ")
    }
    let tag_s = if i % 5 == 0 {
      "NULL"
    } else if i % 2 == 0 {
      "'HOT'"
    } else {
      "'COLD'"
    }
    let qty_s = if i % 7 == 0 { "NULL" } else { (i * 2).to_string() }
    let pr_s = if i % 11 == 0 { "NULL" } else { (i * 10).to_string() + ".5" }
    sb.write_string(
      "(" + i.to_string() + ", " + tag_s + ", " + qty_s + ", " + pr_s + ")",
    )
  }
  sb.write_string(";\nANALYZE;")
  let _ = db0.exec_script(sb.to_string())
  let _ = db5.exec_script(sb.to_string())

  // 1. Dictionary `tag <> 'UNSEEN_LITERAL'` MUST exclude NULL rows (ANSI 3VL)!
  let q_dict_ne = "SELECT COUNT(*), SUM(COALESCE(qty, 0)), SUM(COALESCE(price, 0.0)) FROM items WHERE tag <> 'NEVER_SEEN'"
  assert_true(
    @types.results_equiv(
      db0.query(q_dict_ne),
      db5.query(q_dict_ne),
      ordered=true,
    ),
  )

  // 2. Empty right table in LEFT JOIN + CASE WHEN + HAVING filter
  let q_empty_lj =
    #|SELECT i.tag, COUNT(s.sid) AS scnt, SUM(CASE WHEN 'HOT' = i.tag THEN 1 ELSE 0 END) AS hcnt
    #|FROM items i
    #|LEFT JOIN sales s ON i.id = s.item_id
    #|GROUP BY i.tag
    #|HAVING COUNT(*) >= 5
    #|ORDER BY i.tag ASC
  assert_true(
    @types.results_equiv(
      db0.query(q_empty_lj),
      db5.query(q_empty_lj),
      ordered=true,
    ),
  )

  // 3. Columnar store cache invalidation on `INSERT INTO` after `ANALYZE`!
  let post_ins = "INSERT INTO sales VALUES (1, 2, 'ok'), (2, 74, NULL), (3, NULL, 'orphan');"
  let _ = db0.exec_script(post_ins)
  let _ = db5.exec_script(post_ins)
  assert_true(
    @types.results_equiv(
      db0.query(q_empty_lj),
      db5.query(q_empty_lj),
      ordered=true,
    ),
  )
}

///|
test "Formal verification theorems (@verified) runtime cross-check" {
  assert_eq(@verified.clamp_selectivity_bp(-50), 0)
  assert_eq(@verified.clamp_selectivity_bp(2500), 2500)
  assert_eq(@verified.clamp_selectivity_bp(99999), 10000)
  assert_eq(@verified.and_selectivity_bp(5000, 4000), 2000)
  assert_eq(@verified.or_selectivity_bp(5000, 4000), 7000)
  assert_eq(@verified.containment_join_card(100, 20, 25), 80)
  assert_eq(@verified.semi_join_card_bound(100, 50, 10), 100)
  assert_true(@verified.cascades_prune_is_sound(10, 20, 5, 35))
  assert_true(@verified.order_sort_prune_is_sound(20, 15, 35))
  assert_eq(@verified.swar_valid_word_count(0), 0)
  assert_eq(@verified.swar_valid_word_count(64), 1)
  assert_eq(@verified.swar_valid_word_count(65), 2)
  let sorted : FixedArray[Int32] = [10, 20, 20, 35, 50]
  assert_eq(@verified.lower_bound_verified(sorted, 0, 5, 20), 1)
  assert_eq(@verified.lower_bound_verified(sorted, 0, 5, 21), 3)
  assert_eq(@verified.lower_bound_verified(sorted, 0, 5, 99), 5)
  assert_eq(@verified.upper_bound_verified(sorted, 0, 5, 20), 3)
  assert_eq(@verified.upper_bound_verified(sorted, 0, 5, 50), 5)
  assert_eq(@verified.upper_bound_verified(sorted, 0, 5, 5), 0)
  // zonemap_int_classify: 0=Eq, 1=Ne, 2=Lt, 3=Le, 4=Gt, 5=Ge
  assert_eq(@verified.zonemap_int_classify(0, 10, 20, 5), -1)
  assert_eq(@verified.zonemap_int_classify(0, 15, 15, 15), 1)
  assert_eq(@verified.zonemap_int_classify(1, 15, 15, 15), -1)
  assert_eq(@verified.zonemap_int_classify(1, 10, 20, 25), 1)
  assert_eq(@verified.zonemap_int_classify(4, 10, 20, 20), -1)
  assert_eq(@verified.zonemap_int_classify(5, 10, 20, 10), 1)
  // 6-state NullAbs: 0=Null, 1=True, 2=False, 3=Unknown, 4=NeverTrue, 5=MayVary
  assert_eq(@verified.null_abs_and(3, 5), 4)
  assert_eq(@verified.null_abs_not(4), 5)
  assert_true(@verified.null_abs_is_falsy(4))
  assert_true(!@verified.null_abs_is_falsy(5))
}

///|
test "QuickCheck 150 randomized SQL queries: O5_Vectorized === O0_Baseline" {
  let (cat, stats) = @bench_suite.build_adversarial_fuzz_catalog()
  @quickcheck.check(
    (seed : UInt64) => {
      let q = @bench_suite.gen_fuzz_sql(seed)
      @bench_suite.check_fuzz_query_equiv(cat, stats, q, O5_Vectorized)
    },
    count=150U,
    seed=20261225UL,
    counterexample_context=(seed : UInt64) => @bench_suite.gen_fuzz_sql(seed),
  )
}

///|
test "O5_Vectorized 12-query TPC-H suite exact equivalence + >=30% work reduction over O4_Cascades" {
  let (cat, stats) = @bench_suite.build_tpch_catalog(scale=2)
  let (_, ref_res) = @bench_suite.evaluate_suite(
    cat,
    stats,
    O0_Baseline,
    repeats=1,
  )
  let (s4, _) = @bench_suite.evaluate_suite(
    cat,
    stats,
    O4_Cascades,
    repeats=1,
    reference=Some(ref_res),
  )
  let (s5, _) = @bench_suite.evaluate_suite(
    cat,
    stats,
    O5_Vectorized,
    repeats=1,
    reference=Some(ref_res),
  )
  assert_true(s5.total_work.to_int64() * 10L <= s4.total_work.to_int64() * 7L)
}
