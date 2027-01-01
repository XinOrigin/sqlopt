///|
test "ROWS clips the preceding and following row at partition boundaries" {
  let db = r10w_setup()
  let result = r10w_assert_equiv_all(
    db,
    "SELECT id, SUM(v) OVER (PARTITION BY grp ORDER BY id ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) AS s FROM adv_win ORDER BY id",
    ordered=true,
  )
  let expected = [12, 15, 10, 3, 300, 300, 3, 3]
  assert_eq(result.rows.length(), expected.length())
  for i, sum in expected {
    assert_eq(r10w_as_int(result.rows[i][0]), i + 1)
    assert_eq(r10w_as_int(result.rows[i][1]), sum)
  }
}

///|
test "ROWS distinguishes peers by position and deduplicates only identical frames" {
  let db = r10w_setup()
  let sql =
    #|SELECT id,
    #|  SUM(v) OVER (ORDER BY k ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING),
    #|  SUM(v) OVER (ORDER BY k ROWS CURRENT ROW),
    #|  SUM(v) OVER (ORDER BY k ROWS UNBOUNDED PRECEDING),
    #|  SUM(v) OVER (ORDER BY k ROWS BETWEEN CURRENT ROW AND CURRENT ROW)
    #|FROM adv_win ORDER BY id
  let result = r10w_assert_equiv_all(db, sql, ordered=true)
  let adjacent = [12, 112, 204, 2, 108, 205, 104, 202]
  let running = [5, 12, 116, 318, 112, 316, 113, 318]
  for i, row in result.rows {
    assert_eq(r10w_as_int(row[1]), adjacent[i])
    assert_true(@types.exact_key_equiv(row[2], row[4]))
    assert_eq(r10w_as_int(row[3]), running[i])
  }
  assert_true(result.rows[3][2] is Null)
  assert_eq(r10w_as_int(result.rows[1][2]), 7)
  let plan = db.explain(sql, level=O8_CompiledPipeline)
  assert_true(plan.contains("WindowExec(specs=3)"))
  assert_eq(
    r10w_first_proj_expr("SELECT COUNT(*) OVER (rows +2 preceding)").format(),
    "COUNT(*) OVER (ROWS BETWEEN 2 PRECEDING AND CURRENT ROW)",
  )
}

///|
test "ROWS handles NULL arguments, empty frames, reverse order and no order" {
  let db = r10w_setup()
  let sql =
    #|SELECT id,
    #|  SUM(v) OVER (PARTITION BY grp ORDER BY id DESC ROWS BETWEEN 1 FOLLOWING AND UNBOUNDED FOLLOWING),
    #|  AVG(f) OVER (PARTITION BY grp ORDER BY id DESC ROWS BETWEEN 1 FOLLOWING AND UNBOUNDED FOLLOWING),
    #|  COUNT(*) OVER (PARTITION BY grp ROWS BETWEEN 2 PRECEDING AND 1 PRECEDING),
    #|  COUNT(*) OVER (ROWS BETWEEN 2147483647 PRECEDING AND 2147483647 FOLLOWING),
    #|  COUNT(v) OVER (ORDER BY id ROWS BETWEEN 1 PRECEDING AND 2 PRECEDING),
    #|  SUM(v) OVER (ORDER BY id ROWS BETWEEN 2 FOLLOWING AND 1 FOLLOWING),
    #|  COUNT(v) OVER (ORDER BY id ROWS BETWEEN CURRENT ROW AND 1 FOLLOWING)
    #|FROM adv_win ORDER BY id
  let result = r10w_assert_equiv_all(db, sql, ordered=true)
  let previous = [0, 1, 2, 2, 0, 1, 0, 1]
  let non_null = [2, 2, 1, 1, 2, 2, 2, 1]
  for i, row in result.rows {
    if previous[i] == 0 {
      assert_true(row[1] is Null && row[2] is Null)
    }
    assert_eq(r10w_as_int(row[3]), previous[i])
    assert_eq(r10w_as_int(row[4]), 8)
    assert_eq(r10w_as_int(row[5]), 0)
    assert_true(row[6] is Null)
    assert_eq(r10w_as_int(row[7]), non_null[i])
  }
  assert_eq(r10w_as_int(result.rows[3][1]), 15)
  assert_eq(r10w_as_float(result.rows[3][2]), 8.0 / 3.0)
  let empty = r10w_assert_equiv_all(
    db,
    "SELECT SUM(v) OVER (ROWS CURRENT ROW) FROM adv_empty",
    ordered=true,
  )
  assert_eq(empty.rows.length(), 0)
}

