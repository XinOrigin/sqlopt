///|
/// Round 9 (`JOIN ... USING (col, ...)`) Deep Audit:
/// 1. Parser AST: `USING (col, ...)` on INNER / LEFT / CROSS joins, rejection of
///    `USING` + `ON`, empty `USING ()`, and `SEMI`/`ANTI` `USING`.
/// 2. Binder semantics: unqualified USING columns resolve once to the left side
///    (coalesced output), qualified `l.col` / `r.col` remain accessible, `SELECT *`
///    suppresses right-side USING columns while `l.*` / `r.*` keep them.
/// 3. Multi-column, chained 3-way, derived-table, alias, GROUP BY / HAVING / ORDER BY,
///    WHERE null-rejection, duplicate `USING (x, x)`, and case-insensitive `USING (X)`.
/// 4. Exact `O0_Baseline === O1 === ... === O7_HolisticFusion` equivalence and
///    stateless live catalog binding across INSERTs.

///|
fn r9_assert_equiv_all(
  db0 : @sqlopt.Database,
  db7 : @sqlopt.Database,
  sql_text : String,
  ordered~ : Bool,
) -> @types.QueryResult raise {
  let r0 = db0.query(sql_text)
  let r7 = db7.query(sql_text)
  assert_true(@types.results_equiv(r0, r7, ordered~))
  for
    lv in [
      @plan.OptLevel::O1_Rewrite,
      O2_Physical,
      O3_DPhypCBO,
      O4_Cascades,
      O5_Vectorized,
      O6_LateMat,
    ] {
    assert_true(
      @types.results_equiv(r0, db7.query_with_level(sql_text, lv), ordered~),
    )
  }
  r7
}

///|
fn r9_setup() -> (@sqlopt.Database, @sqlopt.Database) raise {
  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db7 = @sqlopt.Database::new(level=O7_HolisticFusion)
  let script =
    #|CREATE TABLE a (id INT, x INT, v TEXT);
    #|CREATE TABLE b (id INT, x INT, w TEXT);
    #|CREATE TABLE d (id INT, x INT, z TEXT);
    #|INSERT INTO a VALUES (1, 10, 'a1'), (2, 20, 'a2'), (3, NULL, 'a3');
    #|INSERT INTO b VALUES (1, 10, 'b1'), (2, 30, 'b2'), (4, NULL, 'b4');
    #|INSERT INTO d VALUES (1, 10, 'd1'), (2, 20, 'd2'), (5, 50, 'd5');
    #|CREATE TABLE u_l (k1 INT, k2 INT, lv TEXT);
    #|CREATE TABLE u_r (k1 INT, k2 INT, rv TEXT);
    #|CREATE TABLE u_m (k1 INT, mv TEXT);
    #|INSERT INTO u_l VALUES
    #|  (1, 10, 'L11'), (1, 20, 'L12'), (2, 10, 'L21'),
    #|  (3, 30, 'L31'), (NULL, 10, 'LN1'), (4, NULL, 'L4N');
    #|INSERT INTO u_r VALUES
    #|  (1, 10, 'R11a'), (1, 10, 'R11b'), (1, 30, 'R13'),
    #|  (2, 10, 'R21'), (4, NULL, 'R4N'), (NULL, 10, 'RN1');
    #|INSERT INTO u_m VALUES (1, 'M1'), (2, 'M2'), (3, 'M3');
    #|ANALYZE;
  let _ = db0.exec_script(script)
  let _ = db7.exec_script(script)
  (db0, db7)
}

