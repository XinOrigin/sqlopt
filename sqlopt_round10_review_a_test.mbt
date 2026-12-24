///|
/// Round 10 (`R10-W4-01`, cross-review A): regression coverage for the SQL
/// surface fixes made during the review — multi-branch / compound-base
/// `WITH RECURSIVE`, recursive `LIMIT`/`OFFSET` with early termination,
/// numeric dedup in recursive `UNION`, error paths and catalog restoration,
/// `EXPLAIN WITH RECURSIVE` through `exec_script`, and `view` as an implicit
/// alias. Every successful query is checked for `O0 === ... === O8`
/// equivalence.

///|
test "Round 10 review A: recursive CTE multi-branch, compound base and numeric dedup" {
  let (db0, db7) = r10_sx_setup()
  let script = "CREATE TABLE c (x INT); INSERT INTO c VALUES (99);"
  let _ = db0.exec_script(script)
  let _ = db7.exec_script(script)

  // Multiple recursive terms in the recursive suffix.
  let r_multi = r10_sx_assert_equiv_all(
    db0,
    db7,
    (
      #|WITH RECURSIVE c(x) AS (
      #|  SELECT 1
      #|  UNION ALL SELECT x + 1 FROM c WHERE x < 3
      #|  UNION ALL SELECT x + 2 FROM c WHERE x < 3
      #|)
      #|SELECT x FROM c ORDER BY x ASC
    ),
    ordered=true,
  )
  assert_eq(r_multi.rows.length(), 5)
  let multi_expected = [1, 2, 3, 3, 4]
  for i in 0..<5 {
    assert_eq(r10_sx_as_int(r_multi.rows[i][0]), multi_expected[i])
  }

  // Multiple base branches before the first recursive reference.
  let r_base_multi = r10_sx_assert_equiv_all(
    db0,
    db7,
    (
      #|WITH RECURSIVE c(x) AS (
      #|  SELECT 1 UNION ALL SELECT 2
      #|  UNION ALL SELECT x + 1 FROM c WHERE x < 4
      #|)
      #|SELECT x FROM c ORDER BY x ASC
    ),
    ordered=true,
  )
  assert_eq(r_base_multi.rows.length(), 7)
  let base_multi_expected = [1, 2, 2, 3, 3, 4, 4]
  for i in 0..<7 {
    assert_eq(r10_sx_as_int(r_base_multi.rows[i][0]), base_multi_expected[i])
  }

  // Mixed UNION and UNION ALL: UNION dedups the whole recursive result.
  let r_mixed = r10_sx_assert_equiv_all(
    db0,
    db7,
    (
      #|WITH RECURSIVE c(x) AS (
      #|  SELECT 1 UNION ALL SELECT 2
      #|  UNION SELECT x + 1 FROM c WHERE x < 4
      #|)
      #|SELECT x FROM c ORDER BY x ASC
    ),
    ordered=true,
  )
  assert_eq(r_mixed.rows.length(), 4)
  for i in 0..<4 {
    assert_eq(r10_sx_as_int(r_mixed.rows[i][0]), i + 1)
  }

  // Compound base with INTERSECT / EXCEPT before the recursive suffix.
  let r_intersect_base = r10_sx_assert_equiv_all(
    db0,
    db7,
    (
      #|WITH RECURSIVE c(x) AS (
      #|  SELECT 1 INTERSECT SELECT 1
      #|  UNION ALL SELECT x + 1 FROM c WHERE x < 3
      #|)
      #|SELECT x FROM c ORDER BY x ASC
    ),
    ordered=true,
  )
  assert_eq(r_intersect_base.rows.length(), 3)
  for i in 0..<3 {
    assert_eq(r10_sx_as_int(r_intersect_base.rows[i][0]), i + 1)
  }

  let r_except_base = r10_sx_assert_equiv_all(
    db0,
    db7,
    (
      #|WITH RECURSIVE c(x) AS (
      #|  SELECT 1 EXCEPT SELECT 2
      #|  UNION ALL SELECT x + 1 FROM c WHERE x < 3
      #|)
      #|SELECT x FROM c ORDER BY x ASC
    ),
    ordered=true,
  )
  assert_eq(r_except_base.rows.length(), 3)
  for i in 0..<3 {
    assert_eq(r10_sx_as_int(r_except_base.rows[i][0]), i + 1)
  }

  // Non-self-referencing CTE with a compound body executes the full query once.
  let r_plain_intersect = r10_sx_assert_equiv_all(
    db0,
    db7,
    "WITH RECURSIVE c(x) AS (SELECT 1 INTERSECT SELECT 1) SELECT x FROM c",
    ordered=true,
  )
  assert_eq(r_plain_intersect.rows.length(), 1)
  assert_eq(r10_sx_as_int(r_plain_intersect.rows[0][0]), 1)

  let r_plain_except = r10_sx_assert_equiv_all(
    db0,
    db7,
    "WITH RECURSIVE c(x) AS (SELECT 1 EXCEPT SELECT 2) SELECT x FROM c",
    ordered=true,
  )
  assert_eq(r_plain_except.rows.length(), 1)
  assert_eq(r10_sx_as_int(r_plain_except.rows[0][0]), 1)

  // Int and Float values that compare equal dedup under UNION and terminate.
  let r_num_dedup = r10_sx_assert_equiv_all(
    db0,
    db7,
    "WITH RECURSIVE c(x) AS (SELECT 1 UNION SELECT 1.0 FROM c WHERE x = 1) SELECT x FROM c",
    ordered=true,
  )
  assert_eq(r_num_dedup.rows.length(), 1)
  assert_eq(r10_sx_as_int(r_num_dedup.rows[0][0]), 1)

  let r_num_dedup2 = r10_sx_assert_equiv_all(
    db0,
    db7,
    "WITH RECURSIVE c(x) AS (SELECT 1 UNION SELECT 1.0 FROM c WHERE x < 2) SELECT x FROM c",
    ordered=true,
  )
  assert_eq(r_num_dedup2.rows.length(), 1)
  assert_eq(r10_sx_as_int(r_num_dedup2.rows[0][0]), 1)

  // LIMIT / OFFSET on a multi-term recursive CTE.
  let r_multi_limit = r10_sx_assert_equiv_all(
    db0,
    db7,
    (
      #|WITH RECURSIVE c(x) AS (
      #|  SELECT 1
      #|  UNION ALL SELECT x + 1 FROM c WHERE x < 3
      #|  UNION ALL SELECT x + 2 FROM c WHERE x < 3
      #|  LIMIT 4
      #|)
      #|SELECT x FROM c
    ),
    ordered=true,
  )
  assert_eq(r_multi_limit.rows.length(), 4)
  let multi_limit_expected = [1, 2, 3, 3]
  for i in 0..<4 {
    assert_eq(r10_sx_as_int(r_multi_limit.rows[i][0]), multi_limit_expected[i])
  }

  let r_multi_offset = r10_sx_assert_equiv_all(
    db0,
    db7,
    (
      #|WITH RECURSIVE c(x) AS (
      #|  SELECT 1
      #|  UNION ALL SELECT x + 1 FROM c WHERE x < 3
      #|  UNION ALL SELECT x + 2 FROM c WHERE x < 3
      #|  LIMIT 4 OFFSET 1
      #|)
      #|SELECT x FROM c
    ),
    ordered=true,
  )
  assert_eq(r_multi_offset.rows.length(), 4)
  let multi_offset_expected = [2, 3, 3, 4]
  for i in 0..<4 {
    assert_eq(
      r10_sx_as_int(r_multi_offset.rows[i][0]),
      multi_offset_expected[i],
    )
  }
}

