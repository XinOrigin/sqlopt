///|
/// Round 10 (`R10-W3-01`): Runtime cross-validation of the new rewrite proofs
/// (theorems 28–38: IN-list, LIKE prefix, IS NULL, Top-K) plus representative
/// A136–A151 optimizer-rule queries across all nine optimization levels.

///|
test "Round 10: Formal verification theorems 28-38 (@verified) runtime cross-check" {
  // 28. in_list_find_verified
  assert_eq(@verified.in_list_find_verified([1, 2, 3], 2), 1)
  assert_eq(@verified.in_list_find_verified([1, 2, 3], 9), -1)
  assert_eq(@verified.in_list_find_verified([], 1), -1)
  assert_eq(@verified.in_list_find_verified([5, 5, 5], 5), 0)
  assert_eq(@verified.in_list_find_verified([-1, -2, -3], -2), 1)
  assert_eq(@verified.in_list_find_verified([1, 2, 3], 3), 2)
  // 29. in_list_hash_probe_slot
  assert_eq(@verified.in_list_hash_probe_slot(5, 2, 7), 0)
  assert_eq(@verified.in_list_hash_probe_slot(0, 0, 1), 0)
  assert_eq(@verified.in_list_hash_probe_slot(6, 6, 7), 5)
  assert_eq(
    @verified.in_list_hash_probe_slot(1073741823, 1073741823, 1073741824),
    1073741822,
  )
  // 30. in_list_3vl_result (full 3VL truth table)
  assert_eq(@verified.in_list_3vl_result(true, false, false), 1)
  assert_eq(@verified.in_list_3vl_result(true, true, true), 0)
  assert_eq(@verified.in_list_3vl_result(false, true, false), 2)
  assert_eq(@verified.in_list_3vl_result(false, false, true), 1)
  assert_eq(@verified.in_list_3vl_result(true, false, true), 0)
  assert_eq(@verified.in_list_3vl_result(true, true, false), 1)
  assert_eq(@verified.in_list_3vl_result(false, false, false), 0)
  assert_eq(@verified.in_list_3vl_result(false, true, true), 2)
  // 31. like_prefix_successor
  assert_eq(@verified.like_prefix_successor(99), 100)
  assert_eq(@verified.like_prefix_successor(0), 1)
  assert_eq(@verified.like_prefix_successor(1114110), 1114111)
  // 32. like_prefix_range_check
  assert_true(@verified.like_prefix_range_check(10, 11, 10))
  assert_true(!@verified.like_prefix_range_check(10, 11, 11))
  assert_true(@verified.like_prefix_range_check(5, 10, 5))
  assert_true(@verified.like_prefix_range_check(5, 10, 9))
  assert_true(!@verified.like_prefix_range_check(5, 10, 10))
  assert_true(!@verified.like_prefix_range_check(5, 10, 4))
  assert_true(!@verified.like_prefix_range_check(0, 1, -1))
  // 33. like_not_prefix_3vl
  assert_eq(@verified.like_not_prefix_3vl(true, false), 0)
  assert_eq(@verified.like_not_prefix_3vl(false, false), 1)
  assert_eq(@verified.like_not_prefix_3vl(false, true), 2)
  assert_eq(@verified.like_not_prefix_3vl(true, true), 2)
  // 34. is_null_probe_complement
  assert_eq(@verified.is_null_probe_complement(3, 10), 7)
  assert_eq(@verified.is_null_probe_complement(0, 0), 0)
  assert_eq(@verified.is_null_probe_complement(10, 10), 0)
  assert_eq(@verified.is_null_probe_complement(0, 10), 10)
  // 35. is_null_probe_3vl
  assert_eq(@verified.is_null_probe_3vl(true, false), 1)
  assert_eq(@verified.is_null_probe_3vl(true, true), 0)
  assert_eq(@verified.is_null_probe_3vl(false, true), 1)
  assert_eq(@verified.is_null_probe_3vl(false, false), 0)
  // 36. topk_heap_capacity
  assert_eq(@verified.topk_heap_capacity(10, 2, 3), 5)
  assert_eq(@verified.topk_heap_capacity(10, 8, 5), 10)
  assert_eq(@verified.topk_heap_capacity(10, 0, 2147483647), 10)
  assert_eq(@verified.topk_heap_capacity(0, 0, 0), 0)
  assert_eq(@verified.topk_heap_capacity(10, 10, 5), 10)
  assert_eq(@verified.topk_heap_capacity(10, 0, 0), 0)
  assert_eq(@verified.topk_heap_capacity(10, 3, 4), 7)
  assert_eq(@verified.topk_heap_capacity(10, 3, 7), 10)
  assert_eq(@verified.topk_heap_capacity(10, 3, 8), 10)
  // 37. topk_heap_next_len
  assert_eq(@verified.topk_heap_next_len(2, 3, true), 3)
  assert_eq(@verified.topk_heap_next_len(3, 3, true), 3)
  assert_eq(@verified.topk_heap_next_len(3, 3, false), 3)
  assert_eq(@verified.topk_heap_next_len(0, 0, true), 0)
  assert_eq(@verified.topk_heap_next_len(0, 3, true), 1)
  assert_eq(@verified.topk_heap_next_len(0, 3, false), 0)
  assert_eq(@verified.topk_heap_next_len(2, 3, false), 2)
  // 38. topk_heap_child_index
  assert_eq(@verified.topk_heap_child_index(0, 10), 1)
  assert_eq(@verified.topk_heap_child_index(4, 10), 9)
  assert_eq(@verified.topk_heap_child_index(0, 1), 1)
  assert_eq(@verified.topk_heap_child_index(1, 2), 3)
  assert_eq(@verified.topk_heap_child_index(1073741822, 1073741823), 2147483645)
}