///|
test "Round 9: parser accepts JOIN ... USING and rejects malformed forms" {
  let sel_inner = @sql.parse_select_sql("SELECT * FROM a JOIN b USING (x)")
  match sel_inner.from[0] {
    @sql.JoinTable(kind~, using_cols~, on_cond~, ..) => {
      assert_true(kind == @sql.JoinKind::Inner)
      assert_eq(using_cols.length(), 1)
      assert_eq(using_cols[0], "x")
      assert_true(on_cond is None)
    }
    _ => fail("Expected JoinTable for INNER JOIN USING")
  }

  let sel_left = @sql.parse_select_sql(
    "SELECT * FROM a LEFT OUTER JOIN b USING (x, y)",
  )
  match sel_left.from[0] {
    @sql.JoinTable(kind~, using_cols~, ..) => {
      assert_true(kind == @sql.JoinKind::Left)
      assert_eq(using_cols.length(), 2)
      assert_eq(using_cols[0], "x")
      assert_eq(using_cols[1], "y")
    }
    _ => fail("Expected JoinTable for LEFT JOIN USING")
  }

  let sel_cross = @sql.parse_select_sql(
    "SELECT * FROM a CROSS JOIN b USING (x)",
  )
  match sel_cross.from[0] {
    @sql.JoinTable(kind~, using_cols~, ..) => {
      assert_true(kind == @sql.JoinKind::Inner)
      assert_eq(using_cols.length(), 1)
    }
    _ => fail("Expected JoinTable for CROSS JOIN USING")
  }

  let dup = @sql.parse_select_sql("SELECT * FROM a JOIN b USING (x, x)")
  match dup.from[0] {
    @sql.JoinTable(using_cols~, ..) => assert_eq(using_cols.length(), 2)
    _ => fail("Expected JoinTable for duplicate USING list")
  }

  let bad_on_after_using = try {
    let _ = @sql.parse_select_sql(
      "SELECT * FROM a JOIN b USING (x) ON a.x = b.x",
    )
    false
  } catch {
    _ => true
  }
  assert_true(bad_on_after_using)

  let bad_using_after_on = try {
    let _ = @sql.parse_select_sql(
      "SELECT * FROM a JOIN b ON a.x = b.x USING (x)",
    )
    false
  } catch {
    _ => true
  }
  assert_true(bad_using_after_on)

  let bad_empty = try {
    let _ = @sql.parse_select_sql("SELECT * FROM a JOIN b USING ()")
    false
  } catch {
    _ => true
  }
  assert_true(bad_empty)

  let bad_semi = try {
    let _ = @sql.parse_select_sql("SELECT * FROM a SEMI JOIN b USING (x)")
    false
  } catch {
    _ => true
  }
  assert_true(bad_semi)
}