///|
test "Round 10 review A: recursive CTE LIMIT/OFFSET and early termination" {
  let (db0, db7) = r10_sx_setup()
  let script = "CREATE TABLE c (x INT); INSERT INTO c VALUES (99);"
  let _ = db0.exec_script(script)
  let _ = db7.exec_script(script)

  let r_limit = r10_sx_assert_equiv_all(
    db0,
    db7,
    (
      #|WITH RECURSIVE c(x) AS (
      #|  SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 5 LIMIT 2
      #|)
      #|SELECT x FROM c
    ),
    ordered=true,
  )
  assert_eq(r_limit.rows.length(), 2)
  assert_eq(r10_sx_as_int(r_limit.rows[0][0]), 1)
  assert_eq(r10_sx_as_int(r_limit.rows[1][0]), 2)

  let r_limit_offset = r10_sx_assert_equiv_all(
    db0,
    db7,
    (
      #|WITH RECURSIVE c(x) AS (
      #|  SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 5 LIMIT 2 OFFSET 1
      #|)
      #|SELECT x FROM c
    ),
    ordered=true,
  )
  assert_eq(r_limit_offset.rows.length(), 2)
  assert_eq(r10_sx_as_int(r_limit_offset.rows[0][0]), 2)
  assert_eq(r10_sx_as_int(r_limit_offset.rows[1][0]), 3)

  // Negative LIMIT means unlimited; negative OFFSET is treated as zero.
  let r_neg_limit = r10_sx_assert_equiv_all(
    db0,
    db7,
    (
      #|WITH RECURSIVE c(x) AS (
      #|  SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 5 LIMIT -1 OFFSET 2
      #|)
      #|SELECT x FROM c
    ),
    ordered=true,
  )
  assert_eq(r_neg_limit.rows.length(), 3)
  assert_eq(r10_sx_as_int(r_neg_limit.rows[0][0]), 3)
  assert_eq(r10_sx_as_int(r_neg_limit.rows[2][0]), 5)

  let r_neg_offset = r10_sx_assert_equiv_all(
    db0,
    db7,
    (
      #|WITH RECURSIVE c(x) AS (
      #|  SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 5 LIMIT 2 OFFSET -1
      #|)
      #|SELECT x FROM c
    ),
    ordered=true,
  )
  assert_eq(r_neg_offset.rows.length(), 2)
  assert_eq(r10_sx_as_int(r_neg_offset.rows[0][0]), 1)
  assert_eq(r10_sx_as_int(r_neg_offset.rows[1][0]), 2)

  let r_limit_zero = r10_sx_assert_equiv_all(
    db0,
    db7,
    (
      #|WITH RECURSIVE c(x) AS (
      #|  SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 5 LIMIT 0
      #|)
      #|SELECT x FROM c
    ),
    ordered=true,
  )
  assert_eq(r_limit_zero.rows.length(), 0)

  let r_offset_past_end = r10_sx_assert_equiv_all(
    db0,
    db7,
    (
      #|WITH RECURSIVE c(x) AS (
      #|  SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 5 LIMIT 2 OFFSET 99
      #|)
      #|SELECT x FROM c
    ),
    ordered=true,
  )
  assert_eq(r_offset_past_end.rows.length(), 0)

  // LIMIT terminates an otherwise unbounded recursion.
  let r_infinite_limit = r10_sx_assert_equiv_all(
    db0,
    db7,
    (
      #|WITH RECURSIVE c(x) AS (
      #|  SELECT 1 UNION ALL SELECT x + 1 FROM c LIMIT 3
      #|)
      #|SELECT x FROM c
    ),
    ordered=true,
  )
  assert_eq(r_infinite_limit.rows.length(), 3)
  for i in 0..<3 {
    assert_eq(r10_sx_as_int(r_infinite_limit.rows[i][0]), i + 1)
  }

  let r_infinite_offset = r10_sx_assert_equiv_all(
    db0,
    db7,
    (
      #|WITH RECURSIVE c(x) AS (
      #|  SELECT 1 UNION ALL SELECT x + 1 FROM c LIMIT 3 OFFSET 1
      #|)
      #|SELECT x FROM c
    ),
    ordered=true,
  )
  assert_eq(r_infinite_offset.rows.length(), 3)
  for i in 0..<3 {
    assert_eq(r10_sx_as_int(r_infinite_offset.rows[i][0]), i + 2)
  }

  let r_infinite_zero = r10_sx_assert_equiv_all(
    db0,
    db7,
    (
      #|WITH RECURSIVE c(x) AS (
      #|  SELECT 1 UNION ALL SELECT x + 1 FROM c LIMIT 0
      #|)
      #|SELECT x FROM c
    ),
    ordered=true,
  )
  assert_eq(r_infinite_zero.rows.length(), 0)
}