///|
test "ROWS rejects malformed bounds and explicit frames on ranking functions" {
  let db = r10w_setup()
  for
    (clause, detail) in [
      ("-1 PRECEDING", "non-negative integer"),
      ("0.5 PRECEDING", "non-negative integer"),
      ("id PRECEDING", "non-negative integer"),
      ("UNBOUNDED FOLLOWING", "cannot start"),
      ("BETWEEN 1 PRECEDING AND UNBOUNDED PRECEDING", "cannot end"),
      ("BETWEEN CURRENT ROW AND 0 PRECEDING", "boundary order"),
      ("BETWEEN 1 FOLLOWING AND CURRENT ROW", "boundary order"),
      ("BETWEEN 1 FOLLOWING AND 1 PRECEDING", "boundary order"),
      ("BETWEEN CURRENT ROW", "Expected AND"),
      ("CURRENT", "Expected ROW"),
      ("1", "PRECEDING or FOLLOWING"),
    ] {
    let err = r10w_parse_err(
      "SELECT SUM(v) OVER (ORDER BY k ROWS " + clause + ") FROM adv_win",
    )
    assert_true(err.contains(detail))
  }
  for name in ["ROW_NUMBER", "RANK", "DENSE_RANK"] {
    let sql = "SELECT " +
      name +
      "() OVER (ORDER BY k ROWS CURRENT ROW) FROM adv_win"
    assert_eq(
      r10w_query_err(db, sql),
      "BindError: " + name + " does not support an explicit window frame",
    )
  }
}

///|
test "verified ROWS clipping and empty frame normalization cover Int32 extremes" {
  let max = 2147483647
  assert_eq(@verified.window_rows_boundary(0, -max, max), 0)
  assert_eq(@verified.window_rows_boundary(max, max, max), max)
  assert_eq(@verified.window_rows_boundary(max, -max, max), 0)
  assert_eq(@verified.window_rows_boundary(3, 4, 9), 7)
  assert_eq(@verified.window_exclusive_end(4, 0, 5), 4)
  assert_eq(@verified.window_exclusive_end(0, max, max), max)
  assert_eq(@verified.window_exclusive_end(0, 0, 0), 0)
}

///|
test "RANGE uses key distance, reverses offsets for DESC and includes boundary peers" {
  let db = r10w_setup()
  let sql =
    #|SELECT id,
    #|  SUM(v) OVER (ORDER BY k RANGE BETWEEN 10 PRECEDING AND CURRENT ROW),
    #|  SUM(v) OVER (ORDER BY k DESC RANGE BETWEEN 9 PRECEDING AND 10 FOLLOWING),
    #|  COUNT(*) OVER (ORDER BY k RANGE BETWEEN 10 FOLLOWING AND 10 FOLLOWING),
    #|  COUNT(*) OVER (ORDER BY k DESC RANGE BETWEEN 10 PRECEDING AND 0 FOLLOWING),
    #|  COUNT(*) OVER (ORDER BY k RANGE BETWEEN 1 PRECEDING AND 2 PRECEDING)
    #|FROM adv_win ORDER BY id
  let result = r10w_assert_equiv_all(db, sql, ordered=true)
  let sums = [113, 113, 318, 205, 113, 318, 113, 318]
  let ahead = [3, 3, 1, 0, 3, 1, 3, 1]
  let descending = [7, 7, 4, 1, 7, 4, 7, 4]
  for i, row in result.rows {
    assert_eq(r10w_as_int(row[1]), sums[i])
    assert_eq(r10w_as_int(row[2]), sums[i])
    assert_eq(r10w_as_int(row[3]), ahead[i])
    assert_eq(r10w_as_int(row[4]), descending[i])
    assert_eq(r10w_as_int(row[5]), 0)
  }
}

