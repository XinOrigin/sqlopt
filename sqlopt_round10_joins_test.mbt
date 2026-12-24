///|
/// Round 10 (`RIGHT [OUTER] JOIN`) Implementation Contract Tests:
/// 1. Parser: `RIGHT [OUTER] JOIN ... ON / USING`, malformed forms, keyword compatibility.
/// 2. Binder: nullable left side, USING coalesced columns (`x`, `a.x`, `b.x`, `a.*`, `b.*`, `*`),
///    multi-column and chained 3-way USING, CTE / derived table / set-op branches.
/// 3. Executor: ON / WHERE 3VL, NULL keys, duplicate keys, empty tables, ORDER BY / LIMIT / OFFSET,
///    aggregates, chained joins, EXPLAIN labels.
/// 4. Optimizer: exact `O0 === O1 === ... === O8` equivalence with and without `ANALYZE` stats.

///|
fn r10_rj_assert_equiv_all(
  db0 : @sqlopt.Database,
  db7 : @sqlopt.Database,
  sql_text : String,
  ordered~ : Bool,
) -> @types.QueryResult raise {
  let r0 = db0.query_with_level(sql_text, @plan.OptLevel::O0_Baseline)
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
    let r = db7.query_with_level(sql_text, lv)
    assert_true(@types.results_equiv(r0, r, ordered~))
  }
  r0
}

///|
fn r10_rj_script() -> String {
  (
    #|CREATE TABLE adv_rj_l (k INT, lv TEXT);
    #|CREATE TABLE adv_rj_r (k INT, rv TEXT);
    #|INSERT INTO adv_rj_l VALUES (1, 'L1'), (2, 'L2'), (2, 'L2b'), (3, NULL), (NULL, 'LN');
    #|INSERT INTO adv_rj_r VALUES (2, 'R2'), (3, 'R3'), (4, 'R4'), (NULL, 'RN');
    #|CREATE TABLE adv_u_l (k1 INT, k2 INT, lv TEXT);
    #|CREATE TABLE adv_u_r (k1 INT, k2 INT, rv TEXT);
    #|CREATE TABLE adv_u_m (k1 INT, mv TEXT);
    #|INSERT INTO adv_u_l VALUES
    #|  (1, 10, 'L11'), (1, 20, 'L12'), (2, 10, 'L21'),
    #|  (3, 30, 'L31'), (NULL, 10, 'LN1'), (4, NULL, 'L4N');
    #|INSERT INTO adv_u_r VALUES
    #|  (1, 10, 'R11a'), (1, 10, 'R11b'), (1, 30, 'R13'),
    #|  (2, 10, 'R21'), (4, NULL, 'R4N'), (NULL, 10, 'RN1');
    #|INSERT INTO adv_u_m VALUES (1, 'M1'), (2, 'M2'), (3, 'M3');
    #|CREATE TABLE adv_empty (id INT, v TEXT);
    #|CREATE TABLE a (id INT, x INT, v TEXT);
    #|CREATE TABLE b (id INT, x INT, w TEXT);
    #|CREATE TABLE c (id INT, x INT, z TEXT);
    #|INSERT INTO a VALUES (1, 10, 'a1'), (2, 20, 'a2'), (3, NULL, 'a3');
    #|INSERT INTO b VALUES (1, 10, 'b1'), (2, 30, 'b2'), (4, NULL, 'b4');
    #|INSERT INTO c VALUES (1, 10, 'c1'), (2, 20, 'c2'), (5, 50, 'c5');
    #|CREATE TABLE dup_l (k INT, lv TEXT);
    #|CREATE TABLE dup_r (k INT, rv TEXT);
    #|INSERT INTO dup_l VALUES (1, 'l1'), (1, 'l2'), (2, 'l3');
    #|INSERT INTO dup_r VALUES (1, 'r1'), (1, 'r2'), (3, 'r3');
    #|CREATE TABLE kw (right INT, full INT);
    #|INSERT INTO kw VALUES (7, 8);
    #|CREATE TABLE right (x INT);
    #|INSERT INTO right VALUES (9);
  )
}

///|
fn r10_rj_setup() -> (@sqlopt.Database, @sqlopt.Database) raise {
  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db7 = @sqlopt.Database::new(level=O7_HolisticFusion)
  let script = r10_rj_script() + "\nANALYZE;\n"
  let _ = db0.exec_script(script)
  let _ = db7.exec_script(script)
  (db0, db7)
}

///|
fn r10_rj_setup_no_stats() -> (@sqlopt.Database, @sqlopt.Database) raise {
  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db7 = @sqlopt.Database::new(level=O7_HolisticFusion)
  let script = r10_rj_script()
  let _ = db0.exec_script(script)
  let _ = db7.exec_script(script)
  (db0, db7)
}

///|
test "Round 10: parser accepts RIGHT [OUTER] JOIN and rejects malformed forms" {
  let sel = @sql.parse_select_sql("SELECT * FROM a RIGHT JOIN b ON a.x = b.x")
  match sel.from[0] {
    @sql.JoinTable(kind~, on_cond~, using_cols~, ..) => {
      assert_true(kind == @sql.JoinKind::Right)
      assert_true(on_cond is Some(_))
      assert_eq(using_cols.length(), 0)
    }
    _ => fail("Expected JoinTable for RIGHT JOIN")
  }

  let sel_outer = @sql.parse_select_sql(
    "SELECT * FROM a RIGHT OUTER JOIN b ON a.x = b.x",
  )
  match sel_outer.from[0] {
    @sql.JoinTable(kind~, ..) => assert_true(kind == @sql.JoinKind::Right)
    _ => fail("Expected JoinTable for RIGHT OUTER JOIN")
  }

  let sel_using = @sql.parse_select_sql(
    "SELECT * FROM a RIGHT JOIN b USING (x)",
  )
  match sel_using.from[0] {
    @sql.JoinTable(kind~, using_cols~, on_cond~, ..) => {
      assert_true(kind == @sql.JoinKind::Right)
      assert_eq(using_cols.length(), 1)
      assert_eq(using_cols[0], "x")
      assert_true(on_cond is None)
    }
    _ => fail("Expected JoinTable for RIGHT JOIN USING")
  }

  let sel_using_outer = @sql.parse_select_sql(
    "SELECT * FROM a RIGHT OUTER JOIN b USING (x, y)",
  )
  match sel_using_outer.from[0] {
    @sql.JoinTable(kind~, using_cols~, ..) => {
      assert_true(kind == @sql.JoinKind::Right)
      assert_eq(using_cols.length(), 2)
      assert_eq(using_cols[0], "x")
      assert_eq(using_cols[1], "y")
    }
    _ => fail("Expected JoinTable for RIGHT OUTER JOIN USING")
  }

  let bad_join = try {
    let _ = @sql.parse_select_sql("SELECT * FROM a RIGHT b")
    ""
  } catch {
    e => e.message()
  }
  assert_true(bad_join.contains("Expected keyword JOIN"))

  let bad_outer_join = try {
    let _ = @sql.parse_select_sql("SELECT * FROM a RIGHT OUTER b")
    ""
  } catch {
    e => e.message()
  }
  assert_true(bad_outer_join.contains("Expected keyword JOIN"))

  let bad_double_outer = try {
    let _ = @sql.parse_select_sql("SELECT * FROM a RIGHT OUTER OUTER JOIN b")
    false
  } catch {
    _ => true
  }
  assert_true(bad_double_outer)

  let bad_using_on = try {
    let _ = @sql.parse_select_sql(
      "SELECT * FROM a RIGHT JOIN b USING (x) ON a.x = b.x",
    )
    false
  } catch {
    _ => true
  }
  assert_true(bad_using_on)

  // `right` remains usable as a column reference / alias / table name.
  let col = @sql.parse_select_sql("SELECT right FROM kw")
  match col.projections[0] {
    @sql.ExprItem(expr=@sql.ColRef(table=None, name~), ..) =>
      assert_eq(name, "right")
    _ => fail("Expected ColRef(right)")
  }
  let qual = @sql.parse_select_sql("SELECT kw.right FROM kw")
  match qual.projections[0] {
    @sql.ExprItem(expr=@sql.ColRef(table=Some(t), name~), ..) => {
      assert_eq(t, "kw")
      assert_eq(name, "right")
    }
    _ => fail("Expected ColRef(kw.right)")
  }
  let aliased = @sql.parse_select_sql("SELECT 1 AS right")
  match aliased.projections[0] {
    @sql.ExprItem(item_alias=Some(a), ..) => assert_eq(a, "right")
    _ => fail("Expected alias right")
  }
}