///|
test "Round 10 review A: recursive CTE error paths and catalog restoration" {
  let db = @sqlopt.Database::new(level=O7_HolisticFusion)
  let _ = db.exec_script(
    "CREATE TABLE c (x INT); INSERT INTO c VALUES (99);" +
    "CREATE TABLE t (x INT); INSERT INTO t VALUES (1);" +
    "CREATE VIEW v AS SELECT x FROM t;",
  )

  // A recursive suffix term must reference the recursive table.
  let err_non_ref = r10_sx_err(() => {
    let _ = db.query(
      "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 3 UNION ALL SELECT 99) SELECT x FROM c",
    )
  })
  assert_eq(
    err_non_ref, "BindError: Recursive CTE term must reference the recursive table: c",
  )

  // Operators between recursive terms must be UNION ALL.
  let err_non_union_all = r10_sx_err(() => {
    let _ = db.query(
      "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 3 UNION SELECT x + 2 FROM c WHERE x < 3) SELECT x FROM c",
    )
  })
  assert_eq(
    err_non_union_all, "BindError: Recursive CTE only supports UNION ALL between recursive terms: c",
  )

  // INTERSECT / EXCEPT cannot introduce the recursive suffix.
  let err_intersect_rec = r10_sx_err(() => {
    let _ = db.query(
      "WITH RECURSIVE c(x) AS (SELECT 1 INTERSECT SELECT x + 1 FROM c WHERE x < 3) SELECT x FROM c",
    )
  })
  assert_eq(
    err_intersect_rec, "BindError: Recursive CTE only supports UNION and UNION ALL: c",
  )

  let err_except_rec = r10_sx_err(() => {
    let _ = db.query(
      "WITH RECURSIVE c(x) AS (SELECT 1 EXCEPT SELECT x + 1 FROM c WHERE x < 3) SELECT x FROM c",
    )
  })
  assert_eq(
    err_except_rec, "BindError: Recursive CTE only supports UNION and UNION ALL: c",
  )

  // A base branch referencing the CTE is a circular reference.
  let err_circular = r10_sx_err(() => {
    let _ = db.query(
      "WITH RECURSIVE c(x) AS (SELECT x FROM c UNION ALL SELECT x + 1 FROM c WHERE x < 101) SELECT x FROM c",
    )
  })
  assert_eq(err_circular, "BindError: Circular CTE reference: c")

  // The base table `c` survives every failed recursive binding/execution.
  let r_c = db.query("SELECT x FROM c")
  assert_eq(r_c.rows.length(), 1)
  assert_eq(r10_sx_as_int(r_c.rows[0][0]), 99)

  // Iteration-limit failure restores the shadowed base table.
  let err_iter = r10_sx_err(() => {
    let _ = db.query(
      "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c) SELECT x FROM c",
    )
  })
  assert_eq(err_iter, "ExecError: Recursive CTE iteration limit exceeded: c")
  let r_c_after = db.query("SELECT x FROM c")
  assert_eq(r_c_after.rows.length(), 1)
  assert_eq(r10_sx_as_int(r_c_after.rows[0][0]), 99)

  // Iteration-limit failure restores a shadowed view.
  let err_view_iter = r10_sx_err(() => {
    let _ = db.query(
      "WITH RECURSIVE v(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM v) SELECT x FROM v",
    )
  })
  assert_eq(
    err_view_iter, "ExecError: Recursive CTE iteration limit exceeded: v",
  )
  let r_v_after = db.query("SELECT x FROM v")
  assert_eq(r_v_after.rows.length(), 1)
  assert_eq(r10_sx_as_int(r_v_after.rows[0][0]), 1)

  // Row-limit failure also restores the base table.
  let err_rows = r10_sx_err(() => {
    let _ = db.query(
      "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c UNION ALL SELECT x + 2 FROM c) SELECT COUNT(*) FROM c",
    )
  })
  assert_eq(err_rows, "ExecError: Recursive CTE row limit exceeded: c")
  let r_c_after_rows = db.query("SELECT x FROM c")
  assert_eq(r_c_after_rows.rows.length(), 1)
  assert_eq(r10_sx_as_int(r_c_after_rows.rows[0][0]), 99)
}