///|
test "Round 10: proofconf live-wired helper cross-check" {
  let ints : Array[@plan.PExpr] = [PLit(Int(1)), PLit(Int(2)), PLit(Int(3))]
  match @exec.in_list_eval_int_literals(ints, 2, false) {
    Some(b) => assert_true(b)
    None => fail("expected Some for literal-int IN-list")
  }
  match @exec.in_list_eval_int_literals(ints, 9, false) {
    Some(b) => assert_true(!b)
    None => fail("expected Some for literal-int IN-list")
  }
  match @exec.in_list_eval_int_literals(ints, 9, true) {
    Some(b) => assert_true(b)
    None => fail("expected Some for literal-int IN-list")
  }
  let mixed : Array[@plan.PExpr] = [PLit(Int(1)), PLit(Str("x"))]
  match @exec.in_list_eval_int_literals(mixed, 1, false) {
    Some(_) => fail("expected None for non-int literal list")
    None => ()
  }
  assert_eq(@exec.topk_capacity_safe(10, 2, 3), 5)
  assert_eq(@optimizer.like_prefix_successor("ab"), Some("ac"))
}

///|
fn r10_proofconf_setup() -> @sqlopt.Database raise {
  let db = @sqlopt.Database::new(level=O0_Baseline)
  let script =
    #|CREATE TABLE adv_dept (
    #|  d_id INT NOT NULL,
    #|  d_name TEXT NOT NULL,
    #|  budget FLOAT
    #|);
    #|INSERT INTO adv_dept VALUES
    #|  (1, 'ENG', 500.5),
    #|  (2, 'SALES', 0.0),
    #|  (3, 'GHOST', NULL),
    #|  (4, 'INACTIVE_ONLY', -25.0);
    #|CREATE TABLE adv_emp (
    #|  e_id INT NOT NULL,
    #|  d_id INT,
    #|  name TEXT NOT NULL,
    #|  salary INT,
    #|  bonus FLOAT,
    #|  active BOOL,
    #|  tier TEXT
    #|);
    #|INSERT INTO adv_emp VALUES
    #|  (101, 1, 'Alice', 120, 15.5, TRUE, 'SR'),
    #|  (102, 1, 'Bob', 80, NULL, TRUE, 'JR'),
    #|  (103, 1, 'Cara', NULL, -5.25, FALSE, NULL),
    #|  (104, 2, 'Dan', 200, 0.0, TRUE, 'SR'),
    #|  (105, 4, 'Eve', 90, 10.0, FALSE, 'MID'),
    #|  (106, NULL, 'Orphan', 150, NULL, NULL, NULL);
    #|CREATE TABLE adv_strings (
    #|  s_id INT NOT NULL,
    #|  grp INT NOT NULL,
    #|  code TEXT,
    #|  pat_target TEXT
    #|);
    #|INSERT INTO adv_strings VALUES
    #|  (1, 1, '', 'foo_bar'),
    #|  (2, 1, 'A', 'fooXbar'),
    #|  (3, 1, 'AA', 'fooXXbar'),
    #|  (4, 1, 'B', 'FOO_bar'),
    #|  (5, 2, 'a', 'A123Z'),
    #|  (6, 2, '10', 'AZ'),
    #|  (7, 2, '2', NULL),
    #|  (8, 2, NULL, 'plain'),
    #|  (9, 99, NULL, NULL),
    #|  (10, 99, NULL, 'only_pat');
    #|CREATE TABLE adv_nums (
    #|  n_id INT NOT NULL,
    #|  grp INT,
    #|  a INT,
    #|  b INT,
    #|  f FLOAT
    #|);
    #|INSERT INTO adv_nums VALUES
    #|  (1, -10, -7, 2, -3.5),
    #|  (2, -10, -7, 2, -1.5),
    #|  (3, -10, 15, -4, 4.0),
    #|  (4, -1, 0, 3, 0.0),
    #|  (5, -1, NULL, 5, 12.5),
    #|  (6, 3, NULL, 1, NULL),
    #|  (7, 3, NULL, 2, NULL),
    #|  (8, NULL, -1, 2, 10.0),
    #|  (9, NULL, -1, 2, 20.0),
    #|  (10, NULL, 5, NULL, NULL);
    #|CREATE TABLE adv_like (
    #|  id INT NOT NULL,
    #|  s TEXT
    #|);
    #|INSERT INTO adv_like VALUES
    #|  (1, 'abc'), (2, 'abcd'), (3, 'ab'), (4, 'ABC'), (5, NULL),
    #|  (6, 'a_c'), (7, 'a%c'), (8, ''), (9, 'ab%'), (10, 'ab_'),
    #|  (11, 'abacus'), (12, 'abz'), (13, 'aBc'), (14, 'zzz');
    #|ANALYZE;
  let _ = db.exec_script(script)
  db
}