///|
test "RANGE supports fractional offsets and treats TEXT and NULL keys as peer groups" {
  let db = r10w_setup()
  let sql =
    #|SELECT id,
    #|  SUM(v) OVER (PARTITION BY grp ORDER BY f RANGE BETWEEN 1.5 PRECEDING AND 1 FOLLOWING),
    #|  COUNT(*) OVER (ORDER BY grp RANGE BETWEEN 2 PRECEDING AND 1 FOLLOWING),
    #|  COUNT(*) OVER (ORDER BY grp DESC RANGE BETWEEN 1 FOLLOWING AND 1 FOLLOWING)
    #|FROM adv_win ORDER BY id
  let result = r10w_assert_equiv_all(db, sql, ordered=true)
  let sums : Array[@types.Value] = [
    Int(12),
    Int(12),
    Int(10),
    Null,
    Int(100),
    Int(200),
    Int(3),
    Int(3),
  ]
  for i, row in result.rows {
    assert_true(@types.exact_key_equiv(row[1], sums[i]))
    assert_eq(r10w_as_int(row[2]), if i < 4 { 4 } else { 2 })
    assert_eq(r10w_as_int(row[3]), r10w_as_int(row[2]))
  }
  let nullable =
    #|SELECT id,
    #|  COUNT(*) OVER (ORDER BY k DESC RANGE BETWEEN CURRENT ROW AND 10 FOLLOWING),
    #|  COUNT(*) OVER (ORDER BY k RANGE BETWEEN 10 PRECEDING AND UNBOUNDED FOLLOWING)
    #|FROM adv_win_null ORDER BY id
  let cols = r10w_assert_equiv_all(db, nullable, ordered=true)
  let desc = [2, 2, 3, 2, 2]
  let asc = [5, 2, 5, 2, 5]
  for i, row in cols.rows {
    assert_eq(r10w_as_int(row[1]), desc[i])
    assert_eq(r10w_as_int(row[2]), asc[i])
  }
}

///|
test "RANGE supports composite peers and implicit whole partitions without offsets" {
  let db = r10w_setup()
  let sql =
    #|SELECT id,
    #|  SUM(v) OVER (ORDER BY k),
    #|  SUM(v) OVER (ORDER BY k RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW),
    #|  COUNT(*) OVER (ORDER BY k, grp RANGE BETWEEN CURRENT ROW AND CURRENT ROW),
    #|  COUNT(*) OVER (RANGE CURRENT ROW),
    #|  COUNT(*) OVER (ORDER BY k ROWS CURRENT ROW),
    #|  COUNT(*) OVER (ORDER BY k RANGE CURRENT ROW)
    #|FROM adv_win ORDER BY id
  let result = r10w_assert_equiv_all(db, sql, ordered=true)
  let peers = [4, 4, 3, 1, 4, 3, 4, 3]
  for i, row in result.rows {
    assert_eq(r10w_as_int(row[1]), r10w_as_int(row[2]))
    assert_eq(r10w_as_int(row[3]), if i < 2 { 2 } else { 1 })
    assert_eq(r10w_as_int(row[4]), 8)
    assert_eq(r10w_as_int(row[5]), 1)
    assert_eq(r10w_as_int(row[6]), peers[i])
  }
  let expr = r10w_first_proj_expr(
    "SELECT AVG(f) OVER (order by k desc range 2.5 preceding)",
  )
  assert_eq(
    expr.format(),
    "AVG(f) OVER (ORDER BY k DESC RANGE BETWEEN 2.5 PRECEDING AND CURRENT ROW)",
  )
}

