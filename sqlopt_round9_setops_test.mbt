///|
/// Round 9 (`C18`): SQL set operations (`UNION [ALL]`, `INTERSECT`, `EXCEPT`)
/// with compound `ORDER BY` / `LIMIT` / `OFFSET`, NULL-equals-NULL hash
/// semantics, and bit-exact `O0 === ... === O7` equivalence.

///|
fn r9_setup_db() -> @sqlopt.Database raise {
  let db = @sqlopt.Database::new()
  let setup =
    #|CREATE TABLE s1 (id INT, grp TEXT, v INT);
    #|CREATE TABLE s2 (id INT, grp TEXT, v INT);
    #|INSERT INTO s1 VALUES
    #|  (1, 'A', 10),
    #|  (2, 'B', 20),
    #|  (2, 'B', 20),
    #|  (3, NULL, 30),
    #|  (NULL, 'N', 40);
    #|INSERT INTO s2 VALUES
    #|  (2, 'B', 20),
    #|  (3, NULL, 30),
    #|  (4, 'C', 50),
    #|  (NULL, 'N', 40),
    #|  (NULL, 'N', 40);
    #|ANALYZE;
  let _ = db.exec_script(setup)
  db
}

///|
fn r9_assert_all_levels(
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
    ] {
    assert_true(
      @types.results_equiv(r0, db.query_with_level(sql_text, lv), ordered~),
    )
  }
  r0
}

///|
test "Round 9: parser recognizes compound set operations and tail clauses" {
  let sel = @sql.parse_select_sql(
    "SELECT id FROM s1 UNION ALL SELECT id FROM s2 INTERSECT SELECT id FROM s1 ORDER BY 1 DESC LIMIT 3 OFFSET 1",
  )
  assert_eq(sel.set_ops.length(), 2)
  assert_true(sel.set_ops[0].op is @sql.SetOpKind::UnionAll)
  assert_true(sel.set_ops[1].op is @sql.SetOpKind::Intersect)
  assert_eq(sel.order_by.length(), 1)
  assert_false(sel.order_by[0].asc)
  assert_eq(sel.limit, Some(3))
  assert_eq(sel.offset, Some(1))

  let union_sel = @sql.parse_select_sql(
    "SELECT id FROM s1 UNION SELECT id FROM s2 ORDER BY id ASC",
  )
  assert_eq(union_sel.set_ops.length(), 1)
  assert_true(union_sel.set_ops[0].op is @sql.SetOpKind::Union)
  assert_eq(union_sel.order_by.length(), 1)
  assert_true(union_sel.order_by[0].asc)

  let except_sel = @sql.parse_select_sql(
    "SELECT id FROM s1 EXCEPT SELECT id FROM s2",
  )
  assert_eq(except_sel.set_ops.length(), 1)
  assert_true(except_sel.set_ops[0].op is @sql.SetOpKind::Except)
}