///|
fn r10_proofconf_assert_all_levels(
  db : @sqlopt.Database,
  sql_text : String,
  ordered~ : Bool,
) -> @types.QueryResult raise {
  let r0 = db.query_with_level(sql_text, O0_Baseline)
  for
    lv in [
      @plan.OptLevel::O1_Rewrite,
      O2_Physical,
      O3_DPhypCBO,
      O4_Cascades,
      O5_Vectorized,
      O6_LateMat,
      O7_HolisticFusion,
      O8_CompiledPipeline,
    ] {
    let rl = db.query_with_level(sql_text, lv)
    assert_true(@types.results_equiv(r0, rl, ordered~))
  }
  r0
}

///|
test "Round 10: proofconf new rewrite features O0..O8 equivalence (A136-A151)" {
  let db = r10_proofconf_setup()
  let sb = StringBuilder()
  sb.write_string("SELECT n_id FROM adv_nums WHERE n_id IN (")
  for i in 1..<129 {
    if i > 1 {
      sb.write_string(", ")
    }
    sb.write_string(i.to_string())
  }
  sb.write_string(", -1, 1, 2) ORDER BY n_id ASC")
  let q_a137 = sb.to_string()
  let queries : Array[String] = [
    // A136: IN-list 3VL with NULL literal
    "SELECT e_id, CASE WHEN d_id IN (1, 2, NULL) THEN 'T' WHEN NOT (d_id IN (1, 2, NULL)) THEN 'F' ELSE 'U' END AS tri FROM adv_emp ORDER BY e_id ASC",
    // A137: large IN-list (128 elements + duplicates/negatives)
     q_a137,
    // A138: TEXT IN-list
     "SELECT s_id, code FROM adv_strings WHERE code IN ('A', 'a', '10', '2', 'A', '') ORDER BY s_id ASC",
    // A139: FLOAT IN-list
     "SELECT n_id, f FROM adv_nums WHERE f IN (-3.5, 0.0, 20.0, 0.0) ORDER BY n_id ASC",
    // A140: LIKE prefix basic
     "SELECT id, s FROM adv_like WHERE s LIKE 'ab%' ORDER BY id ASC",
    // A141: NOT LIKE prefix 3VL
     "SELECT id, CASE WHEN s NOT LIKE 'ab%' THEN 'T' WHEN NOT (s NOT LIKE 'ab%') THEN 'F' ELSE 'U' END AS tri FROM adv_like ORDER BY id ASC",
    // A142: non-prefix LIKE fallback
     "SELECT id, s FROM adv_like WHERE s LIKE 'a_c' OR s LIKE 'a%c' OR s LIKE 'A%' OR s LIKE '' ORDER BY id ASC",
    // A143: exact LIKE + underscore fallback
     "SELECT id, s FROM adv_like WHERE s LIKE 'ab' OR s LIKE 'ab_' ORDER BY id ASC",
    // A144: IS NULL basic
     "SELECT e_id, d_id FROM adv_emp WHERE d_id IS NULL ORDER BY e_id ASC",
    // A145: IS NOT NULL + IS NULL conjunction
     "SELECT n_id, grp, a FROM adv_nums WHERE grp IS NOT NULL AND a IS NULL ORDER BY n_id ASC",
    // A146: IS NULL TEXT column
     "SELECT s_id, code FROM adv_strings WHERE code IS NULL ORDER BY s_id ASC",
    // A147: IS NULL NOT NULL PK (empty result)
     "SELECT d_id, d_name FROM adv_dept WHERE d_id IS NULL ORDER BY d_id ASC",
    // A148: Top-K DESC + NULLS FIRST + OFFSET
     "SELECT e_id, salary FROM adv_emp ORDER BY salary DESC, e_id ASC LIMIT 3 OFFSET 1",
    // A149: Top-K ASC + NULLS LAST + ties
     "SELECT e_id, bonus FROM adv_emp ORDER BY bonus ASC, e_id ASC LIMIT 4",
    // A150: Top-K capacity > rows + OFFSET
     "SELECT e_id FROM adv_emp ORDER BY e_id ASC LIMIT 100 OFFSET 2",
    // A151: Top-K string key + NULLS FIRST
     "SELECT s_id, code FROM adv_strings ORDER BY code DESC, s_id ASC LIMIT 3",
  ]
  for q in queries {
    let _ = r10_proofconf_assert_all_levels(db, q, ordered=true)
  }
  // Spot-check expected row counts for the representative cases.
  let r136 = db.query_with_level(queries[0], O0_Baseline)
  assert_eq(r136.rows.length(), 6)
  let r137 = db.query_with_level(queries[1], O0_Baseline)
  assert_eq(r137.rows.length(), 10)
  let r140 = db.query_with_level(queries[4], O0_Baseline)
  assert_eq(r140.rows.length(), 7)
  let r141 = db.query_with_level(queries[5], O0_Baseline)
  assert_eq(r141.rows.length(), 14)
  let r144 = db.query_with_level(queries[8], O0_Baseline)
  assert_eq(r144.rows.length(), 1)
  let r147 = db.query_with_level(queries[11], O0_Baseline)
  assert_eq(r147.rows.length(), 0)
  let r148 = db.query_with_level(queries[12], O0_Baseline)
  assert_eq(r148.rows.length(), 3)
  let r150 = db.query_with_level(queries[14], O0_Baseline)
  assert_eq(r150.rows.length(), 4)
}

