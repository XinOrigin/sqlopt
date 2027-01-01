///|
/// Round 10 (`R10-W2-07`): linear `UNION ALL` merging, left-associative set-op
/// chains, single-execution `EXPLAIN ANALYZE`, and defensive negative `OFFSET`.
/// Every query is checked for `O0 === ... === O8` equivalence.

///|
fn r10_so_as_int(v : @types.Value) -> Int32 {
  match v {
    Int(i) => i
    _ => abort("Expected Int value")
  }
}

///|
fn r10_so_plan_text(res : @types.QueryResult) -> String {
  match res.rows[0][0] {
    Str(text) => text
    _ => abort("Expected plan text")
  }
}

///|
fn r10_so_count_occurrences(text : String, needle : String) -> Int32 {
  let mut count = 0
  for _part in text.split(needle) {
    count += 1
  }
  count - 1
}

///|
fn r10_so_assert_stats_equal(
  a : @types.ExecStats,
  b : @types.ExecStats,
) -> Unit raise {
  assert_eq(a.output_rows, b.output_rows)
  assert_eq(a.rows_scanned, b.rows_scanned)
  assert_eq(a.tuples_evaluated, b.tuples_evaluated)
  assert_eq(a.predicate_evals, b.predicate_evals)
  assert_eq(a.join_comparisons, b.join_comparisons)
  assert_eq(a.hash_builds, b.hash_builds)
  assert_eq(a.hash_probes, b.hash_probes)
  assert_eq(a.sort_comparisons, b.sort_comparisons)
  assert_eq(a.subquery_evals, b.subquery_evals)
  assert_eq(a.logical_rows_scanned, b.logical_rows_scanned)
  assert_eq(a.logical_join_cmps, b.logical_join_cmps)
  assert_eq(a.logical_hash_builds, b.logical_hash_builds)
  assert_eq(a.logical_hash_probes, b.logical_hash_probes)
  assert_eq(a.logical_sort_cmps, b.logical_sort_cmps)
  assert_eq(a.total_work(), b.total_work())
  assert_eq(a.logical_work(), b.logical_work())
}

///|
fn r10_so_setup_db(
  level~ : @plan.OptLevel = O7_HolisticFusion,
) -> @sqlopt.Database raise {
  let db = @sqlopt.Database::new(level~)
  let setup =
    #|CREATE TABLE s1 (id INT, grp TEXT);
    #|CREATE TABLE s2 (id INT, grp TEXT);
    #|CREATE TABLE s3 (id INT, grp TEXT);
    #|INSERT INTO s1 VALUES (1, 'A'), (2, 'B'), (2, 'B'), (3, NULL), (NULL, 'N');
    #|INSERT INTO s2 VALUES (2, 'B'), (3, NULL), (4, 'C'), (NULL, 'N'), (NULL, 'N');
    #|INSERT INTO s3 VALUES (1, 'A'), (4, 'C'), (5, 'E'), (NULL, 'N');
    #|ANALYZE;
  let _ = db.exec_script(setup)
  db
}

///|
fn r10_so_assert_all_levels(
  db : @sqlopt.Database,
  sql_text : String,
  ordered~ : Bool,
) -> @types.QueryResult raise {
  let r0 = db.query_with_level(sql_text, O0_Baseline)
  for
    lv in [
      @plan.OptLevel::O0_Baseline,
      O1_Rewrite,
      O2_Physical,
      O3_DPhypCBO,
      O4_Cascades,
      O5_Vectorized,
      O6_LateMat,
      O7_HolisticFusion,
      O8_CompiledPipeline,
    ] {
    let r = db.query_with_level(sql_text, lv)
    assert_true(@types.results_equiv(r0, r, ordered~))
  }
  r0
}

///|
fn r10_so_union_all_query(branches : Int32) -> String {
  let sb = StringBuilder()
  for b in 0..<branches {
    if b > 0 {
      sb.write_string(" UNION ALL ")
    }
    sb.write_string("SELECT x FROM u")
  }
  sb.to_string()
}

