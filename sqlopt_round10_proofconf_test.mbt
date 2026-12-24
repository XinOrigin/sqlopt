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