///|
test "Round 9: JOIN USING exact INNER/LEFT semantics, wildcards & hidden qualified cols" {
  let (db0, db7) = r9_setup()

  // INNER JOIN USING: right x hidden from SELECT *, row matches on x = 10 only.
  let r_inner = r9_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM a JOIN b USING (x)",
    ordered=false,
  )
  assert_eq(r_inner.columns.length(), 5)
  assert_eq(r_inner.rows.length(), 1)
  assert_true(@types.value_equiv(r_inner.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(r_inner.rows[0][1], Int(10)))
  assert_true(@types.value_equiv(r_inner.rows[0][2], Str("a1")))
  assert_true(@types.value_equiv(r_inner.rows[0][3], Int(1)))
  assert_true(@types.value_equiv(r_inner.rows[0][4], Str("b1")))

  // LEFT JOIN USING: unmatched rows preserved, right side NULL-padded.
  let r_left = r9_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM a LEFT JOIN b USING (x)",
    ordered=false,
  )
  assert_eq(r_left.columns.length(), 5)
  assert_eq(r_left.rows.length(), 3)

  // Unqualified x = left x; qualified b.x is NULL on unmatched LEFT JOIN rows.
  let r_qual = r9_assert_equiv_all(
    db0,
    db7,
    "SELECT x, b.x, a.x FROM a LEFT JOIN b USING (x) ORDER BY a.id ASC",
    ordered=true,
  )
  assert_eq(r_qual.rows.length(), 3)
  assert_true(@types.value_equiv(r_qual.rows[0][0], Int(10)))
  assert_true(@types.value_equiv(r_qual.rows[0][1], Int(10)))
  assert_true(@types.value_equiv(r_qual.rows[0][2], Int(10)))
  assert_true(@types.value_equiv(r_qual.rows[1][0], Int(20)))
  assert_true(r_qual.rows[1][1] is Null)
  assert_true(@types.value_equiv(r_qual.rows[1][2], Int(20)))
  assert_true(r_qual.rows[2][0] is Null)
  assert_true(r_qual.rows[2][1] is Null)
  assert_true(r_qual.rows[2][2] is Null)

  // Table wildcards keep each side's qualified USING column.
  let r_wild = r9_assert_equiv_all(
    db0,
    db7,
    "SELECT a.*, b.* FROM a JOIN b USING (x)",
    ordered=false,
  )
  assert_eq(r_wild.columns.length(), 6)
  assert_eq(r_wild.rows.length(), 1)

  // WHERE on unqualified x vs qualified b.x distinguishes LEFT JOIN semantics.
  let r_where_x = r9_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM a LEFT JOIN b USING (x) WHERE x = 20",
    ordered=false,
  )
  assert_eq(r_where_x.rows.length(), 1)
  assert_true(@types.value_equiv(r_where_x.rows[0][0], Int(2)))
  assert_true(r_where_x.rows[0][3] is Null)

  let r_where_bx = r9_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM a LEFT JOIN b USING (x) WHERE b.x IS NULL",
    ordered=false,
  )
  assert_eq(r_where_bx.rows.length(), 2)

  let r_where_x_null = r9_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM a LEFT JOIN b USING (x) WHERE x IS NULL",
    ordered=false,
  )
  assert_eq(r_where_x_null.rows.length(), 1)
  assert_true(@types.value_equiv(r_where_x_null.rows[0][0], Int(3)))

  let r_where_bx_eq = r9_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM a LEFT JOIN b USING (x) WHERE b.x = 10",
    ordered=false,
  )
  assert_eq(r_where_bx_eq.rows.length(), 1)

  // Duplicate USING list is accepted and deduplicated.
  let r_dup = r9_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM a JOIN b USING (x, x)",
    ordered=false,
  )
  assert_true(@types.results_equiv(r_inner, r_dup, ordered=false))

  // Case-insensitive USING identifier.
  let r_case = r9_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM a JOIN b USING (X)",
    ordered=false,
  )
  assert_true(@types.results_equiv(r_inner, r_case, ordered=false))

  // CROSS JOIN ... USING behaves as an equi-join.
  let r_cross = r9_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM a CROSS JOIN b USING (x)",
    ordered=false,
  )
  assert_true(@types.results_equiv(r_inner, r_cross, ordered=false))
}