///|
/// Round 10 (`R10-W3-02`): Formal verification obligations for set operations
/// (theorems 39–40) and window functions (theorems 41–44), plus runtime
/// cross-validation against the production set-op chain and `PWindow` operators.
/// Machine-int safety boundaries: `2^30 - 1` (`1073741823`) and `INT32_MAX`
/// (`2147483647`).

///|
fn r10_w302_as_int(v : @types.Value) -> Int32 {
  match v {
    Int(i) => i
    _ => abort("Expected Int value")
  }
}

///|
fn r10_w302_assert_all_levels(
  db0 : @sqlopt.Database,
  db7 : @sqlopt.Database,
  sql_text : String,
  ordered~ : Bool,
) -> @types.QueryResult raise {
  let r0 = db0.query_with_level(sql_text, O0_Baseline)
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
    assert_true(
      @types.results_equiv(r0, db7.query_with_level(sql_text, lv), ordered~),
    )
  }
  r0
}

///|
test "Round 10 W3-02: Formal verification theorems 39-44 (@verified) runtime cross-check" {
  // 39. set_op_union_all_len
  assert_eq(@verified.set_op_union_all_len(3, 4), 7)
  assert_eq(@verified.set_op_union_all_len(0, 0), 0)
  assert_eq(@verified.set_op_union_all_len(0, 5), 5)
  assert_eq(@verified.set_op_union_all_len(1073741823, 1073741823), 2147483646)
  // 40. set_op_merge_remaining
  assert_eq(@verified.set_op_merge_remaining(3, 4, true), 6)
  assert_eq(@verified.set_op_merge_remaining(3, 4, false), 6)
  assert_eq(@verified.set_op_merge_remaining(1, 0, true), 0)
  assert_eq(@verified.set_op_merge_remaining(0, 1, false), 0)
  assert_eq(
    @verified.set_op_merge_remaining(1073741823, 1073741823, true),
    2147483645,
  )
  // 41. window_partition_len
  assert_eq(@verified.window_partition_len(2, 5, 10), 3)
  assert_eq(@verified.window_partition_len(0, 0, 0), 0)
  assert_eq(@verified.window_partition_len(5, 5, 10), 0)
  assert_eq(@verified.window_partition_len(0, 10, 10), 10)
  // 42. window_frame_end
  assert_eq(@verified.window_frame_end(2, 5, 3), 4)
  assert_eq(@verified.window_frame_end(0, 1, 0), 1)
  assert_eq(@verified.window_frame_end(0, 2147483647, 2147483646), 2147483647)
  // 43. window_rank_advance
  assert_eq(@verified.window_rank_advance(1, 2), 3)
  assert_eq(@verified.window_rank_advance(1, 1), 2)
  assert_eq(@verified.window_rank_advance(1073741823, 1073741823), 2147483646)
  // 44. window_row_number_next
  assert_eq(@verified.window_row_number_next(1, 5), 2)
  assert_eq(@verified.window_row_number_next(0, 1), 1)
  assert_eq(
    @verified.window_row_number_next(2147483646, 2147483647),
    2147483647,
  )
  // Production helpers: verified path within bounds, plain fallback outside.
  assert_eq(@exec.set_op_total_len(3, 4), 7)
  assert_eq(@exec.set_op_total_len(1073741823, 1073741823), 2147483646)
  assert_eq(@exec.set_op_total_len(1073741824, 1), 1073741825)
  assert_eq(@exec.set_op_merge_step(3, 4, true), 6)
  assert_eq(@exec.set_op_merge_step(3, 4, false), 6)
  assert_eq(@exec.set_op_merge_step(1, 0, true), 0)
  assert_eq(@exec.set_op_merge_step(0, 1, false), 0)
  assert_eq(@exec.set_op_merge_step(1073741823, 1073741823, true), 2147483645)
  assert_eq(@exec.window_rank_next(1, 2), 3)
  assert_eq(@exec.window_rank_next(1073741823, 1073741823), 2147483646)
  assert_eq(@exec.window_rank_next(1073741824, 1), 1073741825)
}