///|
test "Round 10 review A: EXPLAIN WITH RECURSIVE via exec_script and view implicit alias" {
  let db = @sqlopt.Database::new(level=O7_HolisticFusion)
  let _ = db.exec_script("CREATE TABLE t (x INT); INSERT INTO t VALUES (1);")

  // exec_script EXPLAIN / EXPLAIN ANALYZE must bind recursive CTEs.
  let rec_q = "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 3) SELECT x FROM c ORDER BY x ASC"
  match db.exec_script("EXPLAIN " + rec_q + ";") {
    Some(r) => {
      assert_eq(r.columns.length(), 1)
      assert_eq(r.columns[0], "plan")
      assert_eq(r.rows.length(), 1)
      match r.rows[0][0] {
        Str(text) => {
          assert_true(text.contains("Optimization Level: O7_HolisticFusion"))
          assert_true(text.contains("--- Logical Plan ---"))
        }
        _ => fail("Expected plan text")
      }
    }
    None => fail("Expected EXPLAIN result")
  }
  match db.exec_script("EXPLAIN ANALYZE " + rec_q + ";") {
    Some(r) =>
      match r.rows[0][0] {
        Str(text) => assert_true(text.contains("output_rows=3"))
        _ => fail("Expected plan text")
      }
    None => fail("Expected EXPLAIN ANALYZE result")
  }

  // `view` is accepted as an implicit alias (v1.4.0 / SQLite compatibility).
  let r_view_col = db.query("SELECT 1 view")
  assert_eq(r_view_col.columns[0], "view")
  assert_eq(r10_sx_as_int(r_view_col.rows[0][0]), 1)

  let r_view_multi = db.query("SELECT 1 view, 2")
  assert_eq(r_view_multi.columns[0], "view")
  assert_eq(r_view_multi.columns[1], "2")
  assert_eq(r10_sx_as_int(r_view_multi.rows[0][1]), 2)

  let r_view_from = db.query("SELECT view.x FROM (SELECT x FROM t) view")
  assert_eq(r_view_from.columns[0], "x")
  assert_eq(r10_sx_as_int(r_view_from.rows[0][0]), 1)

  let r_view_table = db.query("SELECT * FROM t view")
  assert_eq(r_view_table.columns[0], "x")
  assert_eq(r10_sx_as_int(r_view_table.rows[0][0]), 1)

  let r_view_qualified = db.query("SELECT view.x FROM t view")
  assert_eq(r_view_qualified.columns[0], "x")
  assert_eq(r10_sx_as_int(r_view_qualified.rows[0][0]), 1)

  let r_view_order = db.query("SELECT 1 view ORDER BY view")
  assert_eq(r_view_order.columns[0], "view")
  assert_eq(r10_sx_as_int(r_view_order.rows[0][0]), 1)

  let r_view_as = db.query("SELECT 1 AS view")
  assert_eq(r_view_as.columns[0], "view")
  assert_eq(r10_sx_as_int(r_view_as.rows[0][0]), 1)
}