///|
test "Round 10: RIGHT JOIN ON semantics, NULL keys, duplicates and unmatched right rows (O0..O8)" {
  let (db0, db7) = r10_rj_setup()

  // A97: basic RIGHT JOIN ON, unmatched right rows padded with left NULLs.
  let q_a97 =
    #|SELECT l.k AS lk, l.lv, r.k AS rk, r.rv
    #|FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k
    #|ORDER BY COALESCE(r.k, 999) ASC, r.rv ASC, COALESCE(l.lv, '') ASC
  let r97 = r10_rj_assert_equiv_all(db0, db7, q_a97, ordered=true)
  assert_eq(r97.rows.length(), 5)
  assert_true(@types.value_equiv(r97.rows[0][0], Int(2)))
  assert_true(@types.value_equiv(r97.rows[0][1], Str("L2")))
  assert_true(@types.value_equiv(r97.rows[0][2], Int(2)))
  assert_true(@types.value_equiv(r97.rows[0][3], Str("R2")))
  assert_true(@types.value_equiv(r97.rows[1][1], Str("L2b")))
  assert_true(@types.value_equiv(r97.rows[2][0], Int(3)))
  assert_true(r97.rows[2][1] is Null)
  assert_true(@types.value_equiv(r97.rows[2][2], Int(3)))
  assert_true(@types.value_equiv(r97.rows[2][3], Str("R3")))
  assert_true(r97.rows[3][0] is Null)
  assert_true(@types.value_equiv(r97.rows[3][2], Int(4)))
  assert_true(@types.value_equiv(r97.rows[3][3], Str("R4")))
  assert_true(r97.rows[4][0] is Null)
  assert_true(r97.rows[4][2] is Null)
  assert_true(@types.value_equiv(r97.rows[4][3], Str("RN")))

  // A98: ON non-key filter + 3VL (`NULL <> 'L2b'` is UNKNOWN -> no match).
  let q_a98 =
    #|SELECT l.k AS lk, r.k AS rk, r.rv
    #|FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k AND l.lv <> 'L2b'
    #|ORDER BY COALESCE(r.k, 999) ASC, r.rv ASC, COALESCE(l.lv, '') ASC
  let r98 = r10_rj_assert_equiv_all(db0, db7, q_a98, ordered=true)
  assert_eq(r98.rows.length(), 4)
  assert_true(@types.value_equiv(r98.rows[0][0], Int(2)))
  assert_true(@types.value_equiv(r98.rows[0][1], Int(2)))
  assert_true(@types.value_equiv(r98.rows[0][2], Str("R2")))
  assert_true(r98.rows[1][0] is Null)
  assert_true(@types.value_equiv(r98.rows[1][1], Int(3)))
  assert_true(r98.rows[2][0] is Null)
  assert_true(@types.value_equiv(r98.rows[2][1], Int(4)))
  assert_true(r98.rows[3][1] is Null)
  assert_true(@types.value_equiv(r98.rows[3][2], Str("RN")))

  // A99: WHERE null-rejecting on nullable left side.
  let q_a99 =
    #|SELECT l.k, r.k, r.rv
    #|FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k
    #|WHERE l.k IS NOT NULL
    #|ORDER BY r.k ASC, r.rv ASC
  let r99 = r10_rj_assert_equiv_all(db0, db7, q_a99, ordered=true)
  assert_eq(r99.rows.length(), 3)
  assert_true(@types.value_equiv(r99.rows[0][0], Int(2)))
  assert_true(@types.value_equiv(r99.rows[1][0], Int(2)))
  assert_true(@types.value_equiv(r99.rows[2][0], Int(3)))
  assert_true(@types.value_equiv(r99.rows[2][1], Int(3)))

  // A100: WHERE filter on preserved right side.
  let q_a100 =
    #|SELECT l.k, r.k, r.rv
    #|FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k
    #|WHERE r.k >= 3
    #|ORDER BY r.k ASC, r.rv ASC
  let r100 = r10_rj_assert_equiv_all(db0, db7, q_a100, ordered=true)
  assert_eq(r100.rows.length(), 2)
  assert_true(@types.value_equiv(r100.rows[0][0], Int(3)))
  assert_true(@types.value_equiv(r100.rows[0][1], Int(3)))
  assert_true(r100.rows[1][0] is Null)
  assert_true(@types.value_equiv(r100.rows[1][1], Int(4)))

  // NULL keys never match: only the right NULL-key row survives as unmatched.
  let q_null =
    #|SELECT l.k, r.k, r.rv
    #|FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k
    #|WHERE r.k IS NULL
  let r_null = r10_rj_assert_equiv_all(db0, db7, q_null, ordered=false)
  assert_eq(r_null.rows.length(), 1)
  assert_true(r_null.rows[0][0] is Null)
  assert_true(r_null.rows[0][1] is Null)
  assert_true(@types.value_equiv(r_null.rows[0][2], Str("RN")))

  let q_null_count =
    #|SELECT COUNT(*) AS cnt
    #|FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k
    #|WHERE l.k IS NULL AND r.k IS NULL
  let r_null_count = r10_rj_assert_equiv_all(
    db0,
    db7,
    q_null_count,
    ordered=false,
  )
  assert_eq(r_null_count.rows.length(), 1)
  assert_true(@types.value_equiv(r_null_count.rows[0][0], Int(1)))

  // Duplicate keys on both sides: full Cartesian match + unmatched right row.
  let q_dup =
    #|SELECT l.k, l.lv, r.k, r.rv
    #|FROM dup_l l RIGHT JOIN dup_r r ON l.k = r.k
    #|ORDER BY COALESCE(r.k, 999) ASC, COALESCE(l.lv, '') ASC, r.rv ASC
  let r_dup = r10_rj_assert_equiv_all(db0, db7, q_dup, ordered=true)
  assert_eq(r_dup.rows.length(), 5)
  assert_true(@types.value_equiv(r_dup.rows[0][1], Str("l1")))
  assert_true(@types.value_equiv(r_dup.rows[0][3], Str("r1")))
  assert_true(@types.value_equiv(r_dup.rows[1][3], Str("r2")))
  assert_true(@types.value_equiv(r_dup.rows[2][1], Str("l2")))
  assert_true(@types.value_equiv(r_dup.rows[3][3], Str("r2")))
  assert_true(r_dup.rows[4][0] is Null)
  assert_true(@types.value_equiv(r_dup.rows[4][2], Int(3)))
  assert_true(@types.value_equiv(r_dup.rows[4][3], Str("r3")))

  // `SELECT *` keeps both sides' original column names (duplicates preserved).
  let q_star = "SELECT * FROM a RIGHT JOIN b ON a.x = b.x"
  let r_star = r10_rj_assert_equiv_all(db0, db7, q_star, ordered=false)
  assert_eq(r_star.columns.length(), 6)
  assert_eq(r_star.columns[0], "id")
  assert_eq(r_star.columns[1], "x")
  assert_eq(r_star.columns[2], "v")
  assert_eq(r_star.columns[3], "id")
  assert_eq(r_star.columns[4], "x")
  assert_eq(r_star.columns[5], "w")
  assert_eq(r_star.rows.length(), 3)
}