///|
test "Round 10 W3-02: set-op chain linear merge progress and UNION ALL length cross-check" {
  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db7 = @sqlopt.Database::new(level=O7_HolisticFusion)
  let script =
    #|CREATE TABLE s1 (id INT, grp TEXT);
    #|INSERT INTO s1 VALUES (1, 'a'), (2, 'b'), (3, 'a'), (NULL, 'n');
    #|CREATE TABLE s2 (id INT, grp TEXT);
    #|INSERT INTO s2 VALUES (2, 'b'), (3, 'c'), (4, 'd'), (NULL, 'n');
    #|CREATE TABLE s3 (id INT, grp TEXT);
    #|INSERT INTO s3 VALUES (1, 'a'), (4, 'd'), (5, 'e');
    #|ANALYZE;
  let _ = db0.exec_script(script)
  let _ = db7.exec_script(script)
  let all = r10_w302_assert_all_levels(
    db0,
    db7,
    "SELECT id FROM s1 UNION ALL SELECT id FROM s2 UNION ALL SELECT id FROM s3 ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(all.rows.length(), 11)
  assert_eq(r10_w302_as_int(all.rows[0][0]), 1)
  assert_eq(r10_w302_as_int(all.rows[1][0]), 1)
  assert_eq(r10_w302_as_int(all.rows[8][0]), 5)
  assert_true(all.rows[9][0] is Null)
  assert_true(all.rows[10][0] is Null)
  let union = r10_w302_assert_all_levels(
    db0,
    db7,
    "SELECT id FROM s1 UNION SELECT id FROM s2 ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(union.rows.length(), 5)
  let inter = r10_w302_assert_all_levels(
    db0,
    db7,
    "SELECT id FROM s1 INTERSECT SELECT id FROM s2 ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(inter.rows.length(), 3)
  assert_eq(r10_w302_as_int(inter.rows[0][0]), 2)
  assert_eq(r10_w302_as_int(inter.rows[1][0]), 3)
  assert_true(inter.rows[2][0] is Null)
  let except = r10_w302_assert_all_levels(
    db0,
    db7,
    "SELECT id FROM s1 EXCEPT SELECT id FROM s2 ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(except.rows.length(), 1)
  assert_eq(r10_w302_as_int(except.rows[0][0]), 1)
  let chain = r10_w302_assert_all_levels(
    db0,
    db7,
    "SELECT id FROM s1 UNION ALL SELECT id FROM s2 UNION SELECT id FROM s3 ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(chain.rows.length(), 6)
  let mixed = r10_w302_assert_all_levels(
    db0,
    db7,
    "SELECT id FROM s1 UNION SELECT id FROM s2 INTERSECT SELECT id FROM s3 ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(mixed.rows.length(), 2)
  assert_eq(r10_w302_as_int(mixed.rows[0][0]), 1)
  assert_eq(r10_w302_as_int(mixed.rows[1][0]), 4)

  // Direct chain API: consecutive UNION ALL run, Union after UnionAll, and
  // stepwise combine_set_op_rows equivalence (order + hash stats).
  let a : Array[Array[@types.Value]] = [[Int(1)], [Int(2)], [Int(2)]]
  let b : Array[Array[@types.Value]] = [[Int(2)], [Int(3)], [Null]]
  let c : Array[Array[@types.Value]] = [[Int(3)], [Int(4)], [Null]]
  let d : Array[Array[@types.Value]] = [[Int(4)], [Int(5)]]
  let ops : Array[@sql.SetOpKind] = [
    @sql.SetOpKind::UnionAll,
    @sql.SetOpKind::UnionAll,
    @sql.SetOpKind::Union,
  ]
  let stats_chain = @types.ExecStats::new()
  let chained = @exec.execute_set_op_chain(
    [a.copy(), b.copy(), c.copy(), d.copy()],
    ops,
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
    @sql.SetOpKind::UnionAll,
    stats_pair,
  )
  let step3 = @exec.combine_set_op_rows(
    step2,
    d,
    @sql.SetOpKind::Union,
    stats_pair,
  )
  let rc : @types.QueryResult = {
    columns: ["x"],
    rows: chained,
    stats: stats_chain,
  }
  let rp : @types.QueryResult = {
    columns: ["x"],
    rows: step3,
    stats: stats_pair,
  }
  assert_true(@types.results_equiv(rc, rp, ordered=true))
  assert_eq(chained.length(), 6)
  assert_eq(stats_chain.hash_probes, stats_pair.hash_probes)
  assert_eq(stats_chain.hash_builds, stats_pair.hash_builds)

  // Consecutive UNION ops reuse the accumulated `seen` set (`fresh == false`).
  let stats_uu = @types.ExecStats::new()
  let uu = @exec.execute_set_op_chain(
    [a.copy(), b.copy(), c.copy()],
    [@sql.SetOpKind::Union, @sql.SetOpKind::Union],
    stats_uu,
  )
  assert_eq(uu.length(), 5)
  assert_eq(r10_w302_as_int(uu[0][0]), 1)
  assert_eq(r10_w302_as_int(uu[4][0]), 4)

  // Large UNION ALL: length equals the bounded sum of branch lengths.
  let big_a : Array[Array[@types.Value]] = []
  let big_b : Array[Array[@types.Value]] = []
  for i in 0..<400 {
    big_a.push([Int(i)])
    big_b.push([Int(i + 400)])
  }
  let stats_big = @types.ExecStats::new()
  let big = @exec.execute_set_op_chain(
    [big_a, big_b, big_a.copy()],
    [@sql.SetOpKind::UnionAll, @sql.SetOpKind::UnionAll],
    stats_big,
  )
  assert_eq(big.length(), 1200)
  assert_eq(@exec.set_op_total_len(400, 400), 800)
  assert_eq(@exec.set_op_total_len(800, 400), 1200)
  assert_eq(r10_w302_as_int(big[0][0]), 0)
  assert_eq(r10_w302_as_int(big[1199][0]), 399)

  // Empty sides and Intersect/Except edge cases.
  let empty : Array[Array[@types.Value]] = []
  let stats_empty = @types.ExecStats::new()
  assert_eq(
    @exec.execute_set_op_chain(
      [empty, a.copy()],
      [@sql.SetOpKind::Intersect],
      stats_empty,
    ).length(),
    0,
  )
  assert_eq(
    @exec.execute_set_op_chain(
      [a.copy(), empty],
      [@sql.SetOpKind::Except],
      stats_empty,
    ).length(),
    2,
  )
  assert_eq(
    @exec.execute_set_op_chain(
      [a.copy(), empty],
      [@sql.SetOpKind::Union],
      stats_empty,
    ).length(),
    2,
  )
}

///|
test "Round 10 W3-02: window partition/frame/rank/row_number runtime cross-check" {
  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db7 = @sqlopt.Database::new(level=O7_HolisticFusion)
  let script =
    #|CREATE TABLE w (id INT NOT NULL, grp TEXT, k INT, v INT);
    #|INSERT INTO w VALUES
    #|  (1, 'A', 10, 5),
    #|  (2, 'A', 10, 7),
    #|  (3, 'A', 20, 3),
    #|  (4, 'A', 30, NULL),
    #|  (5, 'B', 10, 100),
    #|  (6, 'B', 20, 200),
    #|  (7, NULL, 10, 1),
    #|  (8, NULL, 20, 2);
    #|ANALYZE;
  let _ = db0.exec_script(script)
  let _ = db7.exec_script(script)
  let rn = r10_w302_assert_all_levels(
    db0,
    db7,
    "SELECT id, ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k ASC, id ASC) AS rn FROM w ORDER BY id ASC",
    ordered=true,
  )
  let rn_expected : Array[Int32] = [1, 2, 3, 4, 1, 2, 1, 2]
  assert_eq(rn.rows.length(), 8)
  for i in 0..<8 {
    assert_eq(r10_w302_as_int(rn.rows[i][1]), rn_expected[i])
  }
  let rk = r10_w302_assert_all_levels(
    db0,
    db7,
    "SELECT id, RANK() OVER (PARTITION BY grp ORDER BY k ASC) AS rk FROM w ORDER BY id ASC",
    ordered=true,
  )
  let rk_expected : Array[Int32] = [1, 1, 3, 4, 1, 2, 1, 2]
  assert_eq(rk.rows.length(), 8)
  for i in 0..<8 {
    assert_eq(r10_w302_as_int(rk.rows[i][1]), rk_expected[i])
  }
  let sum = r10_w302_assert_all_levels(
    db0,
    db7,
    "SELECT id, SUM(v) OVER (PARTITION BY grp ORDER BY k ASC) AS s FROM w ORDER BY id ASC",
    ordered=true,
  )
  let sum_expected : Array[Int32] = [12, 12, 15, 15, 100, 300, 1, 3]
  assert_eq(sum.rows.length(), 8)
  for i in 0..<8 {
    assert_eq(r10_w302_as_int(sum.rows[i][1]), sum_expected[i])
  }
  let cnt = r10_w302_assert_all_levels(
    db0,
    db7,
    "SELECT id, COUNT(*) OVER (PARTITION BY grp ORDER BY k ASC) AS c FROM w ORDER BY id ASC",
    ordered=true,
  )
  let cnt_expected : Array[Int32] = [2, 2, 3, 4, 1, 2, 1, 2]
  assert_eq(cnt.rows.length(), 8)
  for i in 0..<8 {
    assert_eq(r10_w302_as_int(cnt.rows[i][1]), cnt_expected[i])
  }
  let desc = r10_w302_assert_all_levels(
    db0,
    db7,
    "SELECT id, ROW_NUMBER() OVER (ORDER BY k DESC, id ASC) AS rn FROM w ORDER BY id ASC",
    ordered=true,
  )
  let desc_expected : Array[Int32] = [5, 6, 2, 1, 7, 3, 8, 4]
  assert_eq(desc.rows.length(), 8)
  for i in 0..<8 {
    assert_eq(r10_w302_as_int(desc.rows[i][1]), desc_expected[i])
  }
  let no_order = r10_w302_assert_all_levels(
    db0,
    db7,
    "SELECT id, ROW_NUMBER() OVER (PARTITION BY grp) AS rn FROM w ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(no_order.rows.length(), 8)
  for i in 0..<8 {
    assert_eq(r10_w302_as_int(no_order.rows[i][1]), rn_expected[i])
  }
  let no_order_rank = r10_w302_assert_all_levels(
    db0,
    db7,
    "SELECT id, RANK() OVER (PARTITION BY grp) AS rk FROM w ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(no_order_rank.rows.length(), 8)
  for i in 0..<8 {
    assert_eq(r10_w302_as_int(no_order_rank.rows[i][1]), 1)
  }
  let empty = r10_w302_assert_all_levels(
    db0,
    db7,
    "SELECT id, ROW_NUMBER() OVER (ORDER BY id) AS rn FROM w WHERE id < 0",
    ordered=true,
  )
  assert_eq(empty.rows.length(), 0)
  let empty_rank = r10_w302_assert_all_levels(
    db0,
    db7,
    "SELECT id, RANK() OVER (PARTITION BY grp ORDER BY k) AS rk FROM w WHERE id < 0",
    ordered=true,
  )
  assert_eq(empty_rank.rows.length(), 0)
}
