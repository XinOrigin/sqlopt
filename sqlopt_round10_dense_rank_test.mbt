///|
test "DENSE_RANK counts peer groups while RANK counts preceding rows" {
  let db = r10w_setup()
  let sql =
    #|SELECT id, DENSE_RANK() OVER (PARTITION BY grp ORDER BY k) AS dr,
    #|  RANK() OVER (PARTITION BY grp ORDER BY k) AS rk
    #|FROM adv_win ORDER BY id
  let result = r10w_assert_equiv_all(db, sql, ordered=true)
  assert_eq(result.rows.map(row => r10w_as_int(row[1])), [
    1, 1, 2, 3, 1, 2, 1, 2,
  ])
  assert_eq(result.rows.map(row => r10w_as_int(row[2])), [
    1, 1, 3, 4, 1, 2, 1, 2,
  ])
}

///|
test "DENSE_RANK uses function-specific diagnostics and remains an identifier" {
  assert_eq(
    r10w_parse_err("SELECT DENSE_RANK(1) OVER () FROM t"),
    "ParseError: DENSE_RANK takes no arguments",
  )
  assert_eq(
    r10w_parse_err("SELECT DENSE_RANK() FROM t"),
    "ParseError: DENSE_RANK requires an OVER clause",
  )
  assert_eq(
    r10w_first_proj_expr("SELECT dense_rank FROM t").format(),
    "dense_rank",
  )
  let expr = r10w_first_proj_expr(
    "SELECT dense_rank() OVER (ORDER BY k) FROM t",
  )
  assert_eq(expr.format(), "DENSE_RANK() OVER (ORDER BY k ASC)")
}

///|
test "DENSE_RANK respects all sort keys, NULL ordering and unordered peers" {
  let db = r10w_setup()
  let sql =
    #|SELECT id,
    #|  DENSE_RANK() OVER (PARTITION BY grp ORDER BY k) AS up,
    #|  DENSE_RANK() OVER (PARTITION BY grp ORDER BY k DESC) AS down,
    #|  DENSE_RANK() OVER (ORDER BY grp, k DESC) AS both_keys,
    #|  DENSE_RANK() OVER (PARTITION BY grp) AS unordered,
    #|  DENSE_RANK() OVER () AS global_rank
    #|FROM adv_win_null ORDER BY id
  let r = r10w_assert_equiv_all(db, sql, ordered=true)
  assert_eq(r.rows.map(row => r10w_as_int(row[1])), [1, 3, 2, 3, 1])
  assert_eq(r.rows.map(row => r10w_as_int(row[2])), [3, 1, 2, 1, 1])
  assert_eq(r.rows.map(row => r10w_as_int(row[3])), [3, 1, 2, 1, 4])
  for row in r.rows {
    assert_eq(r10w_as_int(row[4]), 1)
    assert_eq(r10w_as_int(row[5]), 1)
  }
  let empty = r10w_assert_equiv_all(
    db,
    "SELECT DENSE_RANK() OVER (ORDER BY id) AS dr FROM adv_empty",
    ordered=false,
  )
  assert_eq(empty.rows.length(), 0)
  assert_eq(empty.columns, ["dr"])
}

///|
test "DENSE_RANK composes with CTEs, derived tables, DISTINCT and paging" {
  let db = r10w_setup()
  let sql =
    #|WITH scores AS (SELECT k FROM adv_win WHERE grp = 'A')
    #|SELECT DISTINCT dr FROM (
    #|  SELECT DENSE_RANK() OVER (ORDER BY k) AS dr FROM scores
    #|) ranked ORDER BY dr LIMIT 2 OFFSET 1
  let r = r10w_assert_equiv_all(db, sql, ordered=true)
  assert_eq(r.rows.map(row => r10w_as_int(row[0])), [2, 3])
  let direct =
    #|SELECT id FROM adv_win WHERE grp = 'A'
    #|ORDER BY DENSE_RANK() OVER (ORDER BY k) DESC, id LIMIT 3
  let by_expr = r10w_assert_equiv_all(db, direct, ordered=true)
  assert_eq(by_expr.rows.map(row => r10w_as_int(row[0])), [4, 3, 1])
  let alias_sql =
    #|SELECT id, DENSE_RANK() OVER (ORDER BY k) AS dr FROM adv_win WHERE grp = 'A'
    #|ORDER BY dr DESC, id LIMIT 3
  let by_alias = r10w_assert_equiv_all(db, alias_sql, ordered=true)
  assert_eq(by_alias.rows.map(row => r10w_as_int(row[0])), [4, 3, 1])
  assert_eq(by_alias.rows.map(row => r10w_as_int(row[1])), [3, 2, 1])
}