///|
test "Round 10 W2-07: UNION ALL multi-branch chain merges linearly and preserves order" {
  let db = @sqlopt.Database::new(level=O7_HolisticFusion)
  let vals = StringBuilder()
  for i in 0..<100 {
    if i > 0 {
      vals.write_string(", ")
    }
    vals.write_string("(" + i.to_string() + ")")
  }
  let setup = "CREATE TABLE u (x INT NOT NULL); INSERT INTO u VALUES " +
    vals.to_string() +
    "; ANALYZE;"
  let _ = db.exec_script(setup)

  let q10 = r10_so_union_all_query(10)
  let q50 = r10_so_union_all_query(50)
  let r10 = r10_so_assert_all_levels(db, q10, ordered=true)
  let r50 = r10_so_assert_all_levels(db, q50, ordered=true)
  assert_eq(r10.rows.length(), 1000)
  assert_eq(r50.rows.length(), 5000)
  assert_eq(r10_so_as_int(r50.rows[0][0]), 0)
  assert_eq(r10_so_as_int(r50.rows[99][0]), 99)
  assert_eq(r10_so_as_int(r50.rows[100][0]), 0)
  assert_eq(r10_so_as_int(r50.rows[4999][0]), 99)

  // No hash work for UNION ALL, and total work grows linearly with branch count.
  assert_eq(r50.stats.hash_probes, 0)
  assert_eq(r50.stats.hash_builds, 0)
  assert_eq(r50.stats.total_work(), r10.stats.total_work() * 5)
  assert_eq(r50.stats.logical_work(), r10.stats.logical_work() * 5)
}

