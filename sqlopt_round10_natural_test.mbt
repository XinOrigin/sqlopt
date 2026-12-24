///|
/// Round 10 (`NATURAL [INNER | LEFT [OUTER] | CROSS] JOIN` + `USING` convergence):
/// 1. Lexer/parser: `NATURAL` keyword, join-kind mapping (`CROSS` -> `Inner`),
///    exact rejection of `ON`/`USING`, `SEMI`/`ANTI`, and missing join keyword,
///    plus `NATURAL` usable as an identifier/column/alias.
/// 2. Binder semantics: visible-column common-key detection in left-table order
///    (case-insensitive, deduplicated), merged output column order, qualified
///    `l.b`/`r.b` vs unqualified merged `b`, wildcards, no-common-column cross
///    product, NULL common keys, chained/mixed/derived/CTE joins.
/// 3. Exact `O0_Baseline === O1 === ... === O8_CompiledPipeline` equivalence via
///    `db.query_with_level` + `@types.results_equiv` on every query.

///|
fn r10_nat_assert_equiv_all(
  db0 : @sqlopt.Database,
  db7 : @sqlopt.Database,
  sql_text : String,
  ordered~ : Bool,
) -> @types.QueryResult raise {
  let r0 = db0.query_with_level(sql_text, O0_Baseline)
  assert_true(
    @types.results_equiv(
      r0,
      db7.query_with_level(sql_text, O0_Baseline),
      ordered~,
    ),
  )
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
    assert_true(
      @types.results_equiv(r0, db7.query_with_level(sql_text, lv), ordered~),
    )
  }
  r0
}

///|
fn r10_nat_setup() -> (@sqlopt.Database, @sqlopt.Database) raise {
  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db7 = @sqlopt.Database::new(level=O7_HolisticFusion)
  let script =
    #|CREATE TABLE adv_nat_l (a INT, b INT, x TEXT);
    #|CREATE TABLE adv_nat_r (b INT, c INT, y TEXT);
    #|CREATE TABLE adv_nat_none (z INT);
    #|INSERT INTO adv_nat_l VALUES (1, 2, 'x1'), (1, 3, 'x3'), (2, 3, 'x2'), (3, 4, 'x4');
    #|INSERT INTO adv_nat_r VALUES (2, 9, 'y1'), (3, 7, 'y3'), (3, 8, 'y2');
    #|INSERT INTO adv_nat_none VALUES (10), (20);
    #|CREATE TABLE nat_null_l (k INT, lv TEXT);
    #|CREATE TABLE nat_null_r (k INT, rv TEXT);
    #|INSERT INTO nat_null_l VALUES (1, 'L1'), (NULL, 'LN'), (2, 'L2');
    #|INSERT INTO nat_null_r VALUES (1, 'R1'), (NULL, 'RN'), (3, 'R3');
    #|CREATE TABLE nat_chain_a (k1 INT, k2 INT, av TEXT);
    #|CREATE TABLE nat_chain_b (k1 INT, k2 INT, bv TEXT);
    #|CREATE TABLE nat_chain_c (k1 INT, k2 INT, cv TEXT);
    #|INSERT INTO nat_chain_a VALUES (1, 10, 'a1'), (1, 20, 'a2'), (2, 10, 'a3');
    #|INSERT INTO nat_chain_b VALUES (1, 10, 'b1'), (1, 20, 'b2'), (3, 10, 'b3');
    #|INSERT INTO nat_chain_c VALUES (1, 10, 'c1'), (2, 10, 'c2'), (1, 30, 'c3');
    #|CREATE TABLE nat_empty_l (k INT, lv TEXT);
    #|CREATE TABLE nat_empty_r (m INT, rv TEXT);
    #|CREATE TABLE nat_ci_l (ID INT, X INT, lv TEXT);
    #|CREATE TABLE nat_ci_r (id INT, x INT, rv TEXT);
    #|INSERT INTO nat_ci_l VALUES (1, 10, 'L1'), (2, 20, 'L2');
    #|INSERT INTO nat_ci_r VALUES (1, 10, 'R1'), (2, 30, 'R2');
    #|CREATE TABLE nat_natural (natural INT, v TEXT);
    #|INSERT INTO nat_natural VALUES (7, 'n7');
    #|CREATE TABLE natural (x INT, y INT);
    #|INSERT INTO natural VALUES (1, 2);
    #|ANALYZE;
  let _ = db0.exec_script(script)
  let _ = db7.exec_script(script)
  (db0, db7)
}

///|
fn r10_nat_parse_error(sql_text : String) -> String {
  try {
    let _ = @sql.parse_select_sql(sql_text)
    ""
  } catch {
    e => e.message()
  }
}

///|
fn r10_nat_query_error(db : @sqlopt.Database, sql_text : String) -> String {
  try {
    let _ = db.query(sql_text)
    ""
  } catch {
    e => e.message()
  }
}