///|
test "Round 9: UNION deduplicates with NULL equals NULL and UNION ALL preserves duplicates" {
  let db = r9_setup_db()
  let union_res = r9_assert_all_levels(
    db,
    "SELECT id FROM s1 UNION SELECT id FROM s2 ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(union_res.rows.length(), 5)
  assert_true(@types.value_equiv(union_res.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(union_res.rows[1][0], Int(2)))
  assert_true(@types.value_equiv(union_res.rows[2][0], Int(3)))
  assert_true(@types.value_equiv(union_res.rows[3][0], Int(4)))
  assert_true(union_res.rows[4][0] is Null)

  let all_res = r9_assert_all_levels(
    db,
    "SELECT id FROM s1 UNION ALL SELECT id FROM s2",
    ordered=true,
  )
  assert_eq(all_res.rows.length(), 10)
  assert_true(@types.value_equiv(all_res.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(all_res.rows[3][0], Int(3)))
  assert_true(all_res.rows[4][0] is Null)
  assert_true(@types.value_equiv(all_res.rows[5][0], Int(2)))
  assert_true(all_res.rows[9][0] is Null)

  let null_union = r9_assert_all_levels(
    db,
    "SELECT grp FROM s1 UNION SELECT grp FROM s2 ORDER BY grp ASC",
    ordered=true,
  )
  assert_eq(null_union.rows.length(), 5)
  assert_true(@types.value_equiv(null_union.rows[0][0], Str("A")))
  assert_true(@types.value_equiv(null_union.rows[1][0], Str("B")))
  assert_true(@types.value_equiv(null_union.rows[2][0], Str("C")))
  assert_true(@types.value_equiv(null_union.rows[3][0], Str("N")))
  assert_true(null_union.rows[4][0] is Null)
}

///|
test "Round 9: INTERSECT and EXCEPT use distinct hash semantics with NULL equality" {
  let db = r9_setup_db()
  let inter_res = r9_assert_all_levels(
    db,
    "SELECT id FROM s1 INTERSECT SELECT id FROM s2 ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(inter_res.rows.length(), 3)
  assert_true(@types.value_equiv(inter_res.rows[0][0], Int(2)))
  assert_true(@types.value_equiv(inter_res.rows[1][0], Int(3)))
  assert_true(inter_res.rows[2][0] is Null)

  let except_res = r9_assert_all_levels(
    db,
    "SELECT id FROM s1 EXCEPT SELECT id FROM s2 ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(except_res.rows.length(), 1)
  assert_true(@types.value_equiv(except_res.rows[0][0], Int(1)))

  let grp_inter = r9_assert_all_levels(
    db,
    "SELECT grp FROM s1 INTERSECT SELECT grp FROM s2 ORDER BY grp ASC",
    ordered=true,
  )
  assert_eq(grp_inter.rows.length(), 3)
  assert_true(@types.value_equiv(grp_inter.rows[0][0], Str("B")))
  assert_true(@types.value_equiv(grp_inter.rows[1][0], Str("N")))
  assert_true(grp_inter.rows[2][0] is Null)

  let grp_except = r9_assert_all_levels(
    db,
    "SELECT grp FROM s1 EXCEPT SELECT grp FROM s2 ORDER BY grp ASC",
    ordered=true,
  )
  assert_eq(grp_except.rows.length(), 1)
  assert_true(@types.value_equiv(grp_except.rows[0][0], Str("A")))
}

///|
test "Round 9: compound ORDER BY / LIMIT / OFFSET and left-associative chains" {
  let db = r9_setup_db()
  let tail_res = r9_assert_all_levels(
    db,
    "SELECT id AS x FROM s1 UNION SELECT id FROM s2 ORDER BY x DESC LIMIT 2 OFFSET 1",
    ordered=true,
  )
  assert_eq(tail_res.rows.length(), 2)
  assert_true(@types.value_equiv(tail_res.rows[0][0], Int(4)))
  assert_true(@types.value_equiv(tail_res.rows[1][0], Int(3)))

  let ordinal_res = r9_assert_all_levels(
    db,
    "SELECT id AS x FROM s1 UNION SELECT id FROM s2 ORDER BY 1 ASC LIMIT 3",
    ordered=true,
  )
  assert_eq(ordinal_res.rows.length(), 3)
  assert_true(@types.value_equiv(ordinal_res.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(ordinal_res.rows[1][0], Int(2)))
  assert_true(@types.value_equiv(ordinal_res.rows[2][0], Int(3)))

  let chain_res = r9_assert_all_levels(
    db,
    "SELECT 1 AS x UNION SELECT 2 INTERSECT SELECT 2 ORDER BY x ASC",
    ordered=true,
  )
  assert_eq(chain_res.rows.length(), 1)
  assert_true(@types.value_equiv(chain_res.rows[0][0], Int(2)))

  let chain_except = r9_assert_all_levels(
    db,
    "SELECT 1 AS x UNION ALL SELECT 2 EXCEPT SELECT 2 ORDER BY x ASC",
    ordered=true,
  )
  assert_eq(chain_except.rows.length(), 1)
  assert_true(@types.value_equiv(chain_except.rows[0][0], Int(1)))

  let agg_union = r9_assert_all_levels(
    db,
    "SELECT COUNT(*) AS c FROM s1 WHERE id IS NOT NULL UNION ALL SELECT COUNT(*) FROM s2 WHERE id IS NOT NULL ORDER BY c ASC",
    ordered=true,
  )
  assert_eq(agg_union.rows.length(), 2)
  assert_true(@types.value_equiv(agg_union.rows[0][0], Int(3)))
  assert_true(@types.value_equiv(agg_union.rows[1][0], Int(4)))
}

///|
test "Round 9: compound column names, EXPLAIN, exec_script, and arity validation" {
  let db = r9_setup_db()
  let named = db.query(
    "SELECT id AS left_id FROM s1 UNION SELECT id AS right_id FROM s2 ORDER BY left_id ASC",
  )
  assert_eq(named.columns.length(), 1)
  assert_eq(named.columns[0], "left_id")
  assert_eq(named.rows.length(), 5)

  let plan = db.explain(
    "SELECT id FROM s1 UNION SELECT id FROM s2 ORDER BY id ASC LIMIT 2",
    analyze=true,
  )
  assert_true(plan.contains("Set Operation Plan"))
  assert_true(plan.contains("UNION"))
  assert_true(plan.contains("output_rows=2"))

  let script_res = db.exec_script(
    "SELECT id FROM s1 UNION SELECT id FROM s2 ORDER BY id ASC LIMIT 2;",
  )
  match script_res {
    Some(res) => {
      assert_eq(res.rows.length(), 2)
      assert_true(@types.value_equiv(res.rows[0][0], Int(1)))
      assert_true(@types.value_equiv(res.rows[1][0], Int(2)))
    }
    None => fail("Expected exec_script to return compound SELECT result")
  }

  let arity_err = try {
    let _ = db.query("SELECT id FROM s1 UNION SELECT id, grp FROM s2")
    false
  } catch {
    _ => true
  }
  assert_true(arity_err)

  let order_err = try {
    let _ = db.query(
      "SELECT id FROM s1 UNION SELECT id FROM s2 ORDER BY missing_col",
    )
    false
  } catch {
    _ => true
  }
  assert_true(order_err)
}