///|
test "Round 10 W2-07: chained UNION/INTERSECT/EXCEPT are left-associative with NULL and duplicates" {
  let db = r10_so_setup_db()

  let union_chain = r10_so_assert_all_levels(
    db,
    "SELECT id FROM s1 UNION SELECT id FROM s2 UNION SELECT id FROM s3 ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(union_chain.rows.length(), 6)
  assert_eq(r10_so_as_int(union_chain.rows[0][0]), 1)
  assert_eq(r10_so_as_int(union_chain.rows[4][0]), 5)
  assert_true(union_chain.rows[5][0] is Null)
  // Consecutive UNION reuses the seen set: each input row is probed exactly once.
  assert_eq(union_chain.stats.hash_probes, 14)
  assert_eq(union_chain.stats.hash_builds, 6)

  let union_all_union = r10_so_assert_all_levels(
    db,
    "SELECT id FROM s1 UNION ALL SELECT id FROM s2 UNION SELECT id FROM s3 ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(union_all_union.rows.length(), 6)
  assert_eq(r10_so_as_int(union_all_union.rows[0][0]), 1)
  assert_true(union_all_union.rows[5][0] is Null)
  assert_eq(union_all_union.stats.hash_probes, 14)
  assert_eq(union_all_union.stats.hash_builds, 6)

  let inter_chain = r10_so_assert_all_levels(
    db,
    "SELECT id FROM s1 INTERSECT SELECT id FROM s2 INTERSECT SELECT id FROM s3 ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(inter_chain.rows.length(), 1)
  assert_true(inter_chain.rows[0][0] is Null)
  assert_true(inter_chain.stats.hash_probes > 0)

  let except_chain = r10_so_assert_all_levels(
    db,
    "SELECT id FROM s1 EXCEPT SELECT id FROM s2 EXCEPT SELECT id FROM s3 ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(except_chain.rows.length(), 0)
  assert_true(except_chain.stats.hash_probes > 0)

  let except_union = r10_so_assert_all_levels(
    db,
    "SELECT id FROM s1 EXCEPT SELECT id FROM s2 UNION SELECT id FROM s3 ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(except_union.rows.length(), 4)
  assert_eq(r10_so_as_int(except_union.rows[0][0]), 1)
  assert_eq(r10_so_as_int(except_union.rows[1][0]), 4)
  assert_eq(r10_so_as_int(except_union.rows[2][0]), 5)
  assert_true(except_union.rows[3][0] is Null)

  let union_inter = r10_so_assert_all_levels(
    db,
    "SELECT id FROM s1 UNION SELECT id FROM s2 INTERSECT SELECT id FROM s3 ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(union_inter.rows.length(), 3)
  assert_eq(r10_so_as_int(union_inter.rows[0][0]), 1)
  assert_eq(r10_so_as_int(union_inter.rows[1][0]), 4)
  assert_true(union_inter.rows[2][0] is Null)
}

///|
test "Round 10 W2-07: EXPLAIN ANALYZE set operations execute exactly once" {
  let levels : Array[@plan.OptLevel] = [
    @plan.OptLevel::O0_Baseline,
    O1_Rewrite,
    O2_Physical,
    O3_DPhypCBO,
    O4_Cascades,
    O5_Vectorized,
    O6_LateMat,
    O7_HolisticFusion,
    O8_CompiledPipeline,
  ]
  let set_queries : Array[String] = [
    "SELECT id FROM s1 UNION ALL SELECT id FROM s2 ORDER BY id ASC", "SELECT id FROM s1 UNION SELECT id FROM s2 ORDER BY id ASC",
    "SELECT id FROM s1 INTERSECT SELECT id FROM s2 ORDER BY id ASC", "SELECT id FROM s1 EXCEPT SELECT id FROM s2 ORDER BY id ASC",
  ]
  let set_union_all = set_queries[0]

  for lv in levels {
    let db = r10_so_setup_db(level=lv)
    let direct = db.query_with_level(set_union_all, lv)
    let exp = db.exec_script("EXPLAIN ANALYZE " + set_union_all + ";")
    match exp {
      Some(r) => {
        r10_so_assert_stats_equal(r.stats, direct.stats)
        let text = r10_so_plan_text(r)
        assert_eq(r10_so_count_occurrences(text, "--- Execution Stats ---"), 1)
        assert_true(
          text.contains("output_rows=" + direct.stats.output_rows.to_string()),
        )
        assert_true(
          text.contains("total_work=" + direct.stats.total_work().to_string()),
        )
        assert_true(
          text.contains(
            "logical_work=" + direct.stats.logical_work().to_string(),
          ),
        )
      }
      None => fail("Expected EXPLAIN ANALYZE result")
    }
    let explain_text = db.explain(set_union_all, level=lv, analyze=true)
    assert_true(
      explain_text.contains(
        "total_work=" + direct.stats.total_work().to_string(),
      ),
    )
    assert_true(
      explain_text.contains(
        "logical_work=" + direct.stats.logical_work().to_string(),
      ),
    )
    assert_eq(
      r10_so_count_occurrences(explain_text, "--- Execution Stats ---"),
      1,
    )

    // Non-set-op path must also execute exactly once.
    let simple = "SELECT COUNT(*) AS c FROM s1 WHERE id IS NOT NULL"
    let direct_simple = db.query_with_level(simple, lv)
    let exp_simple = db.exec_script("EXPLAIN ANALYZE " + simple + ";")
    match exp_simple {
      Some(r) => {
        r10_so_assert_stats_equal(r.stats, direct_simple.stats)
        let text = r10_so_plan_text(r)
        assert_eq(r10_so_count_occurrences(text, "--- Execution Stats ---"), 1)
        assert_true(
          text.contains(
            "total_work=" + direct_simple.stats.total_work().to_string(),
          ),
        )
      }
      None => fail("Expected EXPLAIN ANALYZE result")
    }
    let explain_simple = db.explain(simple, level=lv, analyze=true)
    assert_true(
      explain_simple.contains(
        "total_work=" + direct_simple.stats.total_work().to_string(),
      ),
    )
    assert_eq(
      r10_so_count_occurrences(explain_simple, "--- Execution Stats ---"),
      1,
    )
  }

  let db7 = r10_so_setup_db(level=O7_HolisticFusion)
  for sql in set_queries {
    let direct = db7.query_with_level(sql, O7_HolisticFusion)
    let exp = db7.exec_script("EXPLAIN ANALYZE " + sql + ";")
    match exp {
      Some(r) => {
        r10_so_assert_stats_equal(r.stats, direct.stats)
        let text = r10_so_plan_text(r)
        assert_eq(r10_so_count_occurrences(text, "--- Execution Stats ---"), 1)
        assert_true(
          text.contains("total_work=" + direct.stats.total_work().to_string()),
        )
      }
      None => fail("Expected EXPLAIN ANALYZE result")
    }
    let explain_text = db7.explain(sql, analyze=true)
    assert_true(
      explain_text.contains(
        "total_work=" + direct.stats.total_work().to_string(),
      ),
    )
    assert_true(
      explain_text.contains(
        "logical_work=" + direct.stats.logical_work().to_string(),
      ),
    )
    assert_eq(
      r10_so_count_occurrences(explain_text, "--- Execution Stats ---"),
      1,
    )
  }
}

///|
test "Round 10 W2-07: negative offset is clamped without panic" {
  let rows : Array[Array[@types.Value]] = [[Int(1)], [Int(2)], [Int(3)]]
  let stats = @types.ExecStats::new()

  let all = @exec.sort_limit_set_op_rows(rows, [], None, -1, stats)
  assert_eq(all.length(), 3)
  assert_eq(r10_so_as_int(all[0][0]), 1)
  assert_eq(r10_so_as_int(all[2][0]), 3)

  let first2 = @exec.sort_limit_set_op_rows(rows, [], Some(2), -5, stats)
  assert_eq(first2.length(), 2)
  assert_eq(r10_so_as_int(first2[0][0]), 1)
  assert_eq(r10_so_as_int(first2[1][0]), 2)

  let zero = @exec.sort_limit_set_op_rows(rows, [], Some(0), -1, stats)
  assert_eq(zero.length(), 0)

  let past = @exec.sort_limit_set_op_rows(rows, [], None, 10, stats)
  assert_eq(past.length(), 0)

  let past_lim = @exec.sort_limit_set_op_rows(rows, [], Some(2), 10, stats)
  assert_eq(past_lim.length(), 0)

  let neg_lim = @exec.sort_limit_set_op_rows(rows, [], Some(-1), 0, stats)
  assert_eq(neg_lim.length(), 0)

  let neg_both = @exec.sort_limit_set_op_rows(rows, [], Some(-5), -3, stats)
  assert_eq(neg_both.length(), 0)

  let empty_rows : Array[Array[@types.Value]] = []
  let empty_neg = @exec.sort_limit_set_op_rows(empty_rows, [], None, -1, stats)
  assert_eq(empty_neg.length(), 0)

  let desc_items : Array[@plan.SetOpOrderItem] = [{ col_idx: 0, asc: false, }]
  let sorted_neg = @exec.sort_limit_set_op_rows(
    rows,
    desc_items,
    Some(2),
    -2,
    stats,
  )
  assert_eq(sorted_neg.length(), 2)
  assert_eq(r10_so_as_int(sorted_neg[0][0]), 3)
  assert_eq(r10_so_as_int(sorted_neg[1][0]), 2)

  // Directly constructed PLimit with negative offset must not panic.
  let zc = @plan.PlanCost::zero()
  let plan = @plan.PhysicalPlan::PLimit(
    input=@plan.PhysicalPlan::PSingleRow(cost=zc),
    limit=Some(5),
    offset=-1,
    cost=zc,
  )
  let env : Map[@plan.ColId, @types.Value] = Map([])
  let cat = @types.Catalog::new()
  let out = @exec.exec_plan_rows(plan, env, cat, @types.ExecStats::new())
  assert_eq(out.length(), 1)

  let plan_zero = @plan.PhysicalPlan::PLimit(
    input=@plan.PhysicalPlan::PSingleRow(cost=zc),
    limit=Some(0),
    offset=-1,
    cost=zc,
  )
  let out_zero = @exec.exec_plan_rows(
    plan_zero,
    env,
    cat,
    @types.ExecStats::new(),
  )
  assert_eq(out_zero.length(), 0)
}

///|
test "Round 10 W2-07: compound tail ORDER BY with ties and NULLs matches value_order_cmp" {
  let db = @sqlopt.Database::new(level=O7_HolisticFusion)
  let _ = db.exec_script(
    (
      #|CREATE TABLE t (x INT);
      #|INSERT INTO t VALUES (1), (3), (3), (2), (NULL), (5), (3), (NULL), (4), (2);
      #|ANALYZE;
    ),
  )
  let sql = "SELECT x FROM t UNION ALL SELECT x FROM t ORDER BY x DESC LIMIT 5 OFFSET 2"
  let res = r10_so_assert_all_levels(db, sql, ordered=true)
  assert_eq(res.rows.length(), 5)
  assert_true(res.rows[0][0] is Null)
  assert_true(res.rows[1][0] is Null)
  assert_eq(r10_so_as_int(res.rows[2][0]), 5)
  assert_eq(r10_so_as_int(res.rows[3][0]), 5)
  assert_eq(r10_so_as_int(res.rows[4][0]), 4)

  let rows : Array[Array[@types.Value]] = [[Null], [Int(1)], [Int(2)]]
  let stats = @types.ExecStats::new()
  let asc_items : Array[@plan.SetOpOrderItem] = [{ col_idx: 0, asc: true, }]
  let asc = @exec.sort_limit_set_op_rows(rows, asc_items, None, 0, stats)
  assert_eq(asc.length(), 3)
  assert_eq(r10_so_as_int(asc[0][0]), 1)
  assert_eq(r10_so_as_int(asc[1][0]), 2)
  assert_true(asc[2][0] is Null)

  let desc_items : Array[@plan.SetOpOrderItem] = [{ col_idx: 0, asc: false, }]
  let desc = @exec.sort_limit_set_op_rows(rows, desc_items, None, 0, stats)
  assert_eq(desc.length(), 3)
  assert_true(desc[0][0] is Null)
  assert_eq(r10_so_as_int(desc[1][0]), 2)
  assert_eq(r10_so_as_int(desc[2][0]), 1)
}

///|
test "Round 10 W2-07: empty branches, single branch, and all-empty set operations" {
  let db = @sqlopt.Database::new(level=O7_HolisticFusion)
  let _ = db.exec_script(
    (
      #|CREATE TABLE t (x INT);
      #|INSERT INTO t VALUES (1), (2), (2), (NULL);
      #|ANALYZE;
    ),
  )
  let r1 = r10_so_assert_all_levels(
    db,
    "SELECT x FROM t WHERE false UNION ALL SELECT x FROM t ORDER BY x ASC",
    ordered=true,
  )
  assert_eq(r1.rows.length(), 4)
  assert_eq(r10_so_as_int(r1.rows[0][0]), 1)
  assert_eq(r10_so_as_int(r1.rows[1][0]), 2)
  assert_eq(r10_so_as_int(r1.rows[2][0]), 2)
  assert_true(r1.rows[3][0] is Null)

  let r2 = r10_so_assert_all_levels(
    db,
    "SELECT x FROM t WHERE false UNION SELECT x FROM t ORDER BY x ASC",
    ordered=true,
  )
  assert_eq(r2.rows.length(), 3)
  assert_eq(r10_so_as_int(r2.rows[0][0]), 1)
  assert_eq(r10_so_as_int(r2.rows[1][0]), 2)
  assert_true(r2.rows[2][0] is Null)

  let r3 = r10_so_assert_all_levels(
    db,
    "SELECT x FROM t INTERSECT SELECT x FROM t WHERE false",
    ordered=true,
  )
  assert_eq(r3.rows.length(), 0)

  let r4 = r10_so_assert_all_levels(
    db,
    "SELECT x FROM t EXCEPT SELECT x FROM t WHERE false ORDER BY x ASC",
    ordered=true,
  )
  assert_eq(r4.rows.length(), 3)
  assert_eq(r10_so_as_int(r4.rows[0][0]), 1)
  assert_eq(r10_so_as_int(r4.rows[1][0]), 2)
  assert_true(r4.rows[2][0] is Null)

  let r5 = r10_so_assert_all_levels(
    db,
    "SELECT x FROM t WHERE false EXCEPT SELECT x FROM t",
    ordered=true,
  )
  assert_eq(r5.rows.length(), 0)

  let r6 = r10_so_assert_all_levels(
    db,
    "SELECT x FROM t WHERE false UNION ALL SELECT x FROM t WHERE false",
    ordered=true,
  )
  assert_eq(r6.rows.length(), 0)

  let r7 = r10_so_assert_all_levels(
    db,
    "SELECT x FROM t ORDER BY x ASC",
    ordered=true,
  )
  assert_eq(r7.rows.length(), 4)

  let r8 = r10_so_assert_all_levels(db, "SELECT 1 AS x", ordered=true)
  assert_eq(r8.rows.length(), 1)
  assert_eq(r10_so_as_int(r8.rows[0][0]), 1)
}

///|
test "Round 10 W2-07: mixed set operations with aggregate branches" {
  let db = r10_so_setup_db()
  let agg_union_all = r10_so_assert_all_levels(
    db,
    "SELECT COUNT(*) AS c FROM s1 WHERE id IS NOT NULL UNION ALL SELECT COUNT(*) FROM s2 WHERE id IS NOT NULL ORDER BY c ASC",
    ordered=true,
  )
  assert_eq(agg_union_all.rows.length(), 2)
  assert_eq(r10_so_as_int(agg_union_all.rows[0][0]), 3)
  assert_eq(r10_so_as_int(agg_union_all.rows[1][0]), 4)

  let agg_mixed = r10_so_assert_all_levels(
    db,
    "SELECT COUNT(*) AS c FROM s1 UNION ALL SELECT COUNT(*) FROM s2 UNION SELECT 0 ORDER BY c ASC",
    ordered=true,
  )
  assert_eq(agg_mixed.rows.length(), 2)
  assert_eq(r10_so_as_int(agg_mixed.rows[0][0]), 0)
  assert_eq(r10_so_as_int(agg_mixed.rows[1][0]), 5)

  let union_null = r10_so_assert_all_levels(
    db,
    "SELECT grp FROM s1 UNION SELECT grp FROM s2 ORDER BY grp ASC",
    ordered=true,
  )
  assert_eq(union_null.rows.length(), 5)
  assert_true(@types.value_equiv(union_null.rows[0][0], Str("A")))
  assert_true(@types.value_equiv(union_null.rows[1][0], Str("B")))
  assert_true(@types.value_equiv(union_null.rows[2][0], Str("C")))
  assert_true(@types.value_equiv(union_null.rows[3][0], Str("N")))
  assert_true(union_null.rows[4][0] is Null)

  let inter = r10_so_assert_all_levels(
    db,
    "SELECT id FROM s1 INTERSECT SELECT id FROM s2 ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(inter.rows.length(), 3)
  assert_eq(r10_so_as_int(inter.rows[0][0]), 2)
  assert_eq(r10_so_as_int(inter.rows[1][0]), 3)
  assert_true(inter.rows[2][0] is Null)

  let exc = r10_so_assert_all_levels(
    db,
    "SELECT id FROM s1 EXCEPT SELECT id FROM s2 ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(exc.rows.length(), 1)
  assert_eq(r10_so_as_int(exc.rows[0][0]), 1)

  let mixed = r10_so_assert_all_levels(
    db,
    "SELECT id FROM s1 UNION ALL SELECT id FROM s2 INTERSECT SELECT id FROM s1 ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(mixed.rows.length(), 4)
  assert_eq(r10_so_as_int(mixed.rows[0][0]), 1)
  assert_eq(r10_so_as_int(mixed.rows[1][0]), 2)
  assert_eq(r10_so_as_int(mixed.rows[2][0]), 3)
  assert_true(mixed.rows[3][0] is Null)
}

///|
test "Round 10 W2-07: combine_set_op_rows compatibility and execute_set_op_chain direct API" {
  let left : Array[Array[@types.Value]] = [
    [Int(1)],
    [Int(2)],
    [Int(2)],
    [Null],
    [Float(1.0)],
  ]
  let right : Array[Array[@types.Value]] = [
    [Int(2)],
    [Int(3)],
    [Null],
    [Float(2.0)],
  ]
  let ops : Array[@sql.SetOpKind] = [
    @sql.SetOpKind::UnionAll,
    @sql.SetOpKind::Union,
    @sql.SetOpKind::Intersect,
    @sql.SetOpKind::Except,
  ]
  for op in ops {
    let stats1 = @types.ExecStats::new()
    let combined = @exec.combine_set_op_rows(left, right, op, stats1)
    assert_eq(left.length(), 5)
    assert_eq(right.length(), 4)
    let stats2 = @types.ExecStats::new()
    let chained = @exec.execute_set_op_chain(
      [left.copy(), right.copy()],
      [op],
      stats2,
    )
    let r1 : @types.QueryResult = {
      columns: ["x"],
      rows: combined,
      stats: stats1,
    }
    let r2 : @types.QueryResult = {
      columns: ["x"],
      rows: chained,
      stats: stats2,
    }
    assert_true(@types.results_equiv(r1, r2, ordered=true))
    assert_eq(stats1.hash_probes, stats2.hash_probes)
    assert_eq(stats1.hash_builds, stats2.hash_builds)
    assert_eq(stats1.logical_hash_probes, stats2.logical_hash_probes)
    assert_eq(stats1.logical_hash_builds, stats2.logical_hash_builds)
  }

  let stats = @types.ExecStats::new()
  let only = @exec.execute_set_op_chain([left.copy()], [], stats)
  assert_eq(only.length(), 5)
  assert_eq(stats.hash_probes, 0)

  let none = @exec.execute_set_op_chain([], [], stats)
  assert_eq(none.length(), 0)

  let a : Array[Array[@types.Value]] = [[Int(1)], [Int(2)]]
  let b : Array[Array[@types.Value]] = [[Int(2)], [Int(3)]]
  let c : Array[Array[@types.Value]] = [[Int(3)], [Int(4)]]
  let stats_chain = @types.ExecStats::new()
  let chain = @exec.execute_set_op_chain(
    [a.copy(), b.copy(), c.copy()],
    [@sql.SetOpKind::UnionAll, @sql.SetOpKind::Union],
    stats_chain,
  )
  let stats_pair = @types.ExecStats::new()
  let step1 = @exec.combine_set_op_rows(
    a,
    b,
    @sql.SetOpKind::UnionAll,
    stats_pair,
  )
  let step2 = @exec.combine_set_op_rows(
    step1,
    c,
    @sql.SetOpKind::Union,
    stats_pair,
  )
  let rc : @types.QueryResult = {
    columns: ["x"],
    rows: chain,
    stats: stats_chain,
  }
  let rp : @types.QueryResult = {
    columns: ["x"],
    rows: step2,
    stats: stats_pair,
  }
  assert_true(@types.results_equiv(rc, rp, ordered=true))
  assert_eq(chain.length(), 4)
  assert_eq(stats_chain.hash_probes, stats_pair.hash_probes)
  assert_eq(stats_chain.hash_builds, stats_pair.hash_builds)
}

///|
test "Round 10 W2-07: EXPLAIN text format for set operations" {
  let db = r10_so_setup_db(level=O7_HolisticFusion)
  let sql = "SELECT id FROM s1 UNION ALL SELECT id FROM s2 ORDER BY id ASC LIMIT 3"
  let plan = db.explain(sql)
  assert_true(plan.contains("--- Set Operation Plan ---"))
  assert_true(plan.contains("Branch 0"))
  assert_true(plan.contains("Branch 1"))
  assert_true(plan.contains("--- Compound Tail ---"))
  assert_true(plan.contains("UNION ALL"))
  assert_true(plan.contains("order_by=1"))
  assert_true(plan.contains("limit=3"))
  assert_true(plan.contains("offset=0"))
  assert_false(plan.contains("--- Execution Stats ---"))

  let direct = db.query_with_level(sql, O7_HolisticFusion)
  let plan_an = db.explain(sql, analyze=true)
  assert_true(plan_an.contains("--- Set Operation Plan ---"))
  assert_true(plan_an.contains("Branch 0"))
  assert_true(plan_an.contains("--- Compound Tail ---"))
  assert_eq(r10_so_count_occurrences(plan_an, "--- Execution Stats ---"), 1)
  assert_true(plan_an.contains("output_rows=3"))
  assert_true(
    plan_an.contains("total_work=" + direct.stats.total_work().to_string()),
  )
  assert_true(
    plan_an.contains("logical_work=" + direct.stats.logical_work().to_string()),
  )

  match db.exec_script("EXPLAIN " + sql + ";") {
    Some(r) => {
      assert_eq(r.columns.length(), 1)
      assert_eq(r.columns[0], "plan")
      assert_eq(r.rows.length(), 1)
      let text = r10_so_plan_text(r)
      assert_true(text.contains("--- Set Operation Plan ---"))
      assert_true(text.contains("Branch 0"))
      assert_true(text.contains("--- Compound Tail ---"))
      assert_false(text.contains("--- Execution Stats ---"))
      assert_eq(r.stats.total_work(), 0)
    }
    None => fail("Expected EXPLAIN result")
  }

  match db.exec_script("EXPLAIN ANALYZE " + sql + ";") {
    Some(r) => {
      let text = r10_so_plan_text(r)
      assert_true(text.contains("--- Set Operation Plan ---"))
      assert_true(text.contains("Branch 0"))
      assert_true(text.contains("--- Compound Tail ---"))
      assert_eq(r10_so_count_occurrences(text, "--- Execution Stats ---"), 1)
      r10_so_assert_stats_equal(r.stats, direct.stats)
    }
    None => fail("Expected EXPLAIN ANALYZE result")
  }

  let labeled : Array[(String, String)] = [
    ("UNION", "SELECT id FROM s1 UNION SELECT id FROM s2 ORDER BY id ASC"),
    (
      "INTERSECT", "SELECT id FROM s1 INTERSECT SELECT id FROM s2 ORDER BY id ASC",
    ),
    ("EXCEPT", "SELECT id FROM s1 EXCEPT SELECT id FROM s2 ORDER BY id ASC"),
  ]
  for pair in labeled {
    let (label, q) = pair
    let p = db.explain(q)
    assert_true(p.contains("--- " + label + " ---"))
    assert_true(p.contains("--- Set Operation Plan ---"))
    assert_true(p.contains("--- Compound Tail ---"))
  }
}

///|
test "Round 10 W2-07: O8 and O7 set-op work parity and O0..O8 equivalence" {
  let db = r10_so_setup_db(level=O7_HolisticFusion)
  let queries : Array[String] = [
    "SELECT id FROM s1 UNION ALL SELECT id FROM s2 UNION ALL SELECT id FROM s3 ORDER BY id ASC",
    "SELECT id FROM s1 UNION SELECT id FROM s2 UNION SELECT id FROM s3 ORDER BY id ASC",
    "SELECT id FROM s1 INTERSECT SELECT id FROM s2 ORDER BY id ASC", "SELECT id FROM s1 EXCEPT SELECT id FROM s2 ORDER BY id ASC",
  ]
  for sql in queries {
    let r0 = r10_so_assert_all_levels(db, sql, ordered=true)
    let r7 = db.query_with_level(sql, O7_HolisticFusion)
    let r8 = db.query_with_level(sql, O8_CompiledPipeline)
    assert_true(@types.results_equiv(r0, r7, ordered=true))
    assert_true(@types.results_equiv(r0, r8, ordered=true))
    r10_so_assert_stats_equal(r8.stats, r7.stats)
  }
}

///|
/// Each compiled HolisticProgram gets a fresh id. Sample the counter on
/// both sides of EXPLAIN so the test also detects plans built and discarded.
fn set_op_probe_program_id(db : @sqlopt.Database) -> Int32 raise {
  let stmt = @sql.parse_select_sql("SELECT COUNT(*) AS n FROM s1")
  let bound = @plan.bind_select(db.catalog, stmt)
  let opt = @optimizer.optimize_bound(
    bound,
    db.catalog,
    db.stats,
    O7_HolisticFusion,
  )
  match opt.physical {
    PVectorTier(prog=Some(prog), ..) => prog.prog_id
    _ => fail("Expected a compiled COUNT(*) branch")
  }
}

///|
test "compound EXPLAIN ANALYZE prepares each branch once in both entry points" {
  let db = r10_so_setup_db()
  let sql = "SELECT COUNT(*) AS n FROM s1 UNION ALL SELECT COUNT(*) FROM s2 ORDER BY n"
  let before = set_op_probe_program_id(db)
  let plan = db.explain(sql)
  let after_plan = set_op_probe_program_id(db)
  assert_eq(after_plan - before, 3)
  let report = db.explain(sql, analyze=true)
  let after_analyze = set_op_probe_program_id(db)
  assert_eq(after_analyze - after_plan, 3)
  assert_true(report.has_prefix(plan + "--- Execution Stats ---"))
  guard db.exec_script("EXPLAIN ANALYZE " + sql) is Some(result) else {
    fail("Expected a plan")
  }
  assert_eq(set_op_probe_program_id(db) - after_analyze, 3)
  assert_eq(r10_so_plan_text(result), report)
}

///|
test "script EXPLAIN preserves compact SELECT output and never evaluates a failing branch" {
  let db = r10_so_setup_db(level=O0_Baseline)
  let simple = "SELECT id FROM s1 ORDER BY id"
  guard db.exec_script("EXPLAIN " + simple) is Some(plain) else {
    fail("Expected a physical plan")
  }
  let physical = r10_so_plan_text(plain)
  assert_false(physical.contains("--- Logical Plan ---"))
  assert_true(
    db.explain(simple).has_suffix("--- Physical Plan ---\n" + physical),
  )
  guard db.exec_script("EXPLAIN ANALYZE " + simple) is Some(analyzed) else {
    fail("Expected a physical plan and counters")
  }
  assert_true(
    r10_so_plan_text(analyzed).has_prefix(physical + "--- Execution Stats ---"),
  )
  r10_so_assert_stats_equal(analyzed.stats, db.query(simple).stats)
  let compound = "SELECT 42 AS k UNION ALL SELECT 1 / 0"
  guard db.exec_script("EXPLAIN " + compound) is Some(plan) else {
    fail("Expected the compound plan")
  }
  assert_eq(r10_so_plan_text(plan), db.explain(compound))
  assert_eq(plan.stats.total_work(), 0)
  let error = try {
    let _ = db.exec_script("EXPLAIN ANALYZE " + compound)
    ""
  } catch {
    e => e.message()
  }
  assert_eq(error, "ExecError: Division by zero")
}