///|
test "Round 10: NATURAL JOIN parser AST, join kinds and exact errors" {
  let inner = @sql.parse_select_sql("SELECT * FROM a NATURAL JOIN b")
  match inner.from[0] {
    @sql.JoinTable(kind~, natural~, using_cols~, on_cond~, ..) => {
      assert_true(kind == @sql.JoinKind::Inner)
      assert_true(natural)
      assert_eq(using_cols.length(), 0)
      assert_true(on_cond is None)
    }
    _ => fail("Expected JoinTable for NATURAL JOIN")
  }

  let inner_kw = @sql.parse_select_sql("SELECT * FROM a NATURAL INNER JOIN b")
  match inner_kw.from[0] {
    @sql.JoinTable(kind~, natural~, ..) => {
      assert_true(kind == @sql.JoinKind::Inner)
      assert_true(natural)
    }
    _ => fail("Expected JoinTable for NATURAL INNER JOIN")
  }

  let left = @sql.parse_select_sql("SELECT * FROM a NATURAL LEFT JOIN b")
  match left.from[0] {
    @sql.JoinTable(kind~, natural~, ..) => {
      assert_true(kind == @sql.JoinKind::Left)
      assert_true(natural)
    }
    _ => fail("Expected JoinTable for NATURAL LEFT JOIN")
  }

  let left_outer = @sql.parse_select_sql(
    "SELECT * FROM a NATURAL LEFT OUTER JOIN b",
  )
  match left_outer.from[0] {
    @sql.JoinTable(kind~, natural~, ..) => {
      assert_true(kind == @sql.JoinKind::Left)
      assert_true(natural)
    }
    _ => fail("Expected JoinTable for NATURAL LEFT OUTER JOIN")
  }

  let cross = @sql.parse_select_sql("SELECT * FROM a NATURAL CROSS JOIN b")
  match cross.from[0] {
    @sql.JoinTable(kind~, natural~, ..) => {
      assert_true(kind == @sql.JoinKind::Inner)
      assert_true(natural)
    }
    _ => fail("Expected JoinTable for NATURAL CROSS JOIN")
  }

  let plain = @sql.parse_select_sql("SELECT * FROM a JOIN b USING (x)")
  match plain.from[0] {
    @sql.JoinTable(kind~, natural~, using_cols~, ..) => {
      assert_true(kind == @sql.JoinKind::Inner)
      assert_false(natural)
      assert_eq(using_cols.length(), 1)
    }
    _ => fail("Expected JoinTable for JOIN USING")
  }

  let on_join = @sql.parse_select_sql(
    "SELECT * FROM a LEFT JOIN b ON a.x = b.x",
  )
  match on_join.from[0] {
    @sql.JoinTable(kind~, natural~, ..) => {
      assert_true(kind == @sql.JoinKind::Left)
      assert_false(natural)
    }
    _ => fail("Expected JoinTable for LEFT JOIN ON")
  }

  let msg_on = r10_nat_parse_error(
    "SELECT * FROM a NATURAL JOIN b ON a.x = b.x",
  )
  assert_true(
    msg_on.contains("a NATURAL join may not have an ON or USING clause"),
  )
  let msg_using = r10_nat_parse_error(
    "SELECT * FROM a NATURAL LEFT JOIN b USING (x)",
  )
  assert_true(
    msg_using.contains("a NATURAL join may not have an ON or USING clause"),
  )
  let msg_cross_using = r10_nat_parse_error(
    "SELECT * FROM a NATURAL CROSS JOIN b USING (x)",
  )
  assert_true(
    msg_cross_using.contains(
      "a NATURAL join may not have an ON or USING clause",
    ),
  )
  let msg_semi = r10_nat_parse_error("SELECT * FROM a NATURAL SEMI JOIN b")
  assert_true(msg_semi.contains("NATURAL is not supported for SEMI/ANTI JOIN"))
  let msg_anti = r10_nat_parse_error("SELECT * FROM a NATURAL ANTI JOIN b")
  assert_true(msg_anti.contains("NATURAL is not supported for SEMI/ANTI JOIN"))
  let msg_missing = r10_nat_parse_error("SELECT * FROM a NATURAL b")
  assert_true(msg_missing.contains("Expected keyword JOIN after NATURAL"))
  let msg_eof = r10_nat_parse_error("SELECT * FROM a NATURAL")
  assert_true(msg_eof.contains("Expected keyword JOIN after NATURAL"))

  // `NATURAL` remains usable as an identifier, column, alias and qualifier.
  let toks = @sql.tokenize("SELECT natural FROM t")
  assert_true(toks[1] is @sql.Token::Kw("NATURAL"))
  let sel_col = @sql.parse_select_sql("SELECT natural FROM t")
  match sel_col.projections[0] {
    @sql.ExprItem(expr=@sql.ColRef(table=None, name~), ..) =>
      assert_eq(name, "natural")
    _ => fail("Expected ColRef for natural column")
  }
  let sel_qual = @sql.parse_select_sql("SELECT t.natural FROM t")
  match sel_qual.projections[0] {
    @sql.ExprItem(expr=@sql.ColRef(table=Some(t), name~), ..) => {
      assert_eq(t, "t")
      assert_eq(name, "natural")
    }
    _ => fail("Expected qualified ColRef for t.natural")
  }
  let sel_alias = @sql.parse_select_sql("SELECT 1 AS natural")
  match sel_alias.projections[0] {
    @sql.ExprItem(item_alias=Some(a), ..) => assert_eq(a, "natural")
    _ => fail("Expected natural alias")
  }
  let sel_tbl_alias = @sql.parse_select_sql("SELECT * FROM t AS natural")
  match sel_tbl_alias.from[0] {
    @sql.BaseTable(name~, tbl_alias~) => {
      assert_eq(name, "t")
      assert_eq(tbl_alias, Some("natural"))
    }
    _ => fail("Expected BaseTable with natural alias")
  }
}

///|
test "Round 10: NATURAL JOIN inner multi-common columns (A152)" {
  let (db0, db7) = r10_nat_setup()
  let q =
    #|SELECT * FROM adv_nat_l NATURAL JOIN adv_nat_r
    #|ORDER BY a ASC, b ASC, x ASC, c ASC, y ASC
  let r = r10_nat_assert_equiv_all(db0, db7, q, ordered=true)
  assert_eq(r.columns.length(), 5)
  assert_eq(r.columns[0], "a")
  assert_eq(r.columns[1], "b")
  assert_eq(r.columns[2], "x")
  assert_eq(r.columns[3], "c")
  assert_eq(r.columns[4], "y")
  assert_eq(r.rows.length(), 5)
  let expected : Array[Array[@types.Value]] = [
    [Int(1), Int(2), Str("x1"), Int(9), Str("y1")],
    [Int(1), Int(3), Str("x3"), Int(7), Str("y3")],
    [Int(1), Int(3), Str("x3"), Int(8), Str("y2")],
    [Int(2), Int(3), Str("x2"), Int(7), Str("y3")],
    [Int(2), Int(3), Str("x2"), Int(8), Str("y2")],
  ]
  for i in 0..<5 {
    for j in 0..<5 {
      assert_true(@types.value_equiv(r.rows[i][j], expected[i][j]))
    }
  }

  let q_inner =
    #|SELECT * FROM adv_nat_l NATURAL INNER JOIN adv_nat_r
    #|ORDER BY a ASC, b ASC, x ASC, c ASC, y ASC
  let r_inner = r10_nat_assert_equiv_all(db0, db7, q_inner, ordered=true)
  assert_true(@types.results_equiv(r, r_inner, ordered=true))

  let q_cross =
    #|SELECT * FROM adv_nat_l NATURAL CROSS JOIN adv_nat_r
    #|ORDER BY a ASC, b ASC, x ASC, c ASC, y ASC
  let r_cross = r10_nat_assert_equiv_all(db0, db7, q_cross, ordered=true)
  assert_true(@types.results_equiv(r, r_cross, ordered=true))

  let q_alias =
    #|SELECT * FROM adv_nat_l l NATURAL JOIN adv_nat_r r
    #|ORDER BY a ASC, b ASC, x ASC, c ASC, y ASC
  let r_alias = r10_nat_assert_equiv_all(db0, db7, q_alias, ordered=true)
  assert_true(@types.results_equiv(r, r_alias, ordered=true))
}