///|
test "Round 9: multi-column, chained, derived-table & aggregate USING queries" {
  let (db0, db7) = r9_setup()

  let r_multi_inner = r9_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM u_l l JOIN u_r r USING (k1, k2)",
    ordered=false,
  )
  assert_eq(r_multi_inner.columns.length(), 4)
  assert_eq(r_multi_inner.rows.length(), 3)

  let r_multi_left = r9_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM u_l l LEFT JOIN u_r r USING (k1, k2)",
    ordered=false,
  )
  assert_eq(r_multi_left.columns.length(), 4)
  assert_eq(r_multi_left.rows.length(), 7)

  let q_qual =
    #|SELECT k1, l.k1 AS lk1, r.k1 AS rk1, k2, l.k2 AS lk2, r.k2 AS rk2, lv, rv
    #|FROM u_l l LEFT JOIN u_r r USING (k1, k2)
  let r_qual = r9_assert_equiv_all(db0, db7, q_qual, ordered=false)
  assert_eq(r_qual.columns.length(), 8)
  assert_eq(r_qual.rows.length(), 7)

  // Chained 3-way USING: each right-side key hidden once, output arity 6.
  let q_chain =
    #|SELECT *
    #|FROM u_l l
    #|JOIN u_r r USING (k1)
    #|JOIN u_m m USING (k1)
  let r_chain = r9_assert_equiv_all(db0, db7, q_chain, ordered=false)
  assert_eq(r_chain.columns.length(), 6)
  assert_eq(r_chain.rows.length(), 7)

  let q_chain_left =
    #|SELECT k1, COUNT(*) AS cnt, COUNT(r.k1) AS matched_r, COUNT(m.mv) AS matched_m
    #|FROM u_l l
    #|LEFT JOIN u_r r USING (k1)
    #|LEFT JOIN u_m m USING (k1)
    #|GROUP BY k1
  let r_chain_left = r9_assert_equiv_all(db0, db7, q_chain_left, ordered=false)
  assert_eq(r_chain_left.columns.length(), 4)
  assert_eq(r_chain_left.rows.length(), 5)

  // Derived table joined with USING.
  let q_sub =
    #|SELECT s.k1, s.lv, r.rv
    #|FROM (SELECT k1, lv FROM u_l WHERE k1 IS NOT NULL) AS s
    #|JOIN u_r r USING (k1)
  let r_sub = r9_assert_equiv_all(db0, db7, q_sub, ordered=false)
  assert_eq(r_sub.columns.length(), 3)

  // LEFT JOIN USING + GROUP BY / HAVING / CASE.
  let q_agg =
    #|SELECT l.k1, COUNT(*) AS cnt, SUM(CASE WHEN r.rv IS NULL THEN 1 ELSE 0 END) AS nulls
    #|FROM u_l l
    #|LEFT JOIN u_r r USING (k1)
    #|GROUP BY l.k1
    #|HAVING COUNT(*) >= 1
  let r_agg = r9_assert_equiv_all(db0, db7, q_agg, ordered=false)
  assert_eq(r_agg.columns.length(), 3)

  // ORDER BY alias of unqualified merged USING column.
  let q_order =
    #|SELECT k1 AS kk, r.rv
    #|FROM u_l l
    #|JOIN u_r r USING (k1)
    #|ORDER BY kk ASC, r.rv ASC
  let r_order = r9_assert_equiv_all(db0, db7, q_order, ordered=true)
  assert_eq(r_order.rows.length(), 8)
  assert_true(@types.value_equiv(r_order.rows[0][0], Int(1)))

  // Table aliases on both sides.
  let r_alias = r9_assert_equiv_all(
    db0,
    db7,
    "SELECT aa.x, bb.x FROM a AS aa JOIN b AS bb USING (x)",
    ordered=false,
  )
  assert_eq(r_alias.rows.length(), 1)
}

///|
test "Round 9: USING binder errors & stateless live catalog binding" {
  let (db0, db7) = r9_setup()

  // Missing USING column on one side must raise BindError.
  let missing = try {
    let _ = db7.query("SELECT * FROM a JOIN b USING (nonexistent)")
    false
  } catch {
    _ => true
  }
  assert_true(missing)

  // Non-USING duplicate column remains ambiguous for unqualified references.
  let ambiguous = try {
    let _ = db7.query("SELECT id FROM a JOIN b USING (x)")
    false
  } catch {
    _ => true
  }
  assert_true(ambiguous)

  // Qualified hidden column resolves without ambiguity.
  let r_hidden = r9_assert_equiv_all(
    db0,
    db7,
    "SELECT b.x FROM a JOIN b USING (x)",
    ordered=false,
  )
  assert_eq(r_hidden.rows.length(), 1)
  assert_true(@types.value_equiv(r_hidden.rows[0][0], Int(10)))

  // Live catalog binding: INSERT after a USING query must be visible on the next call.
  let q = "SELECT * FROM a JOIN b USING (x)"
  let before = db7.query(q)
  assert_eq(before.rows.length(), 1)
  let _ = db0.exec_script("INSERT INTO a VALUES (4, 40, 'a4');")
  let _ = db7.exec_script("INSERT INTO a VALUES (4, 40, 'a4');")
  let _ = db0.exec_script("INSERT INTO b VALUES (5, 40, 'b5');")
  let _ = db7.exec_script("INSERT INTO b VALUES (5, 40, 'b5');")
  let after = db7.query(q)
  assert_eq(after.rows.length(), 2)
  assert_true(@types.results_equiv(db0.query(q), after, ordered=false))
}