///|
test "Round 10: RIGHT JOIN USING coalesced output, qualified raw columns and wildcards" {
  let (db0, db7) = r10_rj_setup()

  // A101: single-column USING, coalesced key takes right value on unmatched rows.
  let q_a101 =
    #|SELECT * FROM a RIGHT JOIN b USING (x)
    #|ORDER BY COALESCE(a.id, b.id, 999) ASC
  let r101 = r10_rj_assert_equiv_all(db0, db7, q_a101, ordered=true)
  assert_eq(r101.columns.length(), 5)
  assert_eq(r101.columns[0], "id")
  assert_eq(r101.columns[1], "x")
  assert_eq(r101.columns[2], "v")
  assert_eq(r101.columns[3], "id")
  assert_eq(r101.columns[4], "w")
  assert_eq(r101.rows.length(), 3)
  assert_true(@types.value_equiv(r101.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(r101.rows[0][1], Int(10)))
  assert_true(@types.value_equiv(r101.rows[0][2], Str("a1")))
  assert_true(@types.value_equiv(r101.rows[0][3], Int(1)))
  assert_true(@types.value_equiv(r101.rows[0][4], Str("b1")))
  assert_true(r101.rows[1][0] is Null)
  assert_true(@types.value_equiv(r101.rows[1][1], Int(30)))
  assert_true(r101.rows[1][2] is Null)
  assert_true(@types.value_equiv(r101.rows[1][3], Int(2)))
  assert_true(@types.value_equiv(r101.rows[1][4], Str("b2")))
  assert_true(r101.rows[2][0] is Null)
  assert_true(r101.rows[2][1] is Null)
  assert_true(@types.value_equiv(r101.rows[2][3], Int(4)))
  assert_true(@types.value_equiv(r101.rows[2][4], Str("b4")))

  // `a.*` shows coalesced USING value; `b.*` shows raw right value.
  let q_a_star =
    #|SELECT a.* FROM a RIGHT JOIN b USING (x)
    #|ORDER BY COALESCE(a.id, b.id, 999) ASC
  let r_a_star = r10_rj_assert_equiv_all(db0, db7, q_a_star, ordered=true)
  assert_eq(r_a_star.columns.length(), 3)
  assert_eq(r_a_star.columns[0], "id")
  assert_eq(r_a_star.columns[1], "x")
  assert_eq(r_a_star.columns[2], "v")
  assert_eq(r_a_star.rows.length(), 3)
  assert_true(@types.value_equiv(r_a_star.rows[0][1], Int(10)))
  assert_true(r_a_star.rows[1][0] is Null)
  assert_true(@types.value_equiv(r_a_star.rows[1][1], Int(30)))
  assert_true(r_a_star.rows[1][2] is Null)
  assert_true(r_a_star.rows[2][1] is Null)

  let q_b_star =
    #|SELECT b.* FROM a RIGHT JOIN b USING (x)
    #|ORDER BY b.id ASC
  let r_b_star = r10_rj_assert_equiv_all(db0, db7, q_b_star, ordered=true)
  assert_eq(r_b_star.columns.length(), 3)
  assert_eq(r_b_star.columns[0], "id")
  assert_eq(r_b_star.columns[1], "x")
  assert_eq(r_b_star.columns[2], "w")
  assert_eq(r_b_star.rows.length(), 3)
  assert_true(@types.value_equiv(r_b_star.rows[0][1], Int(10)))
  assert_true(@types.value_equiv(r_b_star.rows[1][1], Int(30)))
  assert_true(r_b_star.rows[2][1] is Null)

  // `a.*, b.*` yields 6 columns: coalesced x in `a.*`, raw right x in `b.*`.
  let q_both_star =
    #|SELECT a.*, b.* FROM a RIGHT JOIN b USING (x)
    #|ORDER BY COALESCE(a.id, b.id, 999) ASC
  let r_both = r10_rj_assert_equiv_all(db0, db7, q_both_star, ordered=true)
  assert_eq(r_both.columns.length(), 6)
  assert_eq(r_both.columns[0], "id")
  assert_eq(r_both.columns[1], "x")
  assert_eq(r_both.columns[2], "v")
  assert_eq(r_both.columns[3], "id")
  assert_eq(r_both.columns[4], "x")
  assert_eq(r_both.columns[5], "w")
  assert_eq(r_both.rows.length(), 3)
  assert_true(@types.value_equiv(r_both.rows[1][1], Int(30)))
  assert_true(@types.value_equiv(r_both.rows[1][4], Int(30)))
  assert_true(r_both.rows[2][1] is Null)
  assert_true(r_both.rows[2][4] is Null)

  // Unqualified `x` is coalesced; `a.x` is raw left (NULL on unmatched right rows);
  // `b.x` is raw right.
  let q_qual =
    #|SELECT x, a.x, b.x FROM a RIGHT JOIN b USING (x)
    #|ORDER BY COALESCE(b.id, 999) ASC
  let r_qual = r10_rj_assert_equiv_all(db0, db7, q_qual, ordered=true)
  assert_eq(r_qual.rows.length(), 3)
  assert_true(@types.value_equiv(r_qual.rows[0][0], Int(10)))
  assert_true(@types.value_equiv(r_qual.rows[0][1], Int(10)))
  assert_true(@types.value_equiv(r_qual.rows[0][2], Int(10)))
  assert_true(@types.value_equiv(r_qual.rows[1][0], Int(30)))
  assert_true(r_qual.rows[1][1] is Null)
  assert_true(@types.value_equiv(r_qual.rows[1][2], Int(30)))
  assert_true(r_qual.rows[2][0] is Null)
  assert_true(r_qual.rows[2][1] is Null)
  assert_true(r_qual.rows[2][2] is Null)

  // WHERE / GROUP BY / ORDER BY on the coalesced column.
  let q_where_x =
    #|SELECT x, a.x, b.x FROM a RIGHT JOIN b USING (x)
    #|WHERE x = 30
  let r_where_x = r10_rj_assert_equiv_all(db0, db7, q_where_x, ordered=false)
  assert_eq(r_where_x.rows.length(), 1)
  assert_true(@types.value_equiv(r_where_x.rows[0][0], Int(30)))
  assert_true(r_where_x.rows[0][1] is Null)
  assert_true(@types.value_equiv(r_where_x.rows[0][2], Int(30)))

  let q_group_x =
    #|SELECT x, COUNT(*) AS cnt FROM a RIGHT JOIN b USING (x)
    #|GROUP BY x
    #|ORDER BY x ASC
  let r_group_x = r10_rj_assert_equiv_all(db0, db7, q_group_x, ordered=true)
  assert_eq(r_group_x.rows.length(), 3)
  assert_true(@types.value_equiv(r_group_x.rows[0][0], Int(10)))
  assert_true(@types.value_equiv(r_group_x.rows[0][1], Int(1)))
  assert_true(@types.value_equiv(r_group_x.rows[1][0], Int(30)))
  assert_true(@types.value_equiv(r_group_x.rows[1][1], Int(1)))
  assert_true(r_group_x.rows[2][0] is Null)
  assert_true(@types.value_equiv(r_group_x.rows[2][1], Int(1)))

  // A102: multi-column USING.
  let q_a102 =
    #|SELECT * FROM adv_u_l l RIGHT JOIN adv_u_r r USING (k1, k2)
    #|ORDER BY COALESCE(k1, 999) ASC, COALESCE(k2, 999) ASC, COALESCE(rv, '') ASC
  let r102 = r10_rj_assert_equiv_all(db0, db7, q_a102, ordered=true)
  assert_eq(r102.columns.length(), 4)
  assert_eq(r102.columns[0], "k1")
  assert_eq(r102.columns[1], "k2")
  assert_eq(r102.columns[2], "lv")
  assert_eq(r102.columns[3], "rv")
  assert_eq(r102.rows.length(), 6)
  assert_true(@types.value_equiv(r102.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(r102.rows[0][1], Int(10)))
  assert_true(@types.value_equiv(r102.rows[0][2], Str("L11")))
  assert_true(@types.value_equiv(r102.rows[0][3], Str("R11a")))
  assert_true(@types.value_equiv(r102.rows[1][3], Str("R11b")))
  assert_true(@types.value_equiv(r102.rows[2][0], Int(1)))
  assert_true(@types.value_equiv(r102.rows[2][1], Int(30)))
  assert_true(r102.rows[2][2] is Null)
  assert_true(@types.value_equiv(r102.rows[2][3], Str("R13")))
  assert_true(@types.value_equiv(r102.rows[3][0], Int(2)))
  assert_true(@types.value_equiv(r102.rows[3][2], Str("L21")))
  assert_true(@types.value_equiv(r102.rows[4][0], Int(4)))
  assert_true(r102.rows[4][1] is Null)
  assert_true(@types.value_equiv(r102.rows[4][3], Str("R4N")))
  assert_true(r102.rows[5][0] is Null)
  assert_true(@types.value_equiv(r102.rows[5][1], Int(10)))
  assert_true(@types.value_equiv(r102.rows[5][3], Str("RN1")))

  // Chained 3-way USING: `(a RIGHT JOIN b USING (x)) RIGHT JOIN c USING (x)`.
  let q_chain_using =
    #|SELECT * FROM a RIGHT JOIN b USING (x) RIGHT JOIN c USING (x)
    #|ORDER BY COALESCE(c.id, 999) ASC
  let r_chain_using = r10_rj_assert_equiv_all(
    db0,
    db7,
    q_chain_using,
    ordered=true,
  )
  assert_eq(r_chain_using.columns.length(), 7)
  assert_eq(r_chain_using.columns[0], "id")
  assert_eq(r_chain_using.columns[1], "x")
  assert_eq(r_chain_using.columns[2], "v")
  assert_eq(r_chain_using.columns[3], "id")
  assert_eq(r_chain_using.columns[4], "w")
  assert_eq(r_chain_using.columns[5], "id")
  assert_eq(r_chain_using.columns[6], "z")
  assert_eq(r_chain_using.rows.length(), 3)
  assert_true(@types.value_equiv(r_chain_using.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(r_chain_using.rows[0][1], Int(10)))
  assert_true(@types.value_equiv(r_chain_using.rows[0][5], Int(1)))
  assert_true(r_chain_using.rows[1][0] is Null)
  assert_true(@types.value_equiv(r_chain_using.rows[1][1], Int(20)))
  assert_true(r_chain_using.rows[1][3] is Null)
  assert_true(@types.value_equiv(r_chain_using.rows[1][5], Int(2)))
  assert_true(@types.value_equiv(r_chain_using.rows[1][6], Str("c2")))
  assert_true(@types.value_equiv(r_chain_using.rows[2][1], Int(50)))
  assert_true(@types.value_equiv(r_chain_using.rows[2][5], Int(5)))

  let q_chain_qual =
    #|SELECT x, a.x, b.x, c.x
    #|FROM a RIGHT JOIN b USING (x) RIGHT JOIN c USING (x)
    #|ORDER BY COALESCE(c.id, 999) ASC
  let r_chain_qual = r10_rj_assert_equiv_all(
    db0,
    db7,
    q_chain_qual,
    ordered=true,
  )
  assert_eq(r_chain_qual.rows.length(), 3)
  assert_true(@types.value_equiv(r_chain_qual.rows[0][0], Int(10)))
  assert_true(@types.value_equiv(r_chain_qual.rows[0][1], Int(10)))
  assert_true(@types.value_equiv(r_chain_qual.rows[0][2], Int(10)))
  assert_true(@types.value_equiv(r_chain_qual.rows[0][3], Int(10)))
  assert_true(@types.value_equiv(r_chain_qual.rows[1][0], Int(20)))
  assert_true(r_chain_qual.rows[1][1] is Null)
  assert_true(r_chain_qual.rows[1][2] is Null)
  assert_true(@types.value_equiv(r_chain_qual.rows[1][3], Int(20)))
  assert_true(@types.value_equiv(r_chain_qual.rows[2][0], Int(50)))
  assert_true(@types.value_equiv(r_chain_qual.rows[2][3], Int(50)))

  // Chained table wildcards: `a.*` uses coalesced x, `c.*` keeps raw right x.
  let q_chain_star =
    #|SELECT a.*, c.* FROM a RIGHT JOIN b USING (x) RIGHT JOIN c USING (x)
    #|ORDER BY COALESCE(c.id, 999) ASC
  let r_chain_star = r10_rj_assert_equiv_all(
    db0,
    db7,
    q_chain_star,
    ordered=true,
  )
  assert_eq(r_chain_star.columns.length(), 6)
  assert_eq(r_chain_star.columns[0], "id")
  assert_eq(r_chain_star.columns[1], "x")
  assert_eq(r_chain_star.columns[2], "v")
  assert_eq(r_chain_star.columns[3], "id")
  assert_eq(r_chain_star.columns[4], "x")
  assert_eq(r_chain_star.columns[5], "z")
  assert_eq(r_chain_star.rows.length(), 3)
  assert_true(@types.value_equiv(r_chain_star.rows[0][1], Int(10)))
  assert_true(@types.value_equiv(r_chain_star.rows[0][4], Int(10)))
  assert_true(r_chain_star.rows[1][0] is Null)
  assert_true(@types.value_equiv(r_chain_star.rows[1][1], Int(20)))
  assert_true(@types.value_equiv(r_chain_star.rows[1][4], Int(20)))
  assert_true(@types.value_equiv(r_chain_star.rows[2][1], Int(50)))
  assert_true(@types.value_equiv(r_chain_star.rows[2][4], Int(50)))

  // WHERE on raw left USING column selects unmatched right rows.
  let q_using_raw_left =
    #|SELECT x, a.x, b.x FROM a RIGHT JOIN b USING (x)
    #|WHERE a.x IS NULL
    #|ORDER BY COALESCE(b.id, 999) ASC
  let r_using_raw_left = r10_rj_assert_equiv_all(
    db0,
    db7,
    q_using_raw_left,
    ordered=true,
  )
  assert_eq(r_using_raw_left.rows.length(), 2)
  assert_true(@types.value_equiv(r_using_raw_left.rows[0][0], Int(30)))
  assert_true(r_using_raw_left.rows[0][1] is Null)
  assert_true(@types.value_equiv(r_using_raw_left.rows[0][2], Int(30)))
  assert_true(r_using_raw_left.rows[1][0] is Null)
  assert_true(r_using_raw_left.rows[1][1] is Null)
  assert_true(r_using_raw_left.rows[1][2] is Null)

  // Aggregates over coalesced and raw USING columns.
  let q_using_agg =
    #|SELECT COUNT(a.id) AS ca, COUNT(b.id) AS cb, COUNT(x) AS cx
    #|FROM a RIGHT JOIN b USING (x)
  let r_using_agg = r10_rj_assert_equiv_all(
    db0,
    db7,
    q_using_agg,
    ordered=false,
  )
  assert_eq(r_using_agg.rows.length(), 1)
  assert_true(@types.value_equiv(r_using_agg.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(r_using_agg.rows[0][1], Int(3)))
  assert_true(@types.value_equiv(r_using_agg.rows[0][2], Int(2)))

  // USING inside CTE and derived table.
  let q_using_cte =
    #|WITH c AS (SELECT * FROM a RIGHT JOIN b USING (x))
    #|SELECT * FROM c
  let r_using_cte = r10_rj_assert_equiv_all(
    db0,
    db7,
    q_using_cte,
    ordered=false,
  )
  assert_eq(r_using_cte.columns.length(), 5)
  assert_eq(r_using_cte.rows.length(), 3)

  let q_using_derived =
    #|SELECT d.x, d.v, d.w FROM (
    #|  SELECT * FROM a RIGHT JOIN b USING (x)
    #|) d
    #|ORDER BY COALESCE(d.x, 999) ASC
  let r_using_derived = r10_rj_assert_equiv_all(
    db0,
    db7,
    q_using_derived,
    ordered=true,
  )
  assert_eq(r_using_derived.rows.length(), 3)
  assert_true(@types.value_equiv(r_using_derived.rows[0][0], Int(10)))
  assert_true(@types.value_equiv(r_using_derived.rows[0][1], Str("a1")))
  assert_true(@types.value_equiv(r_using_derived.rows[0][2], Str("b1")))
  assert_true(@types.value_equiv(r_using_derived.rows[1][0], Int(30)))
  assert_true(r_using_derived.rows[1][1] is Null)
  assert_true(@types.value_equiv(r_using_derived.rows[1][2], Str("b2")))
  assert_true(r_using_derived.rows[2][0] is Null)
  assert_true(@types.value_equiv(r_using_derived.rows[2][2], Str("b4")))

  // WHERE on coalesced NULL key selects only the right NULL-key row.
  let q_using_null =
    #|SELECT x, b.id FROM a RIGHT JOIN b USING (x)
    #|WHERE x IS NULL
  let r_using_null = r10_rj_assert_equiv_all(
    db0,
    db7,
    q_using_null,
    ordered=false,
  )
  assert_eq(r_using_null.rows.length(), 1)
  assert_true(r_using_null.rows[0][0] is Null)
  assert_true(@types.value_equiv(r_using_null.rows[0][1], Int(4)))

  // Binder errors: missing USING column and ambiguous non-USING column.
  let missing = try {
    let _ = db7.query("SELECT * FROM a RIGHT JOIN b USING (nope)")
    ""
  } catch {
    e => e.message()
  }
  assert_true(
    missing.contains(
      "cannot join using column nope - column not present in both tables",
    ),
  )
  let ambiguous = try {
    let _ = db7.query("SELECT id FROM a RIGHT JOIN b USING (x)")
    ""
  } catch {
    e => e.message()
  }
  assert_true(ambiguous.contains("Ambiguous column reference: id"))
}

///|
test "Round 10: RIGHT JOIN with empty tables, LIMIT/OFFSET, ORDER BY ASC/DESC and aggregates" {
  let (db0, db7) = r10_rj_setup()

  // A109: right table empty -> 0 rows.
  let q_a109 =
    #|SELECT l.k, l.lv, x.id
    #|FROM adv_rj_l l RIGHT JOIN adv_empty x ON l.k = x.id
    #|ORDER BY COALESCE(l.k, 999) ASC
  let r109 = r10_rj_assert_equiv_all(db0, db7, q_a109, ordered=true)
  assert_eq(r109.columns.length(), 3)
  assert_eq(r109.columns[0], "k")
  assert_eq(r109.columns[1], "lv")
  assert_eq(r109.columns[2], "id")
  assert_eq(r109.rows.length(), 0)

  // Left table empty, right non-empty -> all right rows preserved with left NULLs.
  let q_left_empty =
    #|SELECT x.id, x.v, l.k, l.lv
    #|FROM adv_empty x RIGHT JOIN adv_rj_l l ON x.id = l.k
    #|ORDER BY COALESCE(l.k, 999) ASC, COALESCE(l.lv, '') ASC
  let r_left_empty = r10_rj_assert_equiv_all(
    db0,
    db7,
    q_left_empty,
    ordered=true,
  )
  assert_eq(r_left_empty.rows.length(), 5)
  assert_true(r_left_empty.rows[0][0] is Null)
  assert_true(r_left_empty.rows[0][1] is Null)
  assert_true(@types.value_equiv(r_left_empty.rows[0][2], Int(1)))
  assert_true(@types.value_equiv(r_left_empty.rows[0][3], Str("L1")))
  assert_true(@types.value_equiv(r_left_empty.rows[1][2], Int(2)))
  assert_true(@types.value_equiv(r_left_empty.rows[1][3], Str("L2")))
  assert_true(@types.value_equiv(r_left_empty.rows[2][3], Str("L2b")))
  assert_true(@types.value_equiv(r_left_empty.rows[3][2], Int(3)))
  assert_true(r_left_empty.rows[3][3] is Null)
  assert_true(r_left_empty.rows[4][2] is Null)
  assert_true(@types.value_equiv(r_left_empty.rows[4][3], Str("LN")))

  // Both tables empty -> 0 rows.
  let q_both_empty = "SELECT * FROM adv_empty e1 RIGHT JOIN adv_empty e2 ON e1.id = e2.id"
  let r_both_empty = r10_rj_assert_equiv_all(
    db0,
    db7,
    q_both_empty,
    ordered=false,
  )
  assert_eq(r_both_empty.columns.length(), 4)
  assert_eq(r_both_empty.rows.length(), 0)

  // LIMIT / OFFSET (including LIMIT 0 and OFFSET past end).
  let q_base =
    #|SELECT l.k, r.rv FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k
    #|ORDER BY COALESCE(r.k, 999) ASC, r.rv ASC, COALESCE(l.lv, '') ASC
  let r_lim = r10_rj_assert_equiv_all(
    db0,
    db7,
    q_base + " LIMIT 2 OFFSET 1",
    ordered=true,
  )
  assert_eq(r_lim.rows.length(), 2)
  assert_true(@types.value_equiv(r_lim.rows[0][0], Int(2)))
  assert_true(@types.value_equiv(r_lim.rows[0][1], Str("R2")))
  assert_true(@types.value_equiv(r_lim.rows[1][0], Int(3)))
  assert_true(@types.value_equiv(r_lim.rows[1][1], Str("R3")))

  let r_lim0 = r10_rj_assert_equiv_all(
    db0,
    db7,
    q_base + " LIMIT 0",
    ordered=true,
  )
  assert_eq(r_lim0.rows.length(), 0)

  let r_off = r10_rj_assert_equiv_all(
    db0,
    db7,
    q_base + " LIMIT 5 OFFSET 100",
    ordered=true,
  )
  assert_eq(r_off.rows.length(), 0)

  // ORDER BY ASC (NULLS LAST) and DESC (NULLS FIRST).
  let q_asc =
    #|SELECT r.k, r.rv FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k
    #|ORDER BY r.k ASC, r.rv ASC
  let r_asc = r10_rj_assert_equiv_all(db0, db7, q_asc, ordered=true)
  assert_eq(r_asc.rows.length(), 5)
  assert_true(@types.value_equiv(r_asc.rows[0][0], Int(2)))
  assert_true(@types.value_equiv(r_asc.rows[2][0], Int(3)))
  assert_true(@types.value_equiv(r_asc.rows[3][0], Int(4)))
  assert_true(r_asc.rows[4][0] is Null)

  let q_desc =
    #|SELECT r.k, r.rv FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k
    #|ORDER BY r.k DESC, r.rv ASC
  let r_desc = r10_rj_assert_equiv_all(db0, db7, q_desc, ordered=true)
  assert_eq(r_desc.rows.length(), 5)
  assert_true(r_desc.rows[0][0] is Null)
  assert_true(@types.value_equiv(r_desc.rows[1][0], Int(4)))
  assert_true(@types.value_equiv(r_desc.rows[2][0], Int(3)))
  assert_true(@types.value_equiv(r_desc.rows[4][0], Int(2)))

  // Aggregates over RIGHT JOIN result.
  let q_agg =
    #|SELECT COUNT(*) AS cnt, COUNT(l.k) AS lcnt, COUNT(r.k) AS rcnt,
    #|       SUM(r.k) AS sumk, AVG(r.k) AS avgk
    #|FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k
  let r_agg = r10_rj_assert_equiv_all(db0, db7, q_agg, ordered=false)
  assert_eq(r_agg.rows.length(), 1)
  assert_true(@types.value_equiv(r_agg.rows[0][0], Int(5)))
  assert_true(@types.value_equiv(r_agg.rows[0][1], Int(3)))
  assert_true(@types.value_equiv(r_agg.rows[0][2], Int(4)))
  assert_true(@types.value_equiv(r_agg.rows[0][3], Int(11)))
  assert_true(@types.value_equiv(r_agg.rows[0][4], Float(2.75)))

  let q_group =
    #|SELECT COALESCE(l.k, r.k) AS k, COUNT(*) AS cnt,
    #|       COUNT(l.lv) AS lcnt, COUNT(r.rv) AS rcnt
    #|FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k
    #|GROUP BY COALESCE(l.k, r.k)
    #|HAVING COUNT(*) >= 1
    #|ORDER BY k ASC
  let r_group = r10_rj_assert_equiv_all(db0, db7, q_group, ordered=true)
  assert_eq(r_group.rows.length(), 4)
  assert_true(@types.value_equiv(r_group.rows[0][0], Int(2)))
  assert_true(@types.value_equiv(r_group.rows[0][1], Int(2)))
  assert_true(@types.value_equiv(r_group.rows[0][2], Int(2)))
  assert_true(@types.value_equiv(r_group.rows[0][3], Int(2)))
  assert_true(@types.value_equiv(r_group.rows[1][0], Int(3)))
  assert_true(@types.value_equiv(r_group.rows[1][2], Int(0)))
  assert_true(@types.value_equiv(r_group.rows[2][0], Int(4)))
  assert_true(@types.value_equiv(r_group.rows[2][3], Int(1)))
  assert_true(r_group.rows[3][0] is Null)
  assert_true(@types.value_equiv(r_group.rows[3][1], Int(1)))
  assert_true(@types.value_equiv(r_group.rows[3][3], Int(1)))

  // Scalar aggregate over empty RIGHT JOIN input still emits 1 row.
  let q_scalar_empty =
    #|SELECT COUNT(*) AS cnt, SUM(l.k) AS s, AVG(l.k) AS a
    #|FROM adv_rj_l l RIGHT JOIN adv_empty x ON l.k = x.id
  let r_scalar_empty = r10_rj_assert_equiv_all(
    db0,
    db7,
    q_scalar_empty,
    ordered=false,
  )
  assert_eq(r_scalar_empty.rows.length(), 1)
  assert_true(@types.value_equiv(r_scalar_empty.rows[0][0], Int(0)))
  assert_true(r_scalar_empty.rows[0][1] is Null)
  assert_true(r_scalar_empty.rows[0][2] is Null)

  let q_group_empty =
    #|SELECT l.k, COUNT(*) AS cnt
    #|FROM adv_rj_l l RIGHT JOIN adv_empty x ON l.k = x.id
    #|GROUP BY l.k
  let r_group_empty = r10_rj_assert_equiv_all(
    db0,
    db7,
    q_group_empty,
    ordered=false,
  )
  assert_eq(r_group_empty.rows.length(), 0)
}

///|
test "Round 10: RIGHT JOIN inside CTE, derived tables, set-op branches and EXPLAIN labels" {
  let (db0, db7) = r10_rj_setup()

  let q_cte =
    #|WITH cte AS (
    #|  SELECT l.k AS lk, r.k AS rk, r.rv
    #|  FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k
    #|)
    #|SELECT lk, rk, rv FROM cte
    #|ORDER BY COALESCE(rk, 999) ASC, rv ASC, COALESCE(lk, 0) ASC
  let r_cte = r10_rj_assert_equiv_all(db0, db7, q_cte, ordered=true)
  assert_eq(r_cte.rows.length(), 5)
  assert_true(@types.value_equiv(r_cte.rows[0][0], Int(2)))
  assert_true(@types.value_equiv(r_cte.rows[0][1], Int(2)))
  assert_true(@types.value_equiv(r_cte.rows[0][2], Str("R2")))
  assert_true(r_cte.rows[4][0] is Null)
  assert_true(r_cte.rows[4][1] is Null)
  assert_true(@types.value_equiv(r_cte.rows[4][2], Str("RN")))

  let q_derived =
    #|SELECT d.rk, d.rv FROM (
    #|  SELECT l.k AS lk, r.k AS rk, r.rv
    #|  FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k
    #|) d
    #|WHERE d.rk IS NULL OR d.rk = 4
    #|ORDER BY d.rv ASC
  let r_derived = r10_rj_assert_equiv_all(db0, db7, q_derived, ordered=true)
  assert_eq(r_derived.rows.length(), 2)
  assert_true(@types.value_equiv(r_derived.rows[0][0], Int(4)))
  assert_true(@types.value_equiv(r_derived.rows[0][1], Str("R4")))
  assert_true(r_derived.rows[1][0] is Null)
  assert_true(@types.value_equiv(r_derived.rows[1][1], Str("RN")))

  let q_union =
    #|SELECT r.k FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k
    #|UNION
    #|SELECT x.id FROM adv_empty x
    #|ORDER BY 1 ASC
  let r_union = r10_rj_assert_equiv_all(db0, db7, q_union, ordered=true)
  assert_eq(r_union.rows.length(), 4)
  assert_true(@types.value_equiv(r_union.rows[0][0], Int(2)))
  assert_true(@types.value_equiv(r_union.rows[1][0], Int(3)))
  assert_true(@types.value_equiv(r_union.rows[2][0], Int(4)))
  assert_true(r_union.rows[3][0] is Null)

  let q_union_all =
    #|SELECT r.k FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k
    #|UNION ALL
    #|SELECT r.k FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k
  let r_union_all = r10_rj_assert_equiv_all(
    db0,
    db7,
    q_union_all,
    ordered=false,
  )
  assert_eq(r_union_all.rows.length(), 10)

  // RIGHT JOIN inside an IN subquery.
  let q_in_subq =
    #|SELECT l.k FROM adv_rj_l l
    #|WHERE l.k IN (
    #|  SELECT r.k FROM adv_rj_l l2 RIGHT JOIN adv_rj_r r ON l2.k = r.k
    #|)
    #|ORDER BY l.k ASC
  let r_in_subq = r10_rj_assert_equiv_all(db0, db7, q_in_subq, ordered=true)
  assert_eq(r_in_subq.rows.length(), 3)
  assert_true(@types.value_equiv(r_in_subq.rows[0][0], Int(2)))
  assert_true(@types.value_equiv(r_in_subq.rows[1][0], Int(2)))
  assert_true(@types.value_equiv(r_in_subq.rows[2][0], Int(3)))

  // EXPLAIN labels: logical `RIGHT JOIN`, physical `HashJoin(RIGHT JOIN, ..., build=right)`.
  let q_explain = "SELECT l.k, r.rv FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k"
  let plan_o2 = db7.explain(q_explain, level=@plan.OptLevel::O2_Physical)
  assert_true(plan_o2.contains("RIGHT JOIN"))
  assert_true(plan_o2.contains("HashJoin(RIGHT JOIN"))
  assert_true(plan_o2.contains("build=right"))
  assert_true(!plan_o2.contains("MergeJoin(RIGHT JOIN"))
  for
    lv in [
      @plan.OptLevel::O3_DPhypCBO,
      O4_Cascades,
      O5_Vectorized,
      O6_LateMat,
      O7_HolisticFusion,
      O8_CompiledPipeline,
    ] {
    let p = db7.explain(q_explain, level=lv)
    assert_true(p.contains("RIGHT JOIN"))
    assert_true(!p.contains("MergeJoin(RIGHT JOIN"))
  }

  // Non-equi ON falls back to NestedLoopJoin(RIGHT JOIN).
  let plan_nl = db7.explain(
    "SELECT l.k, r.rv FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k < r.k",
    level=@plan.OptLevel::O2_Physical,
  )
  assert_true(plan_nl.contains("NestedLoopJoin(RIGHT JOIN)"))
  assert_true(plan_nl.contains("RIGHT JOIN ON"))

  // EXPLAIN ANALYZE at O7/O8 reports execution stats and still labels RIGHT JOIN.
  let plan_o7 = db7.explain(
    q_explain,
    level=@plan.OptLevel::O7_HolisticFusion,
    analyze=true,
  )
  assert_true(plan_o7.contains("RIGHT JOIN"))
  assert_true(plan_o7.contains("HashJoin(RIGHT JOIN"))
  assert_true(plan_o7.contains("output_rows=5"))

  let plan_o8 = db7.explain(
    q_explain,
    level=@plan.OptLevel::O8_CompiledPipeline,
    analyze=true,
  )
  assert_true(plan_o8.contains("RIGHT JOIN"))
  assert_true(plan_o8.contains("CompiledPipeline(tier=O8)"))
  assert_true(plan_o8.contains("output_rows=5"))

  // USING adds a coalescing ProjectExec above HashJoin(RIGHT JOIN).
  let plan_using = db7.explain(
    "SELECT * FROM a RIGHT JOIN b USING (x)",
    level=@plan.OptLevel::O2_Physical,
  )
  assert_true(plan_using.contains("HashJoin(RIGHT JOIN"))
  assert_true(plan_using.contains("ProjectExec"))

  // WHERE null-rejecting on the nullable left side must NOT promote RIGHT to INNER.
  let plan_a99 = db7.explain(
    (
      #|SELECT l.k, r.k, r.rv
      #|FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k
      #|WHERE l.k IS NOT NULL
      #|ORDER BY r.k ASC, r.rv ASC
    ),
    level=@plan.OptLevel::O1_Rewrite,
  )
  assert_true(plan_a99.contains("RIGHT JOIN"))
  assert_true(!plan_a99.contains("INNER JOIN"))
}

///|
test "Round 10: RIGHT JOIN chained with INNER/LEFT joins and ON-filter preservation" {
  let (db0, db7) = r10_rj_setup()

  // `a LEFT JOIN b ... RIGHT JOIN c ...`
  let q_lr =
    #|SELECT a.id AS aid, b.id AS bid, c.id AS cid
    #|FROM a LEFT JOIN b ON a.x = b.x
    #|RIGHT JOIN c ON b.x = c.x
    #|ORDER BY COALESCE(c.id, 999) ASC, COALESCE(a.id, 999) ASC
  let r_lr = r10_rj_assert_equiv_all(db0, db7, q_lr, ordered=true)
  assert_eq(r_lr.rows.length(), 3)
  assert_true(@types.value_equiv(r_lr.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(r_lr.rows[0][1], Int(1)))
  assert_true(@types.value_equiv(r_lr.rows[0][2], Int(1)))
  assert_true(r_lr.rows[1][0] is Null)
  assert_true(r_lr.rows[1][1] is Null)
  assert_true(@types.value_equiv(r_lr.rows[1][2], Int(2)))
  assert_true(r_lr.rows[2][0] is Null)
  assert_true(@types.value_equiv(r_lr.rows[2][2], Int(5)))

  // `a RIGHT JOIN b ... LEFT JOIN c ...`
  let q_rl =
    #|SELECT a.id AS aid, b.id AS bid, c.id AS cid
    #|FROM a RIGHT JOIN b ON a.x = b.x
    #|LEFT JOIN c ON b.x = c.x
    #|ORDER BY COALESCE(b.id, 999) ASC, COALESCE(c.id, 999) ASC
  let r_rl = r10_rj_assert_equiv_all(db0, db7, q_rl, ordered=true)
  assert_eq(r_rl.rows.length(), 3)
  assert_true(@types.value_equiv(r_rl.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(r_rl.rows[0][1], Int(1)))
  assert_true(@types.value_equiv(r_rl.rows[0][2], Int(1)))
  assert_true(r_rl.rows[1][0] is Null)
  assert_true(@types.value_equiv(r_rl.rows[1][1], Int(2)))
  assert_true(r_rl.rows[1][2] is Null)
  assert_true(r_rl.rows[2][0] is Null)
  assert_true(@types.value_equiv(r_rl.rows[2][1], Int(4)))
  assert_true(r_rl.rows[2][2] is Null)

  // `a RIGHT JOIN b ... INNER JOIN c ...`
  let q_ri =
    #|SELECT a.id AS aid, b.id AS bid, c.id AS cid
    #|FROM a RIGHT JOIN b ON a.x = b.x
    #|INNER JOIN c ON b.x = c.x
    #|ORDER BY b.id ASC
  let r_ri = r10_rj_assert_equiv_all(db0, db7, q_ri, ordered=true)
  assert_eq(r_ri.rows.length(), 1)
  assert_true(@types.value_equiv(r_ri.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(r_ri.rows[0][1], Int(1)))
  assert_true(@types.value_equiv(r_ri.rows[0][2], Int(1)))

  // ON filter on left side never removes right rows.
  let q_on_left =
    #|SELECT l.k AS lk, r.k AS rk, r.rv
    #|FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k AND l.k > 100
    #|ORDER BY COALESCE(r.k, 999) ASC, r.rv ASC
  let r_on_left = r10_rj_assert_equiv_all(db0, db7, q_on_left, ordered=true)
  assert_eq(r_on_left.rows.length(), 4)
  assert_true(r_on_left.rows[0][0] is Null)
  assert_true(@types.value_equiv(r_on_left.rows[0][1], Int(2)))
  assert_true(@types.value_equiv(r_on_left.rows[0][2], Str("R2")))
  assert_true(r_on_left.rows[3][0] is Null)
  assert_true(r_on_left.rows[3][1] is Null)
  assert_true(@types.value_equiv(r_on_left.rows[3][2], Str("RN")))

  // ON filter on right side still preserves right rows as unmatched.
  let q_on_right =
    #|SELECT l.k AS lk, r.k AS rk, r.rv
    #|FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k AND r.rv = 'R2'
    #|ORDER BY COALESCE(r.k, 999) ASC, r.rv ASC
  let r_on_right = r10_rj_assert_equiv_all(db0, db7, q_on_right, ordered=true)
  assert_eq(r_on_right.rows.length(), 5)
  assert_true(@types.value_equiv(r_on_right.rows[0][0], Int(2)))
  assert_true(@types.value_equiv(r_on_right.rows[0][2], Str("R2")))
  assert_true(@types.value_equiv(r_on_right.rows[1][0], Int(2)))
  assert_true(r_on_right.rows[2][0] is Null)
  assert_true(@types.value_equiv(r_on_right.rows[2][1], Int(3)))
  assert_true(r_on_right.rows[3][0] is Null)
  assert_true(@types.value_equiv(r_on_right.rows[3][1], Int(4)))
  assert_true(r_on_right.rows[4][1] is Null)
  assert_true(@types.value_equiv(r_on_right.rows[4][2], Str("RN")))
}

///|
test "Round 10: RIGHT JOIN WHERE filtering and 3VL" {
  let (db0, db7) = r10_rj_setup()

  let q_left_null =
    #|SELECT l.k, r.k, r.rv
    #|FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k
    #|WHERE l.k IS NULL
    #|ORDER BY COALESCE(r.k, 999) ASC, r.rv ASC
  let r_left_null = r10_rj_assert_equiv_all(db0, db7, q_left_null, ordered=true)
  assert_eq(r_left_null.rows.length(), 2)
  assert_true(r_left_null.rows[0][0] is Null)
  assert_true(@types.value_equiv(r_left_null.rows[0][1], Int(4)))
  assert_true(@types.value_equiv(r_left_null.rows[0][2], Str("R4")))
  assert_true(r_left_null.rows[1][1] is Null)
  assert_true(@types.value_equiv(r_left_null.rows[1][2], Str("RN")))

  let q_bx10 =
    #|SELECT a.id, b.id, b.x FROM a RIGHT JOIN b ON a.x = b.x
    #|WHERE b.x = 10
  let r_bx10 = r10_rj_assert_equiv_all(db0, db7, q_bx10, ordered=false)
  assert_eq(r_bx10.rows.length(), 1)
  assert_true(@types.value_equiv(r_bx10.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(r_bx10.rows[0][1], Int(1)))
  assert_true(@types.value_equiv(r_bx10.rows[0][2], Int(10)))

  let q_bx30 =
    #|SELECT a.id, b.id, b.x FROM a RIGHT JOIN b ON a.x = b.x
    #|WHERE b.x = 30
  let r_bx30 = r10_rj_assert_equiv_all(db0, db7, q_bx30, ordered=false)
  assert_eq(r_bx30.rows.length(), 1)
  assert_true(r_bx30.rows[0][0] is Null)
  assert_true(@types.value_equiv(r_bx30.rows[0][1], Int(2)))
  assert_true(@types.value_equiv(r_bx30.rows[0][2], Int(30)))

  let q_ax_null =
    #|SELECT a.id, b.id, b.x FROM a RIGHT JOIN b ON a.x = b.x
    #|WHERE a.x IS NULL
    #|ORDER BY b.id ASC
  let r_ax_null = r10_rj_assert_equiv_all(db0, db7, q_ax_null, ordered=true)
  assert_eq(r_ax_null.rows.length(), 2)
  assert_true(r_ax_null.rows[0][0] is Null)
  assert_true(@types.value_equiv(r_ax_null.rows[0][1], Int(2)))
  assert_true(r_ax_null.rows[1][0] is Null)
  assert_true(@types.value_equiv(r_ax_null.rows[1][1], Int(4)))

  // 3VL: `b.x <> 10` is UNKNOWN for NULL and excludes that row.
  let q_ne =
    #|SELECT a.id, b.id, b.x FROM a RIGHT JOIN b ON a.x = b.x
    #|WHERE b.x <> 10
  let r_ne = r10_rj_assert_equiv_all(db0, db7, q_ne, ordered=false)
  assert_eq(r_ne.rows.length(), 1)
  assert_true(r_ne.rows[0][0] is Null)
  assert_true(@types.value_equiv(r_ne.rows[0][1], Int(2)))
  assert_true(@types.value_equiv(r_ne.rows[0][2], Int(30)))
}

///|
test "Round 10: RIGHT JOIN optimizer equivalence across O0..O8 with ANALYZE stats" {
  let (db0, db7) = r10_rj_setup()
  let queries : Array[String] = [
    (
      #|SELECT l.k AS lk, l.lv, r.k AS rk, r.rv
      #|FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k
      #|ORDER BY COALESCE(r.k, 999) ASC, r.rv ASC, COALESCE(l.lv, '') ASC
    ),
    (
      #|SELECT l.k AS lk, r.k AS rk, r.rv
      #|FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k AND l.lv <> 'L2b'
      #|ORDER BY COALESCE(r.k, 999) ASC, r.rv ASC, COALESCE(l.lv, '') ASC
    ),
    (
      #|SELECT l.k, r.k, r.rv
      #|FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k
      #|WHERE l.k IS NOT NULL
      #|ORDER BY r.k ASC, r.rv ASC
    ),
    (
      #|SELECT l.k, r.k, r.rv
      #|FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k
      #|WHERE r.k >= 3
      #|ORDER BY r.k ASC, r.rv ASC
    ),
    (
      #|SELECT * FROM a RIGHT JOIN b USING (x)
      #|ORDER BY COALESCE(a.id, b.id, 999) ASC
    ),
    (
      #|SELECT x, a.x, b.x FROM a RIGHT JOIN b USING (x)
      #|ORDER BY COALESCE(b.id, 999) ASC
    ),
    (
      #|SELECT * FROM adv_u_l l RIGHT JOIN adv_u_r r USING (k1, k2)
      #|ORDER BY COALESCE(k1, 999) ASC, COALESCE(k2, 999) ASC, COALESCE(rv, '') ASC
    ),
    (
      #|SELECT l.k AS lk, r.k AS rk, m.k1 AS mk, m.mv
      #|FROM adv_rj_l l
      #|RIGHT JOIN adv_rj_r r ON l.k = r.k
      #|RIGHT JOIN adv_u_m m ON r.k = m.k1
      #|ORDER BY COALESCE(m.k1, 999) ASC, COALESCE(r.rv, '') ASC, COALESCE(l.lv, '') ASC
    ),
    (
      #|SELECT l.k, l.lv, x.id
      #|FROM adv_rj_l l RIGHT JOIN adv_empty x ON l.k = x.id
      #|ORDER BY COALESCE(l.k, 999) ASC
    ),
    (
      #|SELECT COALESCE(l.k, r.k) AS k, COUNT(*) AS cnt,
      #|       COUNT(l.lv) AS lcnt, COUNT(r.rv) AS rcnt
      #|FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k
      #|GROUP BY COALESCE(l.k, r.k)
      #|HAVING COUNT(*) >= 1
      #|ORDER BY k ASC
    ),
    (
      #|SELECT a.id AS aid, b.id AS bid, c.id AS cid
      #|FROM a LEFT JOIN b ON a.x = b.x
      #|RIGHT JOIN c ON b.x = c.x
      #|ORDER BY COALESCE(c.id, 999) ASC, COALESCE(a.id, 999) ASC
    ),
    (
      #|SELECT a.id AS aid, b.id AS bid, c.id AS cid
      #|FROM a RIGHT JOIN b ON a.x = b.x
      #|LEFT JOIN c ON b.x = c.x
      #|ORDER BY COALESCE(b.id, 999) ASC, COALESCE(c.id, 999) ASC
    ),
    (
      #|SELECT l.k, r.rv FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k
      #|ORDER BY COALESCE(r.k, 999) ASC, r.rv ASC, COALESCE(l.lv, '') ASC
      #|LIMIT 2 OFFSET 1
    ),
    (
      #|WITH cte AS (
      #|  SELECT l.k AS lk, r.k AS rk, r.rv
      #|  FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k
      #|)
      #|SELECT lk, rk, rv FROM cte
      #|ORDER BY COALESCE(rk, 999) ASC, rv ASC, COALESCE(lk, 0) ASC
    ),
    (
      #|SELECT l.k, r.k, r.rv
      #|FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k < r.k
      #|ORDER BY COALESCE(r.k, 999) ASC, COALESCE(l.k, 0) ASC, r.rv ASC
    ),
    (
      #|SELECT DISTINCT r.k FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k
      #|ORDER BY r.k ASC
    ),
    (
      #|SELECT l.k, r.rv FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k
      #|ORDER BY l.k ASC, r.rv ASC
    ),
  ]
  for q in queries {
    let _ = r10_rj_assert_equiv_all(db0, db7, q, ordered=true)
  }

  // A103: chained 3-way RIGHT JOIN.
  let q_a103 =
    #|SELECT l.k AS lk, r.k AS rk, m.k1 AS mk, m.mv
    #|FROM adv_rj_l l
    #|RIGHT JOIN adv_rj_r r ON l.k = r.k
    #|RIGHT JOIN adv_u_m m ON r.k = m.k1
    #|ORDER BY COALESCE(m.k1, 999) ASC, COALESCE(r.rv, '') ASC, COALESCE(l.lv, '') ASC
  let r103 = r10_rj_assert_equiv_all(db0, db7, q_a103, ordered=true)
  assert_eq(r103.rows.length(), 4)
  assert_true(r103.rows[0][0] is Null)
  assert_true(r103.rows[0][1] is Null)
  assert_true(@types.value_equiv(r103.rows[0][2], Int(1)))
  assert_true(@types.value_equiv(r103.rows[0][3], Str("M1")))
  assert_true(@types.value_equiv(r103.rows[1][0], Int(2)))
  assert_true(@types.value_equiv(r103.rows[1][1], Int(2)))
  assert_true(@types.value_equiv(r103.rows[1][2], Int(2)))
  assert_true(@types.value_equiv(r103.rows[1][3], Str("M2")))
  assert_true(@types.value_equiv(r103.rows[2][0], Int(2)))
  assert_true(@types.value_equiv(r103.rows[2][3], Str("M2")))
  assert_true(@types.value_equiv(r103.rows[3][0], Int(3)))
  assert_true(@types.value_equiv(r103.rows[3][1], Int(3)))
  assert_true(@types.value_equiv(r103.rows[3][2], Int(3)))
  assert_true(@types.value_equiv(r103.rows[3][3], Str("M3")))

  // Non-equi ON uses NestedLoopJoin(RIGHT JOIN) and preserves unmatched right rows.
  let q_nl =
    #|SELECT l.k, r.k, r.rv
    #|FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k < r.k
    #|ORDER BY COALESCE(r.k, 999) ASC, COALESCE(l.k, 0) ASC, r.rv ASC
  let r_nl = r10_rj_assert_equiv_all(db0, db7, q_nl, ordered=true)
  assert_eq(r_nl.rows.length(), 9)
  assert_true(@types.value_equiv(r_nl.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(r_nl.rows[0][1], Int(2)))
  assert_true(r_nl.rows[8][0] is Null)
  assert_true(r_nl.rows[8][1] is Null)
  assert_true(@types.value_equiv(r_nl.rows[8][2], Str("RN")))

  // ORDER BY on the nullable left side must not inherit left input order.
  let q_order_left =
    #|SELECT l.k, r.rv FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k
    #|ORDER BY l.k ASC, r.rv ASC
  let r_order_left = r10_rj_assert_equiv_all(
    db0,
    db7,
    q_order_left,
    ordered=true,
  )
  assert_eq(r_order_left.rows.length(), 5)
  assert_true(@types.value_equiv(r_order_left.rows[0][0], Int(2)))
  assert_true(@types.value_equiv(r_order_left.rows[2][0], Int(3)))
  assert_true(r_order_left.rows[3][0] is Null)
  assert_true(@types.value_equiv(r_order_left.rows[3][1], Str("R4")))
  assert_true(@types.value_equiv(r_order_left.rows[4][1], Str("RN")))

  // Re-run ANALYZE and verify CBO paths still agree.
  let _ = db0.exec_script("ANALYZE;")
  let _ = db7.exec_script("ANALYZE;")
  let _ = r10_rj_assert_equiv_all(db0, db7, q_a103, ordered=true)
}

///|
test "Round 10: RIGHT JOIN optimizer equivalence across O0..O8 without ANALYZE stats" {
  let (db0, db7) = r10_rj_setup_no_stats()
  let queries : Array[String] = [
    (
      #|SELECT l.k AS lk, l.lv, r.k AS rk, r.rv
      #|FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k
      #|ORDER BY COALESCE(r.k, 999) ASC, r.rv ASC, COALESCE(l.lv, '') ASC
    ),
    (
      #|SELECT * FROM a RIGHT JOIN b USING (x)
      #|ORDER BY COALESCE(a.id, b.id, 999) ASC
    ),
    (
      #|SELECT * FROM adv_u_l l RIGHT JOIN adv_u_r r USING (k1, k2)
      #|ORDER BY COALESCE(k1, 999) ASC, COALESCE(k2, 999) ASC, COALESCE(rv, '') ASC
    ),
    (
      #|SELECT l.k, l.lv, x.id
      #|FROM adv_rj_l l RIGHT JOIN adv_empty x ON l.k = x.id
      #|ORDER BY COALESCE(l.k, 999) ASC
    ),
    (
      #|SELECT l.k AS lk, r.k AS rk, m.k1 AS mk, m.mv
      #|FROM adv_rj_l l
      #|RIGHT JOIN adv_rj_r r ON l.k = r.k
      #|RIGHT JOIN adv_u_m m ON r.k = m.k1
      #|ORDER BY COALESCE(m.k1, 999) ASC, COALESCE(r.rv, '') ASC, COALESCE(l.lv, '') ASC
    ),
    (
      #|SELECT COALESCE(l.k, r.k) AS k, COUNT(*) AS cnt,
      #|       COUNT(l.lv) AS lcnt, COUNT(r.rv) AS rcnt
      #|FROM adv_rj_l l RIGHT JOIN adv_rj_r r ON l.k = r.k
      #|GROUP BY COALESCE(l.k, r.k)
      #|ORDER BY k ASC
    ),
  ]
  for q in queries {
    let _ = r10_rj_assert_equiv_all(db0, db7, q, ordered=true)
  }
}

///|
test "Round 10: RIGHT JOIN keyword compatibility for column, alias and table names" {
  let (db0, db7) = r10_rj_setup()

  let r_col = r10_rj_assert_equiv_all(
    db0,
    db7,
    "SELECT right, full FROM kw ORDER BY right",
    ordered=true,
  )
  assert_eq(r_col.rows.length(), 1)
  assert_true(@types.value_equiv(r_col.rows[0][0], Int(7)))
  assert_true(@types.value_equiv(r_col.rows[0][1], Int(8)))

  let r_qual = r10_rj_assert_equiv_all(
    db0,
    db7,
    "SELECT kw.right FROM kw",
    ordered=false,
  )
  assert_eq(r_qual.rows.length(), 1)
  assert_true(@types.value_equiv(r_qual.rows[0][0], Int(7)))

  let r_alias = r10_rj_assert_equiv_all(
    db0,
    db7,
    "SELECT 1 AS right",
    ordered=false,
  )
  assert_eq(r_alias.rows.length(), 1)
  assert_true(@types.value_equiv(r_alias.rows[0][0], Int(1)))

  let r_table = r10_rj_assert_equiv_all(
    db0,
    db7,
    "SELECT x FROM right",
    ordered=false,
  )
  assert_eq(r_table.rows.length(), 1)
  assert_true(@types.value_equiv(r_table.rows[0][0], Int(9)))

  let r_tbl_alias = r10_rj_assert_equiv_all(
    db0,
    db7,
    "SELECT right.x FROM a AS right ORDER BY right.x ASC",
    ordered=true,
  )
  assert_eq(r_tbl_alias.rows.length(), 3)
  assert_true(@types.value_equiv(r_tbl_alias.rows[0][0], Int(10)))
  assert_true(@types.value_equiv(r_tbl_alias.rows[1][0], Int(20)))
  assert_true(r_tbl_alias.rows[2][0] is Null)
}