///|
test "Round 10: NATURAL LEFT JOIN unmatched rows and NULL common keys (A153)" {
  let (db0, db7) = r10_nat_setup()
  let q =
    #|SELECT * FROM adv_nat_l NATURAL LEFT JOIN adv_nat_r
    #|ORDER BY a ASC, b ASC, x ASC, COALESCE(c, 999) ASC, COALESCE(y, '') ASC
  let r = r10_nat_assert_equiv_all(db0, db7, q, ordered=true)
  assert_eq(r.columns.length(), 5)
  assert_eq(r.rows.length(), 6)
  let last = r.rows[5]
  assert_true(@types.value_equiv(last[0], Int(3)))
  assert_true(@types.value_equiv(last[1], Int(4)))
  assert_true(@types.value_equiv(last[2], Str("x4")))
  assert_true(last[3] is Null)
  assert_true(last[4] is Null)

  let q_outer =
    #|SELECT * FROM adv_nat_l NATURAL LEFT OUTER JOIN adv_nat_r
    #|ORDER BY a ASC, b ASC, x ASC, COALESCE(c, 999) ASC, COALESCE(y, '') ASC
  let r_outer = r10_nat_assert_equiv_all(db0, db7, q_outer, ordered=true)
  assert_true(@types.results_equiv(r, r_outer, ordered=true))

  // NULL = NULL does not match in NATURAL JOIN.
  let q_null_inner = "SELECT * FROM nat_null_l NATURAL JOIN nat_null_r"
  let r_null_inner = r10_nat_assert_equiv_all(
    db0,
    db7,
    q_null_inner,
    ordered=false,
  )
  assert_eq(r_null_inner.rows.length(), 1)
  assert_true(@types.value_equiv(r_null_inner.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(r_null_inner.rows[0][1], Str("L1")))
  assert_true(@types.value_equiv(r_null_inner.rows[0][2], Str("R1")))

  // NULL common-key rows survive as unmatched rows under NATURAL LEFT JOIN.
  let q_null_left = "SELECT * FROM nat_null_l NATURAL LEFT JOIN nat_null_r ORDER BY lv ASC"
  let r_null_left = r10_nat_assert_equiv_all(
    db0,
    db7,
    q_null_left,
    ordered=true,
  )
  assert_eq(r_null_left.rows.length(), 3)
  let mut saw_null_row = false
  let mut saw_unmatched_two = false
  for row in r_null_left.rows {
    if row[0] is Null && row[1] is Str("LN") && row[2] is Null {
      saw_null_row = true
    }
    if row[0] is Int(2) && row[1] is Str("L2") && row[2] is Null {
      saw_unmatched_two = true
    }
  }
  assert_true(saw_null_row)
  assert_true(saw_unmatched_two)

  let q_qual =
    #|SELECT k, l.k, r.k, l.lv, r.rv
    #|FROM nat_null_l l NATURAL LEFT JOIN nat_null_r r
    #|ORDER BY l.lv ASC
  let r_qual = r10_nat_assert_equiv_all(db0, db7, q_qual, ordered=true)
  assert_eq(r_qual.rows.length(), 3)
  for row in r_qual.rows {
    if row[3] is Str("L2") {
      assert_true(@types.value_equiv(row[0], Int(2)))
      assert_true(@types.value_equiv(row[1], Int(2)))
      assert_true(row[2] is Null)
    }
    if row[3] is Str("LN") {
      assert_true(row[0] is Null)
      assert_true(row[1] is Null)
      assert_true(row[2] is Null)
    }
  }

  let q_where_k = "SELECT * FROM nat_null_l NATURAL LEFT JOIN nat_null_r WHERE k IS NULL"
  let r_where_k = r10_nat_assert_equiv_all(db0, db7, q_where_k, ordered=false)
  assert_eq(r_where_k.rows.length(), 1)
  assert_true(r_where_k.rows[0][0] is Null)

  let q_where_rk = "SELECT * FROM nat_null_l l NATURAL LEFT JOIN nat_null_r r WHERE r.k IS NULL"
  let r_where_rk = r10_nat_assert_equiv_all(db0, db7, q_where_rk, ordered=false)
  assert_eq(r_where_rk.rows.length(), 2)

  let q_where_eq = "SELECT * FROM nat_null_l NATURAL LEFT JOIN nat_null_r WHERE k = 1"
  let r_where_eq = r10_nat_assert_equiv_all(db0, db7, q_where_eq, ordered=false)
  assert_eq(r_where_eq.rows.length(), 1)
}

///|
test "Round 10: NATURAL JOIN no common columns degenerates to cross product (A154)" {
  let (db0, db7) = r10_nat_setup()
  let q =
    #|SELECT * FROM adv_nat_l NATURAL JOIN adv_nat_none
    #|ORDER BY a ASC, b ASC, x ASC, z ASC
  let r = r10_nat_assert_equiv_all(db0, db7, q, ordered=true)
  assert_eq(r.columns.length(), 4)
  assert_eq(r.columns[0], "a")
  assert_eq(r.columns[1], "b")
  assert_eq(r.columns[2], "x")
  assert_eq(r.columns[3], "z")
  assert_eq(r.rows.length(), 8)
  assert_true(@types.value_equiv(r.rows[0][3], Int(10)))
  assert_true(@types.value_equiv(r.rows[1][3], Int(20)))

  let q_one = "SELECT * FROM (SELECT 1 AS a) x NATURAL JOIN (SELECT 2 AS b) y"
  let r_one = r10_nat_assert_equiv_all(db0, db7, q_one, ordered=false)
  assert_eq(r_one.columns.length(), 2)
  assert_eq(r_one.rows.length(), 1)
  assert_true(@types.value_equiv(r_one.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(r_one.rows[0][1], Int(2)))

  let q_left_empty_r = "SELECT * FROM (SELECT 1 AS a) x NATURAL LEFT JOIN (SELECT 2 AS b WHERE 0) y"
  let r_left_empty_r = r10_nat_assert_equiv_all(
    db0,
    db7,
    q_left_empty_r,
    ordered=false,
  )
  assert_eq(r_left_empty_r.rows.length(), 1)
  assert_true(@types.value_equiv(r_left_empty_r.rows[0][0], Int(1)))
  assert_true(r_left_empty_r.rows[0][1] is Null)

  let q_left_empty_l = "SELECT * FROM (SELECT 1 AS a WHERE 0) x NATURAL LEFT JOIN (SELECT 2 AS b) y"
  let r_left_empty_l = r10_nat_assert_equiv_all(
    db0,
    db7,
    q_left_empty_l,
    ordered=false,
  )
  assert_eq(r_left_empty_l.columns.length(), 2)
  assert_eq(r_left_empty_l.rows.length(), 0)

  let q_empty_inner = "SELECT * FROM nat_empty_l NATURAL JOIN nat_empty_r"
  let r_empty_inner = r10_nat_assert_equiv_all(
    db0,
    db7,
    q_empty_inner,
    ordered=false,
  )
  assert_eq(r_empty_inner.columns.length(), 4)
  assert_eq(r_empty_inner.rows.length(), 0)

  let q_empty_left = "SELECT * FROM nat_empty_l NATURAL LEFT JOIN nat_empty_r"
  let r_empty_left = r10_nat_assert_equiv_all(
    db0,
    db7,
    q_empty_left,
    ordered=false,
  )
  assert_eq(r_empty_left.rows.length(), 0)

  let q_left_empty_base = "SELECT * FROM nat_null_l NATURAL LEFT JOIN nat_empty_r ORDER BY lv ASC"
  let r_left_empty_base = r10_nat_assert_equiv_all(
    db0,
    db7,
    q_left_empty_base,
    ordered=true,
  )
  assert_eq(r_left_empty_base.columns.length(), 4)
  assert_eq(r_left_empty_base.rows.length(), 3)
  for row in r_left_empty_base.rows {
    assert_true(row[2] is Null)
    assert_true(row[3] is Null)
  }

  let q_agg =
    #|SELECT z, COUNT(*) AS cnt FROM adv_nat_l NATURAL JOIN adv_nat_none
    #|GROUP BY z ORDER BY z ASC
  let r_agg = r10_nat_assert_equiv_all(db0, db7, q_agg, ordered=true)
  assert_eq(r_agg.rows.length(), 2)
  assert_true(@types.value_equiv(r_agg.rows[0][0], Int(10)))
  assert_true(@types.value_equiv(r_agg.rows[0][1], Int(4)))
  assert_true(@types.value_equiv(r_agg.rows[1][0], Int(20)))
  assert_true(@types.value_equiv(r_agg.rows[1][1], Int(4)))

  let q_limit =
    #|SELECT * FROM adv_nat_l NATURAL JOIN adv_nat_none
    #|ORDER BY a ASC, b ASC, x ASC, z ASC LIMIT 3 OFFSET 2
  let r_limit = r10_nat_assert_equiv_all(db0, db7, q_limit, ordered=true)
  assert_eq(r_limit.rows.length(), 3)
  assert_true(@types.value_equiv(r_limit.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(r_limit.rows[0][3], Int(10)))
}

///|
test "Round 10: NATURAL JOIN qualified/unqualified access and wildcards (A155)" {
  let (db0, db7) = r10_nat_setup()
  let q =
    #|SELECT b, l.a, l.x, r.y
    #|FROM adv_nat_l l NATURAL JOIN adv_nat_r r
    #|WHERE b = 3
    #|ORDER BY l.a ASC, l.x ASC, r.y ASC
  let r = r10_nat_assert_equiv_all(db0, db7, q, ordered=true)
  assert_eq(r.columns.length(), 4)
  assert_eq(r.rows.length(), 4)
  let expected : Array[Array[@types.Value]] = [
    [Int(3), Int(1), Str("x3"), Str("y2")],
    [Int(3), Int(1), Str("x3"), Str("y3")],
    [Int(3), Int(2), Str("x2"), Str("y2")],
    [Int(3), Int(2), Str("x2"), Str("y3")],
  ]
  for i in 0..<4 {
    for j in 0..<4 {
      assert_true(@types.value_equiv(r.rows[i][j], expected[i][j]))
    }
  }

  let q_star =
    #|SELECT * FROM adv_nat_l l NATURAL JOIN adv_nat_r r
    #|ORDER BY a ASC, b ASC, x ASC, c ASC, y ASC
  let r_star = r10_nat_assert_equiv_all(db0, db7, q_star, ordered=true)
  assert_eq(r_star.columns.length(), 5)
  assert_eq(r_star.rows.length(), 5)

  let q_wild =
    #|SELECT l.*, r.* FROM adv_nat_l l NATURAL JOIN adv_nat_r r
    #|ORDER BY l.a ASC, l.b ASC, l.x ASC, r.c ASC, r.y ASC
  let r_wild = r10_nat_assert_equiv_all(db0, db7, q_wild, ordered=true)
  assert_eq(r_wild.columns.length(), 6)
  assert_eq(r_wild.columns[0], "a")
  assert_eq(r_wild.columns[1], "b")
  assert_eq(r_wild.columns[2], "x")
  assert_eq(r_wild.columns[3], "b")
  assert_eq(r_wild.columns[4], "c")
  assert_eq(r_wild.columns[5], "y")
  assert_eq(r_wild.rows.length(), 5)
  for row in r_wild.rows {
    assert_true(@types.value_equiv(row[1], row[3]))
  }

  let q_lwild = "SELECT l.* FROM adv_nat_l l NATURAL JOIN adv_nat_r r"
  let r_lwild = r10_nat_assert_equiv_all(db0, db7, q_lwild, ordered=false)
  assert_eq(r_lwild.columns.length(), 3)
  assert_eq(r_lwild.rows.length(), 5)

  let q_rwild = "SELECT r.* FROM adv_nat_l l NATURAL JOIN adv_nat_r r"
  let r_rwild = r10_nat_assert_equiv_all(db0, db7, q_rwild, ordered=false)
  assert_eq(r_rwild.columns.length(), 3)
  assert_eq(r_rwild.rows.length(), 5)

  let q_qual_left =
    #|SELECT l.b, r.b, b FROM adv_nat_l l NATURAL LEFT JOIN adv_nat_r r
    #|ORDER BY l.a ASC, l.b ASC, l.x ASC, COALESCE(r.y, '') ASC
  let r_qual_left = r10_nat_assert_equiv_all(
    db0,
    db7,
    q_qual_left,
    ordered=true,
  )
  assert_eq(r_qual_left.rows.length(), 6)
  let unmatched = r_qual_left.rows[5]
  assert_true(@types.value_equiv(unmatched[0], Int(4)))
  assert_true(unmatched[1] is Null)
  assert_true(@types.value_equiv(unmatched[2], Int(4)))

  let q_where_lb =
    #|SELECT l.b FROM adv_nat_l l NATURAL JOIN adv_nat_r r
    #|WHERE l.b = 3
  let r_where_lb = r10_nat_assert_equiv_all(db0, db7, q_where_lb, ordered=false)
  assert_eq(r_where_lb.rows.length(), 4)

  let q_where_rb =
    #|SELECT r.b FROM adv_nat_l l NATURAL JOIN adv_nat_r r
    #|WHERE r.b = 3
  let r_where_rb = r10_nat_assert_equiv_all(db0, db7, q_where_rb, ordered=false)
  assert_eq(r_where_rb.rows.length(), 4)

  let q_where_both =
    #|SELECT * FROM adv_nat_l l NATURAL JOIN adv_nat_r r
    #|WHERE l.b = 3 AND r.b = 3
  let r_where_both = r10_nat_assert_equiv_all(
    db0,
    db7,
    q_where_both,
    ordered=false,
  )
  assert_eq(r_where_both.rows.length(), 4)

  let q_group =
    #|SELECT b, COUNT(*) AS cnt, SUM(c) AS sc
    #|FROM adv_nat_l NATURAL JOIN adv_nat_r
    #|GROUP BY b ORDER BY b ASC
  let r_group = r10_nat_assert_equiv_all(db0, db7, q_group, ordered=true)
  assert_eq(r_group.rows.length(), 2)
  assert_true(@types.value_equiv(r_group.rows[0][0], Int(2)))
  assert_true(@types.value_equiv(r_group.rows[0][1], Int(1)))
  assert_true(@types.value_equiv(r_group.rows[0][2], Int(9)))
  assert_true(@types.value_equiv(r_group.rows[1][0], Int(3)))
  assert_true(@types.value_equiv(r_group.rows[1][1], Int(4)))
  assert_true(@types.value_equiv(r_group.rows[1][2], Int(30)))

  let q_order_alias =
    #|SELECT b AS kk, l.a, l.x
    #|FROM adv_nat_l l NATURAL JOIN adv_nat_r r
    #|ORDER BY kk ASC, l.a ASC, l.x ASC
  let r_order_alias = r10_nat_assert_equiv_all(
    db0,
    db7,
    q_order_alias,
    ordered=true,
  )
  assert_eq(r_order_alias.rows.length(), 5)
  assert_true(@types.value_equiv(r_order_alias.rows[0][0], Int(2)))
  assert_true(@types.value_equiv(r_order_alias.rows[4][0], Int(3)))
}

///|
test "Round 10: NATURAL JOIN chained, mixed with USING/ON, derived tables and CTEs" {
  let (db0, db7) = r10_nat_setup()
  let q_chain =
    #|SELECT * FROM nat_chain_a NATURAL JOIN nat_chain_b NATURAL JOIN nat_chain_c
    #|ORDER BY k1 ASC, k2 ASC
  let r_chain = r10_nat_assert_equiv_all(db0, db7, q_chain, ordered=true)
  assert_eq(r_chain.columns.length(), 5)
  assert_eq(r_chain.rows.length(), 1)
  assert_true(@types.value_equiv(r_chain.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(r_chain.rows[0][1], Int(10)))
  assert_true(@types.value_equiv(r_chain.rows[0][2], Str("a1")))
  assert_true(@types.value_equiv(r_chain.rows[0][3], Str("b1")))
  assert_true(@types.value_equiv(r_chain.rows[0][4], Str("c1")))

  let q_chain_left =
    #|SELECT * FROM nat_chain_a NATURAL LEFT JOIN nat_chain_b
    #|NATURAL LEFT JOIN nat_chain_c
    #|ORDER BY k1 ASC, k2 ASC
  let r_chain_left = r10_nat_assert_equiv_all(
    db0,
    db7,
    q_chain_left,
    ordered=true,
  )
  assert_eq(r_chain_left.columns.length(), 5)
  assert_eq(r_chain_left.rows.length(), 3)
  assert_true(@types.value_equiv(r_chain_left.rows[0][4], Str("c1")))
  assert_true(r_chain_left.rows[1][4] is Null)
  assert_true(r_chain_left.rows[2][3] is Null)
  assert_true(@types.value_equiv(r_chain_left.rows[2][4], Str("c2")))

  let q_mixed_using =
    #|SELECT * FROM nat_chain_a a JOIN nat_chain_b b USING (k1)
    #|NATURAL JOIN nat_chain_c c
    #|ORDER BY a.k1 ASC, a.k2 ASC, c.k2 ASC
  let r_mixed_using = r10_nat_assert_equiv_all(
    db0,
    db7,
    q_mixed_using,
    ordered=true,
  )
  assert_eq(r_mixed_using.columns.length(), 6)
  assert_eq(r_mixed_using.rows.length(), 2)
  assert_true(@types.value_equiv(r_mixed_using.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(r_mixed_using.rows[0][1], Int(10)))
  assert_true(@types.value_equiv(r_mixed_using.rows[0][3], Int(10)))
  assert_true(@types.value_equiv(r_mixed_using.rows[0][5], Str("c1")))
  assert_true(@types.value_equiv(r_mixed_using.rows[1][3], Int(20)))
  assert_true(@types.value_equiv(r_mixed_using.rows[1][5], Str("c1")))

  let q_mixed_on =
    #|SELECT * FROM nat_chain_a a NATURAL JOIN nat_chain_b b
    #|JOIN nat_chain_c c ON b.k1 = c.k1 AND b.k2 = c.k2
    #|ORDER BY a.k1 ASC, a.k2 ASC
  let r_mixed_on = r10_nat_assert_equiv_all(db0, db7, q_mixed_on, ordered=true)
  assert_eq(r_mixed_on.columns.length(), 7)
  assert_eq(r_mixed_on.rows.length(), 1)
  assert_true(@types.value_equiv(r_mixed_on.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(r_mixed_on.rows[0][1], Int(10)))
  assert_true(@types.value_equiv(r_mixed_on.rows[0][6], Str("c1")))

  let q_derived =
    #|SELECT * FROM (SELECT k1, k2, av FROM nat_chain_a WHERE k1 = 1) x
    #|NATURAL JOIN (SELECT k1, k2, cv FROM nat_chain_c) y
    #|ORDER BY k1 ASC, k2 ASC
  let r_derived = r10_nat_assert_equiv_all(db0, db7, q_derived, ordered=true)
  assert_eq(r_derived.columns.length(), 4)
  assert_eq(r_derived.rows.length(), 1)
  assert_true(@types.value_equiv(r_derived.rows[0][2], Str("a1")))
  assert_true(@types.value_equiv(r_derived.rows[0][3], Str("c1")))

  let q_cte =
    #|WITH l AS (SELECT k1, k2, av FROM nat_chain_a),
    #|     r AS (SELECT k1, k2, cv FROM nat_chain_c)
    #|SELECT * FROM l NATURAL JOIN r ORDER BY k1 ASC, k2 ASC
  let r_cte = r10_nat_assert_equiv_all(db0, db7, q_cte, ordered=true)
  assert_eq(r_cte.columns.length(), 4)
  assert_eq(r_cte.rows.length(), 2)
  assert_true(@types.value_equiv(r_cte.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(r_cte.rows[1][0], Int(2)))

  let q_chain_left_derived =
    #|SELECT * FROM adv_nat_l NATURAL JOIN adv_nat_r
    #|NATURAL LEFT JOIN (SELECT 3 AS b, 99 AS z) c
    #|ORDER BY a ASC, b ASC, x ASC, c ASC, y ASC
  let r_chain_left_derived = r10_nat_assert_equiv_all(
    db0,
    db7,
    q_chain_left_derived,
    ordered=true,
  )
  assert_eq(r_chain_left_derived.columns.length(), 6)
  assert_eq(r_chain_left_derived.rows.length(), 5)
  assert_true(r_chain_left_derived.rows[0][5] is Null)
  assert_true(@types.value_equiv(r_chain_left_derived.rows[1][5], Int(99)))

  let q_right_hidden =
    #|SELECT * FROM nat_chain_a
    #|NATURAL JOIN (nat_chain_b JOIN nat_chain_c USING (k1))
    #|ORDER BY k1 ASC, nat_chain_a.k2 ASC, av ASC, bv ASC, cv ASC
  let r_right_hidden = r10_nat_assert_equiv_all(
    db0,
    db7,
    q_right_hidden,
    ordered=true,
  )
  assert_eq(r_right_hidden.columns.length(), 6)
  assert_eq(r_right_hidden.rows.length(), 4)

  let q_nat_then_using =
    #|SELECT * FROM nat_chain_a NATURAL JOIN nat_chain_b
    #|JOIN nat_chain_c USING (k1)
    #|ORDER BY k1 ASC, nat_chain_a.k2 ASC, av ASC, bv ASC, cv ASC
  let r_nat_then_using = r10_nat_assert_equiv_all(
    db0,
    db7,
    q_nat_then_using,
    ordered=true,
  )
  assert_eq(r_nat_then_using.columns.length(), 6)
  assert_eq(r_nat_then_using.rows.length(), 4)
}

///|
test "Round 10: NATURAL JOIN case-insensitive common columns and duplicate names" {
  let (db0, db7) = r10_nat_setup()
  let q_ci = "SELECT * FROM nat_ci_l NATURAL JOIN nat_ci_r ORDER BY id ASC"
  let r_ci = r10_nat_assert_equiv_all(db0, db7, q_ci, ordered=true)
  assert_eq(r_ci.columns.length(), 4)
  assert_eq(r_ci.rows.length(), 1)
  assert_true(@types.value_equiv(r_ci.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(r_ci.rows[0][1], Int(10)))
  assert_true(@types.value_equiv(r_ci.rows[0][2], Str("L1")))
  assert_true(@types.value_equiv(r_ci.rows[0][3], Str("R1")))

  let q_ci_left = "SELECT * FROM nat_ci_l NATURAL LEFT JOIN nat_ci_r ORDER BY id ASC"
  let r_ci_left = r10_nat_assert_equiv_all(db0, db7, q_ci_left, ordered=true)
  assert_eq(r_ci_left.rows.length(), 2)
  assert_true(r_ci_left.rows[1][3] is Null)

  let q_dup_left = "SELECT * FROM (SELECT 1 AS x, 2 AS x) a NATURAL JOIN (SELECT 1 AS x) b"
  let r_dup_left = r10_nat_assert_equiv_all(db0, db7, q_dup_left, ordered=false)
  assert_eq(r_dup_left.columns.length(), 2)
  assert_eq(r_dup_left.rows.length(), 1)
  assert_true(@types.value_equiv(r_dup_left.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(r_dup_left.rows[0][1], Int(2)))

  let q_dup_right = "SELECT * FROM (SELECT 1 AS x) a NATURAL JOIN (SELECT 1 AS x, 2 AS x) b"
  let r_dup_right = r10_nat_assert_equiv_all(
    db0,
    db7,
    q_dup_right,
    ordered=false,
  )
  assert_eq(r_dup_right.columns.length(), 2)
  assert_eq(r_dup_right.rows.length(), 1)
  assert_true(@types.value_equiv(r_dup_right.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(r_dup_right.rows[0][1], Int(2)))

  let q_dup_chain =
    #|SELECT * FROM (SELECT 1 AS x, 2 AS x) a NATURAL JOIN (SELECT 1 AS x) b
    #|NATURAL JOIN (SELECT 1 AS x) c
  let r_dup_chain = r10_nat_assert_equiv_all(
    db0,
    db7,
    q_dup_chain,
    ordered=false,
  )
  assert_eq(r_dup_chain.columns.length(), 2)
  assert_eq(r_dup_chain.rows.length(), 1)
  assert_true(@types.value_equiv(r_dup_chain.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(r_dup_chain.rows[0][1], Int(2)))

  // Non-common duplicate names remain ambiguous for unqualified references.
  let q_amb =
    #|SELECT * FROM (SELECT 1 AS id, 10 AS x) a
    #|CROSS JOIN (SELECT 2 AS id, 20 AS y) b
    #|NATURAL JOIN (SELECT 3 AS k) c
  let r_amb = r10_nat_assert_equiv_all(db0, db7, q_amb, ordered=false)
  assert_eq(r_amb.columns.length(), 5)
  assert_eq(r_amb.rows.length(), 1)
  let msg_amb = r10_nat_query_error(
    db7,
    (
      #|SELECT id FROM (SELECT 1 AS id, 10 AS x) a
      #|CROSS JOIN (SELECT 2 AS id, 20 AS y) b
      #|NATURAL JOIN (SELECT 3 AS k) c
    ),
  )
  assert_true(msg_amb.contains("Ambiguous column reference: id"))
}

///|
test "Round 10: NATURAL JOIN DISTINCT/GROUP BY/HAVING/LIMIT and EXPLAIN" {
  let (db0, db7) = r10_nat_setup()
  let q_distinct = "SELECT DISTINCT b FROM adv_nat_l NATURAL JOIN adv_nat_r ORDER BY b ASC"
  let r_distinct = r10_nat_assert_equiv_all(db0, db7, q_distinct, ordered=true)
  assert_eq(r_distinct.rows.length(), 2)
  assert_true(@types.value_equiv(r_distinct.rows[0][0], Int(2)))
  assert_true(@types.value_equiv(r_distinct.rows[1][0], Int(3)))

  let q_having =
    #|SELECT b, COUNT(*) AS cnt FROM adv_nat_l NATURAL JOIN adv_nat_r
    #|GROUP BY b HAVING COUNT(*) >= 2 ORDER BY b ASC
  let r_having = r10_nat_assert_equiv_all(db0, db7, q_having, ordered=true)
  assert_eq(r_having.rows.length(), 1)
  assert_true(@types.value_equiv(r_having.rows[0][0], Int(3)))
  assert_true(@types.value_equiv(r_having.rows[0][1], Int(4)))

  let q_left_group =
    #|SELECT b, COUNT(*) AS cnt FROM adv_nat_l NATURAL LEFT JOIN adv_nat_r
    #|GROUP BY b ORDER BY b ASC
  let r_left_group = r10_nat_assert_equiv_all(
    db0,
    db7,
    q_left_group,
    ordered=true,
  )
  assert_eq(r_left_group.rows.length(), 3)
  assert_true(@types.value_equiv(r_left_group.rows[2][0], Int(4)))
  assert_true(@types.value_equiv(r_left_group.rows[2][1], Int(1)))

  let q_limit =
    #|SELECT * FROM adv_nat_l NATURAL JOIN adv_nat_r
    #|ORDER BY a ASC, b ASC, x ASC, c ASC, y ASC LIMIT 2 OFFSET 1
  let r_limit = r10_nat_assert_equiv_all(db0, db7, q_limit, ordered=true)
  assert_eq(r_limit.rows.length(), 2)
  assert_true(@types.value_equiv(r_limit.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(r_limit.rows[0][1], Int(3)))
  assert_true(@types.value_equiv(r_limit.rows[0][3], Int(7)))

  let explain_inner = db7.explain(
    "SELECT * FROM adv_nat_l NATURAL JOIN adv_nat_r",
  )
  assert_true(explain_inner.contains("INNER JOIN"))
  let explain_left = db7.explain(
    "SELECT * FROM adv_nat_l NATURAL LEFT JOIN adv_nat_r",
  )
  assert_true(explain_left.contains("LEFT JOIN"))
  let explain_analyze = db7.explain(
    "SELECT * FROM adv_nat_l NATURAL JOIN adv_nat_r",
    analyze=true,
  )
  assert_true(explain_analyze.contains("Execution Stats"))
}

///|
test "Round 10: NATURAL JOIN with NATURAL identifier and USING convergence" {
  let (db0, db7) = r10_nat_setup()
  let q_ident = "SELECT natural FROM nat_natural"
  let r_ident = r10_nat_assert_equiv_all(db0, db7, q_ident, ordered=false)
  assert_eq(r_ident.rows.length(), 1)
  assert_true(@types.value_equiv(r_ident.rows[0][0], Int(7)))

  let q_qual = "SELECT natural.v FROM nat_natural AS natural"
  let r_qual = r10_nat_assert_equiv_all(db0, db7, q_qual, ordered=false)
  assert_eq(r_qual.rows.length(), 1)
  assert_true(@types.value_equiv(r_qual.rows[0][0], Str("n7")))

  let q_alias = "SELECT 1 AS natural"
  let r_alias = r10_nat_assert_equiv_all(db0, db7, q_alias, ordered=false)
  assert_eq(r_alias.columns[0], "natural")
  assert_true(@types.value_equiv(r_alias.rows[0][0], Int(1)))

  let q_star = "SELECT * FROM nat_natural AS natural"
  let r_star = r10_nat_assert_equiv_all(db0, db7, q_star, ordered=false)
  assert_eq(r_star.columns.length(), 2)
  assert_eq(r_star.columns[0], "natural")

  // A table literally named `natural` still works, including as a NATURAL JOIN side.
  let q_tbl = "SELECT * FROM natural"
  let r_tbl = r10_nat_assert_equiv_all(db0, db7, q_tbl, ordered=false)
  assert_eq(r_tbl.rows.length(), 1)
  assert_true(@types.value_equiv(r_tbl.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(r_tbl.rows[0][1], Int(2)))
  let q_tbl_nat = "SELECT * FROM natural NATURAL JOIN (SELECT 1 AS x, 9 AS z) t"
  let r_tbl_nat = r10_nat_assert_equiv_all(db0, db7, q_tbl_nat, ordered=false)
  assert_eq(r_tbl_nat.columns.length(), 3)
  assert_eq(r_tbl_nat.rows.length(), 1)
  assert_true(@types.value_equiv(r_tbl_nat.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(r_tbl_nat.rows[0][1], Int(2)))
  assert_true(@types.value_equiv(r_tbl_nat.rows[0][2], Int(9)))
  let q_lower = "select * from adv_nat_l natural join adv_nat_r order by a, b, x, c, y"
  let r_lower = r10_nat_assert_equiv_all(db0, db7, q_lower, ordered=true)
  assert_eq(r_lower.rows.length(), 5)

  let q_cte_nat = "WITH natural AS (SELECT 5 AS x) SELECT x FROM natural"
  let r_cte_nat = r10_nat_assert_equiv_all(db0, db7, q_cte_nat, ordered=false)
  assert_eq(r_cte_nat.rows.length(), 1)
  assert_true(@types.value_equiv(r_cte_nat.rows[0][0], Int(5)))

  let q_self =
    #|SELECT * FROM adv_nat_l a NATURAL JOIN adv_nat_l b
    #|ORDER BY a ASC, b ASC, x ASC
  let r_self = r10_nat_assert_equiv_all(db0, db7, q_self, ordered=true)
  assert_eq(r_self.columns.length(), 3)
  assert_eq(r_self.rows.length(), 4)
  let q_self_qual =
    #|SELECT a.x, b.x FROM adv_nat_l a NATURAL JOIN adv_nat_l b
    #|ORDER BY a.a ASC, a.b ASC
  let r_self_qual = r10_nat_assert_equiv_all(
    db0,
    db7,
    q_self_qual,
    ordered=true,
  )
  assert_eq(r_self_qual.rows.length(), 4)
  for row in r_self_qual.rows {
    assert_true(@types.value_equiv(row[0], row[1]))
  }

  // USING shares the merged-key logic with NATURAL JOIN.
  let q_nat =
    #|SELECT * FROM adv_nat_l NATURAL JOIN adv_nat_r
    #|ORDER BY a ASC, b ASC, x ASC, c ASC, y ASC
  let r_nat = r10_nat_assert_equiv_all(db0, db7, q_nat, ordered=true)
  let q_using =
    #|SELECT * FROM adv_nat_l JOIN adv_nat_r USING (b)
    #|ORDER BY a ASC, b ASC, x ASC, c ASC, y ASC
  let r_using = r10_nat_assert_equiv_all(db0, db7, q_using, ordered=true)
  assert_true(@types.results_equiv(r_nat, r_using, ordered=true))

  let q_nat_left =
    #|SELECT * FROM adv_nat_l NATURAL LEFT JOIN adv_nat_r
    #|ORDER BY a ASC, b ASC, x ASC, COALESCE(c, 999) ASC, COALESCE(y, '') ASC
  let r_nat_left = r10_nat_assert_equiv_all(db0, db7, q_nat_left, ordered=true)
  let q_using_left =
    #|SELECT * FROM adv_nat_l LEFT JOIN adv_nat_r USING (b)
    #|ORDER BY a ASC, b ASC, x ASC, COALESCE(c, 999) ASC, COALESCE(y, '') ASC
  let r_using_left = r10_nat_assert_equiv_all(
    db0,
    db7,
    q_using_left,
    ordered=true,
  )
  assert_true(@types.results_equiv(r_nat_left, r_using_left, ordered=true))

  let q_using_qual =
    #|SELECT b, l.b, r.b, l.a, r.y FROM adv_nat_l l JOIN adv_nat_r r USING (b)
    #|WHERE b = 3 ORDER BY l.a ASC, l.x ASC, r.y ASC
  let r_using_qual = r10_nat_assert_equiv_all(
    db0,
    db7,
    q_using_qual,
    ordered=true,
  )
  assert_eq(r_using_qual.rows.length(), 4)
  for row in r_using_qual.rows {
    assert_true(@types.value_equiv(row[0], Int(3)))
    assert_true(@types.value_equiv(row[1], Int(3)))
    assert_true(@types.value_equiv(row[2], Int(3)))
  }

  // Missing USING column still reports the existing BindError message.
  let msg_missing = r10_nat_query_error(
    db7, "SELECT * FROM adv_nat_l JOIN adv_nat_r USING (nope)",
  )
  assert_true(
    msg_missing.contains(
      "cannot join using column nope - column not present in both tables",
    ),
  )
}

///|
test "Round 10: NATURAL JOIN O0..O8 equivalence sweep" {
  let (db0, db7) = r10_nat_setup()
  let queries : Array[(String, Bool)] = [
    (
      "SELECT * FROM adv_nat_l NATURAL JOIN adv_nat_r ORDER BY a, b, x, c, y", true,
    ),
    (
      "SELECT * FROM adv_nat_l NATURAL LEFT JOIN adv_nat_r ORDER BY a, b, x, COALESCE(c, 999), COALESCE(y, '')",
      true,
    ),
    (
      "SELECT * FROM adv_nat_l NATURAL JOIN adv_nat_none ORDER BY a, b, x, z", true,
    ),
    (
      "SELECT b, l.a, l.x, r.y FROM adv_nat_l l NATURAL JOIN adv_nat_r r WHERE b = 3 ORDER BY l.a, l.x, r.y",
      true,
    ),
    ("SELECT * FROM nat_null_l NATURAL LEFT JOIN nat_null_r ORDER BY lv", true),
    (
      "SELECT * FROM nat_chain_a NATURAL JOIN nat_chain_b NATURAL JOIN nat_chain_c ORDER BY k1, k2",
      true,
    ),
    (
      "SELECT * FROM nat_chain_a NATURAL LEFT JOIN nat_chain_b NATURAL LEFT JOIN nat_chain_c ORDER BY k1, k2",
      true,
    ),
    ("SELECT * FROM nat_ci_l NATURAL JOIN nat_ci_r ORDER BY id", true),
    (
      "SELECT b, COUNT(*) AS cnt FROM adv_nat_l NATURAL LEFT JOIN adv_nat_r GROUP BY b ORDER BY b",
      true,
    ),
    ("SELECT DISTINCT b FROM adv_nat_l NATURAL JOIN adv_nat_r ORDER BY b", true),
    (
      "SELECT * FROM (SELECT 1 AS a) x NATURAL LEFT JOIN (SELECT 2 AS b WHERE 0) y",
      false,
    ),
    (
      "WITH l AS (SELECT k1, k2, av FROM nat_chain_a), r AS (SELECT k1, k2, cv FROM nat_chain_c) SELECT * FROM l NATURAL JOIN r ORDER BY k1, k2",
      true,
    ),
    (
      "SELECT * FROM nat_chain_a NATURAL JOIN (nat_chain_b JOIN nat_chain_c USING (k1)) ORDER BY k1, nat_chain_a.k2, av, bv, cv",
      true,
    ),
    (
      "SELECT * FROM nat_chain_a NATURAL JOIN nat_chain_b JOIN nat_chain_c USING (k1) ORDER BY k1, nat_chain_a.k2, av, bv, cv",
      true,
    ),
    (
      "SELECT * FROM adv_nat_l WHERE b IN (SELECT b FROM adv_nat_r NATURAL JOIN adv_nat_none) ORDER BY a, b, x",
      true,
    ),
    (
      "SELECT b FROM adv_nat_l NATURAL JOIN adv_nat_r UNION SELECT z FROM adv_nat_none ORDER BY 1",
      true,
    ),
    (
      "SELECT * FROM adv_nat_l NATURAL JOIN adv_nat_r WHERE EXISTS (SELECT 1 FROM adv_nat_none WHERE z = 10) ORDER BY a, b, x, c, y",
      true,
    ),
  ]
  for pair in queries {
    let _ = r10_nat_assert_equiv_all(db0, db7, pair.0, ordered=pair.1)
  }
}