///|
test "RANGE offset bounds require exactly one ordering expression and a finite number" {
  let db = r10w_setup()
  for
    clause in [
      "RANGE 1 PRECEDING", "ORDER BY k, id RANGE BETWEEN CURRENT ROW AND 0 FOLLOWING",
    ] {
    let sql = "SELECT SUM(v) OVER (" + clause + ") FROM adv_win"
    assert_eq(
      r10w_query_err(db, sql),
      "BindError: RANGE with an offset requires exactly one ORDER BY expression",
    )
  }
  for offset in ["-1", "'1'", "id"] {
    let sql = "SELECT SUM(v) OVER (ORDER BY k RANGE " +
      offset +
      " PRECEDING) FROM adv_win"
    assert_true(r10w_parse_err(sql).contains("non-negative numeric literal"))
  }
  assert_true(
    r10w_query_err(db, "SELECT RANK() OVER (RANGE CURRENT ROW) FROM adv_win").contains(
      "explicit window frame",
    ),
  )
}

///|
test "RANGE rounds on the same side of a decimal offset as SQLite" {
  let db = @sqlopt.Database::new()
  let _ = db.exec_script(
    "CREATE TABLE ticks (id INT, k FLOAT); INSERT INTO ticks VALUES (1,0.1),(2,0.2),(3,0.3),(4,0.4);",
  )
  let sql =
    #|SELECT id,
    #|  COUNT(*) OVER (ORDER BY k RANGE 0.1 PRECEDING),
    #|  COUNT(*) OVER (ORDER BY k DESC RANGE 0.1 PRECEDING),
    #|  COUNT(*) OVER (ORDER BY k RANGE BETWEEN 0.1 PRECEDING AND 0.1 PRECEDING),
    #|  COUNT(*) OVER (ORDER BY k RANGE BETWEEN 0.1 FOLLOWING AND 0.1 FOLLOWING),
    #|  COUNT(*) OVER (ORDER BY k DESC RANGE BETWEEN 0.1 PRECEDING AND 0.1 PRECEDING),
    #|  COUNT(*) OVER (ORDER BY k DESC RANGE BETWEEN 0.1 FOLLOWING AND 0.1 FOLLOWING)
    #|FROM ticks ORDER BY id
  let result = r10w_assert_equiv_all(db, sql, ordered=true)
  assert_eq(result.rows.map(row => row.map(r10w_as_int)), [
    [1, 1, 2, 0, 1, 1, 0],
    [2, 2, 2, 1, 0, 0, 1],
    [3, 2, 2, 0, 1, 1, 0],
    [4, 2, 1, 1, 0, 0, 1],
  ])
}

///|
test "ROWS clips large FOLLOWING bounds even when the frame starts after this row" {
  let db = r10w_setup()
  let sql =
    #|SELECT id,
    #|  COUNT(*) OVER (ORDER BY id ROWS BETWEEN 0 FOLLOWING AND 2147483647 FOLLOWING),
    #|  COUNT(*) OVER (ORDER BY id ROWS BETWEEN 1 FOLLOWING AND 2147483647 FOLLOWING),
    #|  COUNT(*) OVER (ORDER BY id DESC ROWS BETWEEN 2 FOLLOWING AND 2147483647 FOLLOWING)
    #|FROM adv_win ORDER BY id
  let result = r10w_assert_equiv_all(db, sql, ordered=true)
  for i, row in result.rows {
    assert_eq(r10w_as_int(row[1]), 8 - i)
    assert_eq(r10w_as_int(row[2]), 7 - i)
    assert_eq(r10w_as_int(row[3]), if i < 2 { 0 } else { i - 1 })
  }
}
