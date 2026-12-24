///|
/// Round 10 (`R10-W1-02`): `FULL [OUTER] JOIN` (ANSI 3VL + USING + empty tables).
/// Covers parser forms/errors, ON/WHERE 3VL semantics, NULL keys, duplicates,
/// USING coalesced/raw columns and wildcards, multi-column/chained USING,
/// empty tables, LIMIT/OFFSET, ORDER BY ASC/DESC, aggregates, CTE/derived/
/// subquery/set-op branches, EXPLAIN labels, chained joins, and bit-exact
/// `O0 === O1 === ... === O8` equivalence with and without ANALYZE stats.

///|
fn r10_fj_assert_equiv_all(
  db0 : @sqlopt.Database,
  db7 : @sqlopt.Database,
  sql_text : String,
  ordered~ : Bool,
) -> @types.QueryResult raise {
  let r0 = db0.query_with_level(sql_text, O0_Baseline)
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
fn r10_fj_setup_script(analyze~ : Bool) -> String {
  let base =
    #|CREATE TABLE adv_rj_l (k INT, lv TEXT);
    #|CREATE TABLE adv_rj_r (k INT, rv TEXT);
    #|CREATE TABLE adv_empty (id INT);
    #|INSERT INTO adv_rj_l VALUES
    #|  (1, 'L1'), (2, 'L2'), (2, 'L2b'), (3, NULL), (NULL, 'LN');
    #|INSERT INTO adv_rj_r VALUES
    #|  (2, 'R2'), (3, 'R3'), (4, 'R4'), (NULL, 'RN');
    #|CREATE TABLE a (id INT, x INT, v TEXT);
    #|CREATE TABLE b (id INT, x INT, w TEXT);
    #|CREATE TABLE c (id INT, x INT, z TEXT);
    #|INSERT INTO a VALUES (1, 10, 'a1'), (2, 20, 'a2'), (3, NULL, 'a3');
    #|INSERT INTO b VALUES (1, 10, 'b1'), (2, 30, 'b2'), (4, NULL, 'b4');
    #|INSERT INTO c VALUES (1, 10, 'c1'), (5, 50, 'c5');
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
    #|CREATE TABLE e_l (id INT, v TEXT);
    #|CREATE TABLE e_r (id INT, w TEXT);
    #|INSERT INTO e_r VALUES (1, 'r1'), (2, 'r2');
    #|CREATE TABLE d_l (k INT, v TEXT);
    #|CREATE TABLE d_r (k INT, w TEXT);
    #|INSERT INTO d_l VALUES (1, 'a'), (1, 'b'), (2, 'c');
    #|INSERT INTO d_r VALUES (1, 'x'), (1, 'y'), (3, 'z');
    #|CREATE TABLE kw (full INT, right INT);
    #|INSERT INTO kw VALUES (7, 8);
  if analyze {
    base + "\nANALYZE;\n"
  } else {
    base
  }
}

///|
fn r10_fj_setup() -> (@sqlopt.Database, @sqlopt.Database) raise {
  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db7 = @sqlopt.Database::new(level=O7_HolisticFusion)
  let script = r10_fj_setup_script(analyze=true)
  let _ = db0.exec_script(script)
  let _ = db7.exec_script(script)
  (db0, db7)
}

///|
fn r10_fj_setup_no_stats() -> (@sqlopt.Database, @sqlopt.Database) raise {
  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db7 = @sqlopt.Database::new(level=O7_HolisticFusion)
  let script = r10_fj_setup_script(analyze=false)
  let _ = db0.exec_script(script)
  let _ = db7.exec_script(script)
  (db0, db7)
}

///|
fn r10_fj_cell_is_null(
  r : @types.QueryResult,
  row : Int32,
  col : Int32,
) -> Bool {
  r.rows[row][col] is Null
}

///|
fn r10_fj_cell_int(
  r : @types.QueryResult,
  row : Int32,
  col : Int32,
  expected : Int32,
) -> Unit raise {
  assert_true(@types.value_equiv(r.rows[row][col], Int(expected)))
}

///|
fn r10_fj_cell_str(
  r : @types.QueryResult,
  row : Int32,
  col : Int32,
  expected : String,
) -> Unit raise {
  assert_true(@types.value_equiv(r.rows[row][col], Str(expected)))
}

///|
test "Round 10: parser accepts FULL [OUTER] JOIN and rejects malformed forms" {
  let sel_full = @sql.parse_select_sql(
    "SELECT * FROM a FULL JOIN b ON a.x = b.x",
  )
  match sel_full.from[0] {
    @sql.JoinTable(kind~, on_cond~, using_cols~, ..) => {
      assert_true(kind == @sql.JoinKind::Full)
      assert_true(on_cond is Some(_))
      assert_eq(using_cols.length(), 0)
    }
    _ => fail("Expected JoinTable for FULL JOIN")
  }

  let sel_outer = @sql.parse_select_sql(
    "SELECT * FROM a full outer join b using (x)",
  )
  match sel_outer.from[0] {
    @sql.JoinTable(kind~, using_cols~, on_cond~, ..) => {
      assert_true(kind == @sql.JoinKind::Full)
      assert_true(on_cond is None)
      assert_eq(using_cols.length(), 1)
      assert_eq(using_cols[0], "x")
    }
    _ => fail("Expected JoinTable for FULL OUTER JOIN")
  }

  // FULL/RIGHT are join starters, never table aliases.
  let sel_alias = @sql.parse_select_sql(
    "SELECT * FROM a FULL JOIN b ON a.x = b.x",
  )
  match sel_alias.from[0] {
    @sql.JoinTable(left~, kind~, ..) => {
      assert_true(kind == @sql.JoinKind::Full)
      match left {
        @sql.BaseTable(tbl_alias~, ..) => assert_true(tbl_alias is None)
        _ => fail("Expected BaseTable on left")
      }
    }
    _ => fail("Expected JoinTable")
  }

  // FULL/RIGHT remain usable as identifiers and qualified column references.
  let sel_ident = @sql.parse_select_sql("SELECT full, right FROM kw")
  assert_eq(sel_ident.projections.length(), 2)
  let sel_qual = @sql.parse_select_sql("SELECT kw.full, kw.right FROM kw")
  assert_eq(sel_qual.projections.length(), 2)
  let sel_bare = @sql.parse_select_sql("SELECT full FROM kw")
  match sel_bare.projections[0] {
    @sql.ExprItem(expr=@sql.ColRef(table=None, name~), ..) =>
      assert_eq(name, "full")
    _ => fail("Expected ColRef full")
  }

  // Malformed FULL forms raise ParseError with the contract message.
  let err1 = try {
    let _ = @sql.parse_select_sql("SELECT * FROM a FULL b")
    ""
  } catch {
    e => e.message()
  }
  assert_true(err1.contains("Expected keyword JOIN"))
  let err2 = try {
    let _ = @sql.parse_select_sql("SELECT * FROM a FULL OUTER b")
    ""
  } catch {
    e => e.message()
  }
  assert_true(err2.contains("Expected keyword JOIN"))
  let err3 = try {
    let _ = @sql.parse_select_sql("SELECT * FROM a FULL OUTER OUTER JOIN b")
    ""
  } catch {
    e => e.message()
  }
  assert_true(err3.contains("Expected keyword JOIN"))
  let err4 = try {
    let _ = @sql.parse_select_sql("SELECT * FROM a FULL JOIN b USING ()")
    ""
  } catch {
    e => e.message()
  }
  assert_true(err4.contains("ParseError"))
  let err5 = try {
    let _ = @sql.parse_select_sql(
      "SELECT * FROM a FULL JOIN b USING (x) ON a.x = b.x",
    )
    ""
  } catch {
    e => e.message()
  }
  assert_true(err5.contains("ParseError"))
  let err6 = try {
    let _ = @sql.parse_select_sql(
      "SELECT * FROM a FULL JOIN b ON a.x = b.x USING (x)",
    )
    ""
  } catch {
    e => e.message()
  }
  assert_true(err6.contains("ParseError"))

  // Binder errors: missing USING column and ambiguous non-USING duplicate.
  let (db0, db7) = r10_fj_setup()
  let _ = db0
  let bind_err1 = try {
    let _ = db7.query("SELECT * FROM a FULL JOIN b USING (nonexistent)")
    ""
  } catch {
    e => e.message()
  }
  assert_true(
    bind_err1.contains(
      "cannot join using column nonexistent - column not present in both tables",
    ),
  )
  let bind_err2 = try {
    let _ = db7.query("SELECT id FROM a FULL JOIN b USING (x)")
    ""
  } catch {
    e => e.message()
  }
  assert_true(bind_err2.contains("Ambiguous column reference: id"))
}

///|
test "Round 10: FULL OUTER JOIN ON semantics, NULL keys, duplicates and both-side NULL extension (O0..O8)" {
  let (db0, db7) = r10_fj_setup()

  // A104: both-side unmatched rows preserved; NULL keys do not match.
  let r = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT l.k AS lk, l.lv, r.k AS rk, r.rv FROM adv_rj_l l FULL OUTER JOIN adv_rj_r r ON l.k = r.k ORDER BY COALESCE(l.k, r.k, 999) ASC, COALESCE(l.lv, '') ASC, COALESCE(r.rv, '') ASC",
    ordered=true,
  )
  assert_eq(r.columns.length(), 4)
  assert_eq(r.rows.length(), 7)
  r10_fj_cell_int(r, 0, 0, 1)
  r10_fj_cell_str(r, 0, 1, "L1")
  assert_true(r10_fj_cell_is_null(r, 0, 2))
  assert_true(r10_fj_cell_is_null(r, 0, 3))
  r10_fj_cell_int(r, 1, 0, 2)
  r10_fj_cell_str(r, 1, 1, "L2")
  r10_fj_cell_int(r, 1, 2, 2)
  r10_fj_cell_str(r, 1, 3, "R2")
  r10_fj_cell_int(r, 2, 0, 2)
  r10_fj_cell_str(r, 2, 1, "L2b")
  r10_fj_cell_int(r, 2, 2, 2)
  r10_fj_cell_str(r, 2, 3, "R2")
  r10_fj_cell_int(r, 3, 0, 3)
  assert_true(r10_fj_cell_is_null(r, 3, 1))
  r10_fj_cell_int(r, 3, 2, 3)
  r10_fj_cell_str(r, 3, 3, "R3")
  assert_true(r10_fj_cell_is_null(r, 4, 0))
  assert_true(r10_fj_cell_is_null(r, 4, 1))
  r10_fj_cell_int(r, 4, 2, 4)
  r10_fj_cell_str(r, 4, 3, "R4")
  assert_true(r10_fj_cell_is_null(r, 5, 0))
  assert_true(r10_fj_cell_is_null(r, 5, 1))
  assert_true(r10_fj_cell_is_null(r, 5, 2))
  r10_fj_cell_str(r, 5, 3, "RN")
  assert_true(r10_fj_cell_is_null(r, 6, 0))
  r10_fj_cell_str(r, 6, 1, "LN")
  assert_true(r10_fj_cell_is_null(r, 6, 2))
  assert_true(r10_fj_cell_is_null(r, 6, 3))

  // NULL keys on both sides remain unmatched (never NULL = NULL).
  let r_null = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT l.k, r.k FROM adv_rj_l l FULL JOIN adv_rj_r r ON l.k = r.k WHERE l.k IS NULL AND r.k IS NULL",
    ordered=false,
  )
  assert_eq(r_null.rows.length(), 2)

  // Duplicate keys: many-to-many cartesian matches + unmatched rows.
  let r_dup = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT COUNT(*) FROM d_l FULL JOIN d_r ON d_l.k = d_r.k",
    ordered=false,
  )
  assert_eq(r_dup.rows.length(), 1)
  r10_fj_cell_int(r_dup, 0, 0, 6)
  let r_dup2 = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT l.k, l.lv, r.rv FROM adv_rj_l l FULL JOIN adv_rj_r r ON l.k = r.k WHERE l.k = 2 ORDER BY l.lv ASC",
    ordered=true,
  )
  assert_eq(r_dup2.rows.length(), 2)
  r10_fj_cell_str(r_dup2, 0, 1, "L2")
  r10_fj_cell_str(r_dup2, 0, 2, "R2")
  r10_fj_cell_str(r_dup2, 1, 1, "L2b")
  r10_fj_cell_str(r_dup2, 1, 2, "R2")

  // Duplicate output column names are preserved for SELECT *.
  let r_star = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM a FULL JOIN b ON a.x = b.x",
    ordered=false,
  )
  assert_eq(r_star.columns.length(), 6)
  assert_eq(r_star.columns[0], "id")
  assert_eq(r_star.columns[1], "x")
  assert_eq(r_star.columns[2], "v")
  assert_eq(r_star.columns[3], "id")
  assert_eq(r_star.columns[4], "x")
  assert_eq(r_star.columns[5], "w")
  assert_eq(r_star.rows.length(), 5)
}

///|
test "Round 10: FULL OUTER JOIN ON-filter preservation and 3VL WHERE filtering (O0..O8)" {
  let (db0, db7) = r10_fj_setup()

  // Left-side ON predicate does not delete unmatched right rows.
  let r_on_l = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT l.k, l.lv, r.k, r.rv FROM adv_rj_l l FULL JOIN adv_rj_r r ON l.k = r.k AND l.lv <> 'L2b' ORDER BY COALESCE(l.k, r.k, 999) ASC, COALESCE(l.lv, '') ASC, COALESCE(r.rv, '') ASC",
    ordered=true,
  )
  assert_eq(r_on_l.rows.length(), 8)
  r10_fj_cell_int(r_on_l, 0, 0, 1)
  r10_fj_cell_str(r_on_l, 0, 1, "L1")
  r10_fj_cell_int(r_on_l, 1, 0, 2)
  r10_fj_cell_str(r_on_l, 1, 1, "L2")
  r10_fj_cell_int(r_on_l, 1, 2, 2)
  r10_fj_cell_str(r_on_l, 1, 3, "R2")
  r10_fj_cell_int(r_on_l, 2, 0, 2)
  r10_fj_cell_str(r_on_l, 2, 1, "L2b")
  assert_true(r10_fj_cell_is_null(r_on_l, 2, 2))
  r10_fj_cell_int(r_on_l, 3, 0, 3)
  assert_true(r10_fj_cell_is_null(r_on_l, 3, 1))
  assert_true(r10_fj_cell_is_null(r_on_l, 3, 2))
  r10_fj_cell_int(r_on_l, 4, 2, 3)
  r10_fj_cell_str(r_on_l, 4, 3, "R3")
  r10_fj_cell_int(r_on_l, 5, 2, 4)
  r10_fj_cell_str(r_on_l, 5, 3, "R4")
  r10_fj_cell_str(r_on_l, 6, 3, "RN")
  r10_fj_cell_str(r_on_l, 7, 1, "LN")

  // Right-side ON predicate still preserves the right row as unmatched.
  let r_on_r = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT l.k, l.lv, r.k, r.rv FROM adv_rj_l l FULL JOIN adv_rj_r r ON l.k = r.k AND r.rv <> 'R2' ORDER BY COALESCE(l.k, r.k, 999) ASC, COALESCE(l.lv, '') ASC, COALESCE(r.rv, '') ASC",
    ordered=true,
  )
  assert_eq(r_on_r.rows.length(), 8)
  r10_fj_cell_int(r_on_r, 0, 0, 1)
  r10_fj_cell_int(r_on_r, 1, 2, 2)
  r10_fj_cell_str(r_on_r, 1, 3, "R2")
  r10_fj_cell_int(r_on_r, 2, 0, 2)
  r10_fj_cell_str(r_on_r, 2, 1, "L2")
  assert_true(r10_fj_cell_is_null(r_on_r, 2, 2))
  r10_fj_cell_int(r_on_r, 3, 0, 2)
  r10_fj_cell_str(r_on_r, 3, 1, "L2b")
  r10_fj_cell_int(r_on_r, 4, 0, 3)
  r10_fj_cell_int(r_on_r, 4, 2, 3)
  r10_fj_cell_str(r_on_r, 4, 3, "R3")
  r10_fj_cell_int(r_on_r, 5, 2, 4)
  r10_fj_cell_str(r_on_r, 5, 3, "R4")
  r10_fj_cell_str(r_on_r, 6, 3, "RN")
  r10_fj_cell_str(r_on_r, 7, 1, "LN")

  // Residual non-equi ON predicate on both sides.
  let r_res = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT l.k, l.lv, r.k, r.rv FROM adv_rj_l l FULL JOIN adv_rj_r r ON l.k = r.k AND l.lv <> r.rv ORDER BY COALESCE(l.k, r.k, 999) ASC, COALESCE(l.lv, '') ASC, COALESCE(r.rv, '') ASC",
    ordered=true,
  )
  assert_eq(r_res.rows.length(), 8)
  r10_fj_cell_int(r_res, 1, 0, 2)
  r10_fj_cell_int(r_res, 1, 2, 2)
  r10_fj_cell_str(r_res, 1, 3, "R2")
  r10_fj_cell_int(r_res, 2, 0, 2)
  r10_fj_cell_str(r_res, 2, 1, "L2b")
  r10_fj_cell_int(r_res, 2, 2, 2)
  r10_fj_cell_str(r_res, 2, 3, "R2")

  // A106: WHERE only unmatched rows (including NULL-key rows).
  let r_unmatched = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT l.k AS lk, r.k AS rk FROM adv_rj_l l FULL OUTER JOIN adv_rj_r r ON l.k = r.k WHERE l.k IS NULL OR r.k IS NULL ORDER BY COALESCE(l.k, r.k, 999) ASC, COALESCE(l.lv, '') ASC, COALESCE(r.rv, '') ASC",
    ordered=true,
  )
  assert_eq(r_unmatched.rows.length(), 4)
  r10_fj_cell_int(r_unmatched, 0, 0, 1)
  assert_true(r10_fj_cell_is_null(r_unmatched, 0, 1))
  assert_true(r10_fj_cell_is_null(r_unmatched, 1, 0))
  r10_fj_cell_int(r_unmatched, 1, 1, 4)
  assert_true(r10_fj_cell_is_null(r_unmatched, 2, 0))
  assert_true(r10_fj_cell_is_null(r_unmatched, 2, 1))
  assert_true(r10_fj_cell_is_null(r_unmatched, 3, 0))
  assert_true(r10_fj_cell_is_null(r_unmatched, 3, 1))

  // WHERE 3VL: NULL comparisons are UNKNOWN and filtered out.
  let r_where_ge = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT l.k, r.k FROM adv_rj_l l FULL JOIN adv_rj_r r ON l.k = r.k WHERE r.k >= 3 ORDER BY r.k ASC",
    ordered=true,
  )
  assert_eq(r_where_ge.rows.length(), 2)
  r10_fj_cell_int(r_where_ge, 0, 0, 3)
  r10_fj_cell_int(r_where_ge, 0, 1, 3)
  assert_true(r10_fj_cell_is_null(r_where_ge, 1, 0))
  r10_fj_cell_int(r_where_ge, 1, 1, 4)

  let r_where_eq = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT l.k, r.k FROM adv_rj_l l FULL JOIN adv_rj_r r ON l.k = r.k WHERE l.k = 2",
    ordered=false,
  )
  assert_eq(r_where_eq.rows.length(), 2)
  r10_fj_cell_int(r_where_eq, 0, 0, 2)
  r10_fj_cell_int(r_where_eq, 0, 1, 2)

  let r_where_null = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT l.k, r.k FROM adv_rj_l l FULL JOIN adv_rj_r r ON l.k = r.k WHERE l.k IS NULL ORDER BY COALESCE(l.lv, '') ASC, COALESCE(r.rv, '') ASC",
    ordered=true,
  )
  assert_eq(r_where_null.rows.length(), 3)
  assert_true(r10_fj_cell_is_null(r_where_null, 0, 0))
  r10_fj_cell_int(r_where_null, 0, 1, 4)
  assert_true(r10_fj_cell_is_null(r_where_null, 1, 0))
  assert_true(r10_fj_cell_is_null(r_where_null, 1, 1))
  assert_true(r10_fj_cell_is_null(r_where_null, 2, 0))
  assert_true(r10_fj_cell_is_null(r_where_null, 2, 1))

  // Non-equi ON (NestedLoopJoin path at every level).
  let r_lt = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT l.k, r.k FROM adv_rj_l l FULL JOIN adv_rj_r r ON l.k < r.k ORDER BY COALESCE(l.k, 999) ASC, COALESCE(l.lv, '') ASC, COALESCE(r.k, 999) ASC, COALESCE(r.rv, '') ASC",
    ordered=true,
  )
  assert_eq(r_lt.rows.length(), 10)
  r10_fj_cell_int(r_lt, 0, 0, 1)
  r10_fj_cell_int(r_lt, 0, 1, 2)
  r10_fj_cell_int(r_lt, 7, 0, 3)
  r10_fj_cell_int(r_lt, 7, 1, 4)
  assert_true(r10_fj_cell_is_null(r_lt, 8, 0))
  assert_true(r10_fj_cell_is_null(r_lt, 8, 1))
  assert_true(r10_fj_cell_is_null(r_lt, 9, 0))
  assert_true(r10_fj_cell_is_null(r_lt, 9, 1))
}

///|
test "Round 10: FULL JOIN USING coalesced output, qualified raw columns and wildcards (O0..O8)" {
  let (db0, db7) = r10_fj_setup()

  // A105: coalesced key column, output columns k, lv, rv.
  let r = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM adv_rj_l l FULL OUTER JOIN adv_rj_r r USING (k) ORDER BY COALESCE(k, 999) ASC, COALESCE(lv, '') ASC, COALESCE(rv, '') ASC",
    ordered=true,
  )
  assert_eq(r.columns.length(), 3)
  assert_eq(r.columns[0], "k")
  assert_eq(r.columns[1], "lv")
  assert_eq(r.columns[2], "rv")
  assert_eq(r.rows.length(), 7)
  r10_fj_cell_int(r, 0, 0, 1)
  r10_fj_cell_str(r, 0, 1, "L1")
  assert_true(r10_fj_cell_is_null(r, 0, 2))
  r10_fj_cell_int(r, 1, 0, 2)
  r10_fj_cell_str(r, 1, 1, "L2")
  r10_fj_cell_str(r, 1, 2, "R2")
  r10_fj_cell_int(r, 2, 0, 2)
  r10_fj_cell_str(r, 2, 1, "L2b")
  r10_fj_cell_str(r, 2, 2, "R2")
  r10_fj_cell_int(r, 3, 0, 3)
  assert_true(r10_fj_cell_is_null(r, 3, 1))
  r10_fj_cell_str(r, 3, 2, "R3")
  r10_fj_cell_int(r, 4, 0, 4)
  assert_true(r10_fj_cell_is_null(r, 4, 1))
  r10_fj_cell_str(r, 4, 2, "R4")
  assert_true(r10_fj_cell_is_null(r, 5, 0))
  assert_true(r10_fj_cell_is_null(r, 5, 1))
  r10_fj_cell_str(r, 5, 2, "RN")
  assert_true(r10_fj_cell_is_null(r, 6, 0))
  r10_fj_cell_str(r, 6, 1, "LN")
  assert_true(r10_fj_cell_is_null(r, 6, 2))

  // SELECT * column order: id, x(merged), v, id, w.
  let r_star = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM a FULL JOIN b USING (x) ORDER BY COALESCE(x, 999) ASC, COALESCE(a.id, 999) ASC, COALESCE(b.id, 999) ASC",
    ordered=true,
  )
  assert_eq(r_star.columns.length(), 5)
  assert_eq(r_star.columns[0], "id")
  assert_eq(r_star.columns[1], "x")
  assert_eq(r_star.columns[2], "v")
  assert_eq(r_star.columns[3], "id")
  assert_eq(r_star.columns[4], "w")
  assert_eq(r_star.rows.length(), 5)
  r10_fj_cell_int(r_star, 0, 0, 1)
  r10_fj_cell_int(r_star, 0, 1, 10)
  r10_fj_cell_str(r_star, 0, 2, "a1")
  r10_fj_cell_int(r_star, 0, 3, 1)
  r10_fj_cell_str(r_star, 0, 4, "b1")
  r10_fj_cell_int(r_star, 1, 0, 2)
  r10_fj_cell_int(r_star, 1, 1, 20)
  r10_fj_cell_str(r_star, 1, 2, "a2")
  assert_true(r10_fj_cell_is_null(r_star, 1, 3))
  assert_true(r10_fj_cell_is_null(r_star, 1, 4))
  assert_true(r10_fj_cell_is_null(r_star, 2, 0))
  r10_fj_cell_int(r_star, 2, 1, 30)
  assert_true(r10_fj_cell_is_null(r_star, 2, 2))
  r10_fj_cell_int(r_star, 2, 3, 2)
  r10_fj_cell_str(r_star, 2, 4, "b2")
  r10_fj_cell_int(r_star, 3, 0, 3)
  assert_true(r10_fj_cell_is_null(r_star, 3, 1))
  r10_fj_cell_str(r_star, 3, 2, "a3")
  assert_true(r10_fj_cell_is_null(r_star, 3, 3))
  assert_true(r10_fj_cell_is_null(r_star, 3, 4))
  assert_true(r10_fj_cell_is_null(r_star, 4, 0))
  assert_true(r10_fj_cell_is_null(r_star, 4, 1))
  assert_true(r10_fj_cell_is_null(r_star, 4, 2))
  r10_fj_cell_int(r_star, 4, 3, 4)
  r10_fj_cell_str(r_star, 4, 4, "b4")

  // Unqualified x = COALESCE(a.x, b.x); a.x / b.x are raw side values.
  let r_qual = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT x, a.x, b.x, a.id, b.id, a.v, b.w FROM a FULL JOIN b USING (x) ORDER BY COALESCE(x, 999) ASC, COALESCE(a.id, 999) ASC, COALESCE(b.id, 999) ASC",
    ordered=true,
  )
  assert_eq(r_qual.rows.length(), 5)
  r10_fj_cell_int(r_qual, 0, 0, 10)
  r10_fj_cell_int(r_qual, 0, 1, 10)
  r10_fj_cell_int(r_qual, 0, 2, 10)
  r10_fj_cell_int(r_qual, 1, 0, 20)
  r10_fj_cell_int(r_qual, 1, 1, 20)
  assert_true(r10_fj_cell_is_null(r_qual, 1, 2))
  r10_fj_cell_int(r_qual, 2, 0, 30)
  assert_true(r10_fj_cell_is_null(r_qual, 2, 1))
  r10_fj_cell_int(r_qual, 2, 2, 30)
  assert_true(r10_fj_cell_is_null(r_qual, 3, 0))
  assert_true(r10_fj_cell_is_null(r_qual, 3, 1))
  assert_true(r10_fj_cell_is_null(r_qual, 3, 2))
  r10_fj_cell_int(r_qual, 3, 3, 3)
  assert_true(r10_fj_cell_is_null(r_qual, 4, 0))
  assert_true(r10_fj_cell_is_null(r_qual, 4, 1))
  assert_true(r10_fj_cell_is_null(r_qual, 4, 2))
  r10_fj_cell_int(r_qual, 4, 4, 4)

  // a.* shows merged x; b.* shows raw right x; 6 columns total.
  let r_wild = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT a.*, b.* FROM a FULL JOIN b USING (x) ORDER BY COALESCE(x, 999) ASC, COALESCE(a.id, 999) ASC, COALESCE(b.id, 999) ASC",
    ordered=true,
  )
  assert_eq(r_wild.columns.length(), 6)
  assert_eq(r_wild.columns[0], "id")
  assert_eq(r_wild.columns[1], "x")
  assert_eq(r_wild.columns[2], "v")
  assert_eq(r_wild.columns[3], "id")
  assert_eq(r_wild.columns[4], "x")
  assert_eq(r_wild.columns[5], "w")
  assert_eq(r_wild.rows.length(), 5)
  r10_fj_cell_int(r_wild, 0, 1, 10)
  r10_fj_cell_int(r_wild, 0, 4, 10)
  r10_fj_cell_int(r_wild, 1, 1, 20)
  assert_true(r10_fj_cell_is_null(r_wild, 1, 3))
  assert_true(r10_fj_cell_is_null(r_wild, 1, 4))
  r10_fj_cell_int(r_wild, 2, 1, 30)
  r10_fj_cell_int(r_wild, 2, 4, 30)
  // Row 3 is a3: a.* x is NULL, b.* is all NULL.
  assert_true(r10_fj_cell_is_null(r_wild, 3, 1))
  assert_true(r10_fj_cell_is_null(r_wild, 3, 4))
  assert_true(r10_fj_cell_is_null(r_wild, 4, 1))
  assert_true(r10_fj_cell_is_null(r_wild, 4, 4))

  // WHERE / GROUP BY / ORDER BY on the coalesced column.
  let r_where = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT a.id, b.id FROM a FULL JOIN b USING (x) WHERE x = 30",
    ordered=false,
  )
  assert_eq(r_where.rows.length(), 1)
  assert_true(r10_fj_cell_is_null(r_where, 0, 0))
  r10_fj_cell_int(r_where, 0, 1, 2)

  // WHERE on qualified raw USING columns (not the coalesced value).
  let r_raw_l = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT a.x, b.x FROM a FULL JOIN b USING (x) WHERE a.x IS NULL ORDER BY COALESCE(b.x, 999) ASC",
    ordered=true,
  )
  assert_eq(r_raw_l.rows.length(), 3)
  assert_true(r10_fj_cell_is_null(r_raw_l, 0, 0))
  r10_fj_cell_int(r_raw_l, 0, 1, 30)
  assert_true(r10_fj_cell_is_null(r_raw_l, 1, 0))
  assert_true(r10_fj_cell_is_null(r_raw_l, 1, 1))
  assert_true(r10_fj_cell_is_null(r_raw_l, 2, 0))
  assert_true(r10_fj_cell_is_null(r_raw_l, 2, 1))
  let r_raw_r = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT a.x, b.x FROM a FULL JOIN b USING (x) WHERE b.x IS NULL ORDER BY COALESCE(a.x, 999) ASC",
    ordered=true,
  )
  assert_eq(r_raw_r.rows.length(), 3)
  r10_fj_cell_int(r_raw_r, 0, 0, 20)
  assert_true(r10_fj_cell_is_null(r_raw_r, 0, 1))
  assert_true(r10_fj_cell_is_null(r_raw_r, 1, 0))
  assert_true(r10_fj_cell_is_null(r_raw_r, 1, 1))
  assert_true(r10_fj_cell_is_null(r_raw_r, 2, 0))
  assert_true(r10_fj_cell_is_null(r_raw_r, 2, 1))
  let r_group = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT x, COUNT(*) AS cnt FROM a FULL JOIN b USING (x) GROUP BY x ORDER BY COALESCE(x, 999) ASC",
    ordered=true,
  )
  assert_eq(r_group.rows.length(), 4)
  r10_fj_cell_int(r_group, 0, 0, 10)
  r10_fj_cell_int(r_group, 0, 1, 1)
  r10_fj_cell_int(r_group, 1, 0, 20)
  r10_fj_cell_int(r_group, 1, 1, 1)
  r10_fj_cell_int(r_group, 2, 0, 30)
  r10_fj_cell_int(r_group, 2, 1, 1)
  assert_true(r10_fj_cell_is_null(r_group, 3, 0))
  r10_fj_cell_int(r_group, 3, 1, 2)

  // COUNT(*) over FULL JOIN with USING and ON (column pruning must keep join cond).
  let r_count_using = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT COUNT(*) FROM a FULL JOIN b USING (x)",
    ordered=false,
  )
  assert_eq(r_count_using.rows.length(), 1)
  r10_fj_cell_int(r_count_using, 0, 0, 5)
  let r_count_on = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT COUNT(*) FROM a FULL JOIN b ON a.x = b.x",
    ordered=false,
  )
  assert_eq(r_count_on.rows.length(), 1)
  r10_fj_cell_int(r_count_on, 0, 0, 5)
}

///|
test "Round 10: FULL JOIN USING multi-column and chained 3-table (O0..O8)" {
  let (db0, db7) = r10_fj_setup()

  // Multi-column USING (k1, k2): NULL in either key never matches.
  let r_multi = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM u_l FULL JOIN u_r USING (k1, k2) ORDER BY COALESCE(k1, 999) ASC, COALESCE(k2, 999) ASC, COALESCE(lv, '') ASC, COALESCE(rv, '') ASC",
    ordered=true,
  )
  assert_eq(r_multi.columns.length(), 4)
  assert_eq(r_multi.columns[0], "k1")
  assert_eq(r_multi.columns[1], "k2")
  assert_eq(r_multi.columns[2], "lv")
  assert_eq(r_multi.columns[3], "rv")
  assert_eq(r_multi.rows.length(), 10)
  r10_fj_cell_int(r_multi, 0, 0, 1)
  r10_fj_cell_int(r_multi, 0, 1, 10)
  r10_fj_cell_str(r_multi, 0, 2, "L11")
  r10_fj_cell_str(r_multi, 0, 3, "R11a")
  r10_fj_cell_str(r_multi, 1, 3, "R11b")
  r10_fj_cell_int(r_multi, 2, 0, 1)
  r10_fj_cell_int(r_multi, 2, 1, 20)
  r10_fj_cell_str(r_multi, 2, 2, "L12")
  assert_true(r10_fj_cell_is_null(r_multi, 2, 3))
  r10_fj_cell_int(r_multi, 3, 0, 1)
  r10_fj_cell_int(r_multi, 3, 1, 30)
  assert_true(r10_fj_cell_is_null(r_multi, 3, 2))
  r10_fj_cell_str(r_multi, 3, 3, "R13")
  r10_fj_cell_int(r_multi, 4, 0, 2)
  r10_fj_cell_int(r_multi, 4, 1, 10)
  r10_fj_cell_str(r_multi, 4, 2, "L21")
  r10_fj_cell_str(r_multi, 4, 3, "R21")
  r10_fj_cell_int(r_multi, 5, 0, 3)
  r10_fj_cell_int(r_multi, 5, 1, 30)
  r10_fj_cell_str(r_multi, 5, 2, "L31")
  assert_true(r10_fj_cell_is_null(r_multi, 5, 3))
  r10_fj_cell_int(r_multi, 6, 0, 4)
  assert_true(r10_fj_cell_is_null(r_multi, 6, 1))
  assert_true(r10_fj_cell_is_null(r_multi, 6, 2))
  r10_fj_cell_str(r_multi, 6, 3, "R4N")
  r10_fj_cell_int(r_multi, 7, 0, 4)
  assert_true(r10_fj_cell_is_null(r_multi, 7, 1))
  r10_fj_cell_str(r_multi, 7, 2, "L4N")
  assert_true(r10_fj_cell_is_null(r_multi, 7, 3))
  assert_true(r10_fj_cell_is_null(r_multi, 8, 0))
  r10_fj_cell_int(r_multi, 8, 1, 10)
  assert_true(r10_fj_cell_is_null(r_multi, 8, 2))
  r10_fj_cell_str(r_multi, 8, 3, "RN1")
  assert_true(r10_fj_cell_is_null(r_multi, 9, 0))
  r10_fj_cell_int(r_multi, 9, 1, 10)
  r10_fj_cell_str(r_multi, 9, 2, "LN1")
  assert_true(r10_fj_cell_is_null(r_multi, 9, 3))

  // Chained 3-table USING: merged column feeds the next USING.
  let r_chain = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM a FULL JOIN b USING (x) FULL JOIN c USING (x) ORDER BY COALESCE(x, 999) ASC, COALESCE(a.id, 999) ASC, COALESCE(b.id, 999) ASC, COALESCE(c.id, 999) ASC",
    ordered=true,
  )
  assert_eq(r_chain.columns.length(), 7)
  assert_eq(r_chain.columns[0], "id")
  assert_eq(r_chain.columns[1], "x")
  assert_eq(r_chain.columns[2], "v")
  assert_eq(r_chain.columns[3], "id")
  assert_eq(r_chain.columns[4], "w")
  assert_eq(r_chain.columns[5], "id")
  assert_eq(r_chain.columns[6], "z")
  assert_eq(r_chain.rows.length(), 6)
  r10_fj_cell_int(r_chain, 0, 0, 1)
  r10_fj_cell_int(r_chain, 0, 1, 10)
  r10_fj_cell_str(r_chain, 0, 2, "a1")
  r10_fj_cell_int(r_chain, 0, 3, 1)
  r10_fj_cell_str(r_chain, 0, 4, "b1")
  r10_fj_cell_int(r_chain, 0, 5, 1)
  r10_fj_cell_str(r_chain, 0, 6, "c1")
  r10_fj_cell_int(r_chain, 1, 0, 2)
  r10_fj_cell_int(r_chain, 1, 1, 20)
  r10_fj_cell_str(r_chain, 1, 2, "a2")
  assert_true(r10_fj_cell_is_null(r_chain, 1, 3))
  assert_true(r10_fj_cell_is_null(r_chain, 1, 4))
  assert_true(r10_fj_cell_is_null(r_chain, 1, 5))
  assert_true(r10_fj_cell_is_null(r_chain, 1, 6))
  assert_true(r10_fj_cell_is_null(r_chain, 2, 0))
  r10_fj_cell_int(r_chain, 2, 1, 30)
  assert_true(r10_fj_cell_is_null(r_chain, 2, 2))
  r10_fj_cell_int(r_chain, 2, 3, 2)
  r10_fj_cell_str(r_chain, 2, 4, "b2")
  assert_true(r10_fj_cell_is_null(r_chain, 2, 5))
  assert_true(r10_fj_cell_is_null(r_chain, 2, 6))
  assert_true(r10_fj_cell_is_null(r_chain, 3, 0))
  r10_fj_cell_int(r_chain, 3, 1, 50)
  assert_true(r10_fj_cell_is_null(r_chain, 3, 2))
  assert_true(r10_fj_cell_is_null(r_chain, 3, 3))
  assert_true(r10_fj_cell_is_null(r_chain, 3, 4))
  r10_fj_cell_int(r_chain, 3, 5, 5)
  r10_fj_cell_str(r_chain, 3, 6, "c5")
  r10_fj_cell_int(r_chain, 4, 0, 3)
  assert_true(r10_fj_cell_is_null(r_chain, 4, 1))
  r10_fj_cell_str(r_chain, 4, 2, "a3")
  assert_true(r10_fj_cell_is_null(r_chain, 4, 3))
  assert_true(r10_fj_cell_is_null(r_chain, 4, 4))
  assert_true(r10_fj_cell_is_null(r_chain, 4, 5))
  assert_true(r10_fj_cell_is_null(r_chain, 4, 6))
  assert_true(r10_fj_cell_is_null(r_chain, 5, 0))
  assert_true(r10_fj_cell_is_null(r_chain, 5, 1))
  assert_true(r10_fj_cell_is_null(r_chain, 5, 2))
  r10_fj_cell_int(r_chain, 5, 3, 4)
  r10_fj_cell_str(r_chain, 5, 4, "b4")
  assert_true(r10_fj_cell_is_null(r_chain, 5, 5))
  assert_true(r10_fj_cell_is_null(r_chain, 5, 6))

  // Qualified raw columns through the chain.
  let r_chain_q = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT x, a.x, b.x, c.x FROM a FULL JOIN b USING (x) FULL JOIN c USING (x) ORDER BY COALESCE(x, 999) ASC, COALESCE(a.id, 999) ASC, COALESCE(b.id, 999) ASC, COALESCE(c.id, 999) ASC",
    ordered=true,
  )
  assert_eq(r_chain_q.rows.length(), 6)
  r10_fj_cell_int(r_chain_q, 0, 0, 10)
  r10_fj_cell_int(r_chain_q, 0, 1, 10)
  r10_fj_cell_int(r_chain_q, 0, 2, 10)
  r10_fj_cell_int(r_chain_q, 0, 3, 10)
  r10_fj_cell_int(r_chain_q, 1, 0, 20)
  r10_fj_cell_int(r_chain_q, 1, 1, 20)
  assert_true(r10_fj_cell_is_null(r_chain_q, 1, 2))
  assert_true(r10_fj_cell_is_null(r_chain_q, 1, 3))
  r10_fj_cell_int(r_chain_q, 2, 0, 30)
  assert_true(r10_fj_cell_is_null(r_chain_q, 2, 1))
  r10_fj_cell_int(r_chain_q, 2, 2, 30)
  assert_true(r10_fj_cell_is_null(r_chain_q, 2, 3))
  r10_fj_cell_int(r_chain_q, 3, 0, 50)
  assert_true(r10_fj_cell_is_null(r_chain_q, 3, 1))
  assert_true(r10_fj_cell_is_null(r_chain_q, 3, 2))
  r10_fj_cell_int(r_chain_q, 3, 3, 50)
  assert_true(r10_fj_cell_is_null(r_chain_q, 4, 0))
  assert_true(r10_fj_cell_is_null(r_chain_q, 4, 1))
  assert_true(r10_fj_cell_is_null(r_chain_q, 4, 2))
  assert_true(r10_fj_cell_is_null(r_chain_q, 4, 3))
  assert_true(r10_fj_cell_is_null(r_chain_q, 5, 0))
  assert_true(r10_fj_cell_is_null(r_chain_q, 5, 1))
  assert_true(r10_fj_cell_is_null(r_chain_q, 5, 2))
  assert_true(r10_fj_cell_is_null(r_chain_q, 5, 3))

  // 3-table chain with u_m on the right.
  let r_um = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT l.k AS lk, r.k AS rk, m.k1 AS mk, m.mv FROM adv_rj_l l FULL JOIN adv_rj_r r ON l.k = r.k FULL JOIN u_m m ON r.k = m.k1 ORDER BY COALESCE(m.k1, 999) ASC, COALESCE(r.rv, '') ASC, COALESCE(l.lv, '') ASC",
    ordered=true,
  )
  // m.k1=1 unmatched; m.k1=2 matches 2 rows; m.k1=3 matches 1 row;
  // plus unmatched left/right rows from the inner FULL JOIN.
  assert_eq(r_um.rows.length(), 8)
  r10_fj_cell_int(r_um, 0, 2, 1)
  r10_fj_cell_str(r_um, 0, 3, "M1")
  r10_fj_cell_int(r_um, 1, 0, 2)
  r10_fj_cell_int(r_um, 1, 1, 2)
  r10_fj_cell_int(r_um, 1, 2, 2)
  r10_fj_cell_str(r_um, 1, 3, "M2")
  r10_fj_cell_int(r_um, 2, 0, 2)
  r10_fj_cell_int(r_um, 2, 1, 2)
  r10_fj_cell_int(r_um, 2, 2, 2)
  r10_fj_cell_str(r_um, 2, 3, "M2")
  r10_fj_cell_int(r_um, 3, 0, 3)
  r10_fj_cell_int(r_um, 3, 1, 3)
  r10_fj_cell_int(r_um, 3, 2, 3)
  r10_fj_cell_str(r_um, 3, 3, "M3")

  // Nested USING join with ON referencing raw qualified columns.
  let r_nested_on = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT a.id, b.id, c.id FROM a FULL JOIN b USING (x) FULL JOIN c ON a.x = c.x ORDER BY COALESCE(a.id, 999) ASC, COALESCE(b.id, 999) ASC, COALESCE(c.id, 999) ASC",
    ordered=true,
  )
  assert_eq(r_nested_on.rows.length(), 6)
  r10_fj_cell_int(r_nested_on, 0, 0, 1)
  r10_fj_cell_int(r_nested_on, 0, 1, 1)
  r10_fj_cell_int(r_nested_on, 0, 2, 1)
  r10_fj_cell_int(r_nested_on, 1, 0, 2)
  assert_true(r10_fj_cell_is_null(r_nested_on, 1, 1))
  assert_true(r10_fj_cell_is_null(r_nested_on, 1, 2))
  r10_fj_cell_int(r_nested_on, 2, 0, 3)
  assert_true(r10_fj_cell_is_null(r_nested_on, 2, 1))
  assert_true(r10_fj_cell_is_null(r_nested_on, 2, 2))
  assert_true(r10_fj_cell_is_null(r_nested_on, 3, 0))
  r10_fj_cell_int(r_nested_on, 3, 1, 2)
  assert_true(r10_fj_cell_is_null(r_nested_on, 3, 2))
  assert_true(r10_fj_cell_is_null(r_nested_on, 4, 0))
  r10_fj_cell_int(r_nested_on, 4, 1, 4)
  assert_true(r10_fj_cell_is_null(r_nested_on, 4, 2))
  assert_true(r10_fj_cell_is_null(r_nested_on, 5, 0))
  assert_true(r10_fj_cell_is_null(r_nested_on, 5, 1))
  r10_fj_cell_int(r_nested_on, 5, 2, 5)

  // Unqualified `x` in the outer ON is ambiguous between merged x and c.x.
  let amb_err = try {
    let _ = db7.query(
      "SELECT a.id FROM a FULL JOIN b USING (x) FULL JOIN c ON x = c.x",
    )
    ""
  } catch {
    e => e.message()
  }
  assert_true(amb_err.contains("Ambiguous column reference: x"))
}

///|
test "Round 10: FULL JOIN with empty tables, LIMIT/OFFSET, ORDER BY ASC/DESC and aggregates (O0..O8)" {
  let (db0, db7) = r10_fj_setup()

  // A108: empty right table preserves all left rows with NULL right columns.
  let r_empty_r = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT l.k, l.lv, x.id FROM adv_rj_l l FULL OUTER JOIN adv_empty x ON l.k = x.id ORDER BY COALESCE(l.k, 999) ASC, COALESCE(l.lv, '') ASC",
    ordered=true,
  )
  assert_eq(r_empty_r.columns.length(), 3)
  assert_eq(r_empty_r.rows.length(), 5)
  r10_fj_cell_int(r_empty_r, 0, 0, 1)
  r10_fj_cell_str(r_empty_r, 0, 1, "L1")
  assert_true(r10_fj_cell_is_null(r_empty_r, 0, 2))
  r10_fj_cell_int(r_empty_r, 1, 0, 2)
  r10_fj_cell_str(r_empty_r, 1, 1, "L2")
  r10_fj_cell_int(r_empty_r, 2, 0, 2)
  r10_fj_cell_str(r_empty_r, 2, 1, "L2b")
  r10_fj_cell_int(r_empty_r, 3, 0, 3)
  assert_true(r10_fj_cell_is_null(r_empty_r, 3, 1))
  assert_true(r10_fj_cell_is_null(r_empty_r, 4, 0))
  r10_fj_cell_str(r_empty_r, 4, 1, "LN")

  // Empty left table preserves all right rows with NULL left columns.
  let r_empty_l = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM e_l FULL OUTER JOIN e_r ON e_l.id = e_r.id ORDER BY e_r.id ASC",
    ordered=true,
  )
  assert_eq(r_empty_l.columns.length(), 4)
  assert_eq(r_empty_l.rows.length(), 2)
  assert_true(r10_fj_cell_is_null(r_empty_l, 0, 0))
  assert_true(r10_fj_cell_is_null(r_empty_l, 0, 1))
  r10_fj_cell_int(r_empty_l, 0, 2, 1)
  r10_fj_cell_str(r_empty_l, 0, 3, "r1")
  assert_true(r10_fj_cell_is_null(r_empty_l, 1, 0))
  assert_true(r10_fj_cell_is_null(r_empty_l, 1, 1))
  r10_fj_cell_int(r_empty_l, 1, 2, 2)
  r10_fj_cell_str(r_empty_l, 1, 3, "r2")

  // Both tables empty -> 0 rows.
  let r_both_empty = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM e_l x FULL OUTER JOIN e_l y ON x.id = y.id",
    ordered=false,
  )
  assert_eq(r_both_empty.columns.length(), 4)
  assert_eq(r_both_empty.rows.length(), 0)

  // Empty input scalar aggregate still emits 1 row.
  let r_empty_agg = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT COUNT(*), COUNT(x.id), SUM(y.id), AVG(y.id) FROM e_l x FULL OUTER JOIN e_l y ON x.id = y.id",
    ordered=false,
  )
  assert_eq(r_empty_agg.rows.length(), 1)
  r10_fj_cell_int(r_empty_agg, 0, 0, 0)
  r10_fj_cell_int(r_empty_agg, 0, 1, 0)
  assert_true(r10_fj_cell_is_null(r_empty_agg, 0, 2))
  assert_true(r10_fj_cell_is_null(r_empty_agg, 0, 3))

  // FULL JOIN without ON behaves as cross product when both sides non-empty,
  // and as NULL-padded preservation when one side is empty.
  let r_no_on = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT COUNT(*) FROM a FULL JOIN b",
    ordered=false,
  )
  r10_fj_cell_int(r_no_on, 0, 0, 9)
  let r_no_on_l = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT COUNT(*) FROM e_l FULL JOIN e_r",
    ordered=false,
  )
  r10_fj_cell_int(r_no_on_l, 0, 0, 2)
  let r_no_on_r = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT COUNT(*) FROM e_r FULL JOIN e_l",
    ordered=false,
  )
  r10_fj_cell_int(r_no_on_r, 0, 0, 2)

  // LIMIT / OFFSET including LIMIT 0 and OFFSET beyond row count.
  let r_limit = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT l.k, r.k FROM adv_rj_l l FULL OUTER JOIN adv_rj_r r ON l.k = r.k ORDER BY COALESCE(l.k, r.k, 999) ASC, COALESCE(l.lv, '') ASC, COALESCE(r.rv, '') ASC LIMIT 3 OFFSET 1",
    ordered=true,
  )
  assert_eq(r_limit.rows.length(), 3)
  r10_fj_cell_int(r_limit, 0, 0, 2)
  r10_fj_cell_int(r_limit, 0, 1, 2)
  r10_fj_cell_int(r_limit, 1, 0, 2)
  r10_fj_cell_int(r_limit, 1, 1, 2)
  r10_fj_cell_int(r_limit, 2, 0, 3)
  r10_fj_cell_int(r_limit, 2, 1, 3)
  let r_limit0 = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT l.k, r.k FROM adv_rj_l l FULL OUTER JOIN adv_rj_r r ON l.k = r.k LIMIT 0",
    ordered=false,
  )
  assert_eq(r_limit0.rows.length(), 0)
  let r_offset = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT l.k, r.k FROM adv_rj_l l FULL OUTER JOIN adv_rj_r r ON l.k = r.k LIMIT 5 OFFSET 100",
    ordered=false,
  )
  assert_eq(r_offset.rows.length(), 0)

  // ORDER BY ASC/DESC on nullable columns (sqlopt: ASC NULLS LAST, DESC NULLS FIRST).
  let r_asc = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT l.k FROM adv_rj_l l FULL JOIN adv_rj_r r ON l.k = r.k ORDER BY l.k ASC, r.k ASC",
    ordered=true,
  )
  assert_eq(r_asc.rows.length(), 7)
  r10_fj_cell_int(r_asc, 0, 0, 1)
  r10_fj_cell_int(r_asc, 3, 0, 3)
  assert_true(r10_fj_cell_is_null(r_asc, 4, 0))
  assert_true(r10_fj_cell_is_null(r_asc, 6, 0))
  let r_desc = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT l.k FROM adv_rj_l l FULL JOIN adv_rj_r r ON l.k = r.k ORDER BY l.k DESC, r.k DESC",
    ordered=true,
  )
  assert_eq(r_desc.rows.length(), 7)
  assert_true(r10_fj_cell_is_null(r_desc, 0, 0))
  assert_true(r10_fj_cell_is_null(r_desc, 2, 0))
  r10_fj_cell_int(r_desc, 3, 0, 3)
  r10_fj_cell_int(r_desc, 6, 0, 1)

  // Aggregates over FULL JOIN: COUNT(*), COUNT(col), SUM, AVG, GROUP BY, HAVING.
  let r_agg = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT COUNT(*), COUNT(a.id), COUNT(b.id), SUM(a.x), AVG(b.x) FROM a FULL JOIN b ON a.x = b.x",
    ordered=false,
  )
  assert_eq(r_agg.rows.length(), 1)
  r10_fj_cell_int(r_agg, 0, 0, 5)
  r10_fj_cell_int(r_agg, 0, 1, 3)
  r10_fj_cell_int(r_agg, 0, 2, 3)
  r10_fj_cell_int(r_agg, 0, 3, 30)
  assert_true(@types.value_equiv(r_agg.rows[0][4], Float(20.0)))

  // A107: aggregate + NULL group.
  let r_a107 = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT COALESCE(l.k, r.k) AS k, COUNT(*) AS cnt, COUNT(l.lv) AS lcnt, COUNT(r.rv) AS rcnt FROM adv_rj_l l FULL OUTER JOIN adv_rj_r r ON l.k = r.k GROUP BY COALESCE(l.k, r.k) ORDER BY COALESCE(l.k, r.k, 999) ASC",
    ordered=true,
  )
  assert_eq(r_a107.rows.length(), 5)
  r10_fj_cell_int(r_a107, 0, 0, 1)
  r10_fj_cell_int(r_a107, 0, 1, 1)
  r10_fj_cell_int(r_a107, 0, 2, 1)
  r10_fj_cell_int(r_a107, 0, 3, 0)
  r10_fj_cell_int(r_a107, 1, 0, 2)
  r10_fj_cell_int(r_a107, 1, 1, 2)
  r10_fj_cell_int(r_a107, 1, 2, 2)
  r10_fj_cell_int(r_a107, 1, 3, 2)
  r10_fj_cell_int(r_a107, 2, 0, 3)
  r10_fj_cell_int(r_a107, 2, 1, 1)
  r10_fj_cell_int(r_a107, 2, 2, 0)
  r10_fj_cell_int(r_a107, 2, 3, 1)
  r10_fj_cell_int(r_a107, 3, 0, 4)
  r10_fj_cell_int(r_a107, 3, 1, 1)
  r10_fj_cell_int(r_a107, 3, 2, 0)
  r10_fj_cell_int(r_a107, 3, 3, 1)
  assert_true(r10_fj_cell_is_null(r_a107, 4, 0))
  r10_fj_cell_int(r_a107, 4, 1, 2)
  r10_fj_cell_int(r_a107, 4, 2, 1)
  r10_fj_cell_int(r_a107, 4, 3, 1)

  let r_having = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT COALESCE(a.x, b.x) AS k, COUNT(*) AS cnt FROM a FULL JOIN b ON a.x = b.x GROUP BY COALESCE(a.x, b.x) HAVING COUNT(*) >= 1 ORDER BY COALESCE(a.x, b.x, 999) ASC",
    ordered=true,
  )
  assert_eq(r_having.rows.length(), 4)
  r10_fj_cell_int(r_having, 0, 0, 10)
  r10_fj_cell_int(r_having, 0, 1, 1)
  r10_fj_cell_int(r_having, 1, 0, 20)
  r10_fj_cell_int(r_having, 1, 1, 1)
  r10_fj_cell_int(r_having, 2, 0, 30)
  r10_fj_cell_int(r_having, 2, 1, 1)
  assert_true(r10_fj_cell_is_null(r_having, 3, 0))
  r10_fj_cell_int(r_having, 3, 1, 2)
}

///|
test "Round 10: FULL JOIN inside CTE, derived tables, subqueries, set-op branches and EXPLAIN labels (O0..O8)" {
  let (db0, db7) = r10_fj_setup()

  // CTE body.
  let r_cte = r10_fj_assert_equiv_all(
    db0,
    db7,
    "WITH c AS (SELECT l.k AS lk, r.k AS rk FROM adv_rj_l l FULL JOIN adv_rj_r r ON l.k = r.k) SELECT COUNT(*) FROM c",
    ordered=false,
  )
  r10_fj_cell_int(r_cte, 0, 0, 7)
  let r_cte2 = r10_fj_assert_equiv_all(
    db0,
    db7,
    "WITH c AS (SELECT l.k AS lk, r.rv FROM adv_rj_l l FULL JOIN adv_rj_r r ON l.k = r.k) SELECT lk, rv FROM c ORDER BY COALESCE(lk, 999) ASC, COALESCE(rv, '') ASC",
    ordered=true,
  )
  assert_eq(r_cte2.rows.length(), 7)

  // Derived table.
  let r_derived = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT t.lk, t.rv FROM (SELECT l.k AS lk, r.rv FROM adv_rj_l l FULL JOIN adv_rj_r r ON l.k = r.k) t ORDER BY COALESCE(t.lk, 999) ASC, COALESCE(t.rv, '') ASC",
    ordered=true,
  )
  assert_eq(r_derived.rows.length(), 7)
  r10_fj_cell_int(r_derived, 0, 0, 1)
  assert_true(r10_fj_cell_is_null(r_derived, 0, 1))

  // IN / EXISTS subqueries containing FULL JOIN.
  let r_in = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT id FROM a WHERE id IN (SELECT b.id FROM a FULL JOIN b ON a.x = b.x WHERE b.id IS NOT NULL) ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r_in.rows.length(), 2)
  r10_fj_cell_int(r_in, 0, 0, 1)
  r10_fj_cell_int(r_in, 1, 0, 2)
  let r_exists = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT id FROM a WHERE EXISTS (SELECT 1 FROM a a2 FULL JOIN b ON a2.x = b.x WHERE a2.id = a.id AND b.id IS NOT NULL) ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r_exists.rows.length(), 1)
  r10_fj_cell_int(r_exists, 0, 0, 1)

  // Set-op branches containing FULL JOIN.
  let r_union = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT l.k AS k FROM adv_rj_l l FULL JOIN adv_rj_r r ON l.k = r.k UNION SELECT r.k AS k FROM adv_rj_l l FULL JOIN adv_rj_r r ON l.k = r.k ORDER BY k ASC",
    ordered=true,
  )
  assert_eq(r_union.rows.length(), 5)
  r10_fj_cell_int(r_union, 0, 0, 1)
  r10_fj_cell_int(r_union, 1, 0, 2)
  r10_fj_cell_int(r_union, 2, 0, 3)
  r10_fj_cell_int(r_union, 3, 0, 4)
  assert_true(r10_fj_cell_is_null(r_union, 4, 0))
  let r_union_all = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT l.k AS k FROM adv_rj_l l FULL JOIN adv_rj_r r ON l.k = r.k UNION ALL SELECT r.k AS k FROM adv_rj_l l FULL JOIN adv_rj_r r ON l.k = r.k",
    ordered=false,
  )
  assert_eq(r_union_all.rows.length(), 14)

  // EXPLAIN labels: logical `FULL OUTER JOIN`, physical NestedLoop/HashJoin.
  let plan_o0 = db7.explain(
    "SELECT * FROM a FULL OUTER JOIN b ON a.x = b.x",
    level=O0_Baseline,
  )
  assert_true(plan_o0.contains("FULL OUTER JOIN"))
  assert_true(plan_o0.contains("NestedLoopJoin(FULL OUTER JOIN)"))
  let plan_o2 = db7.explain(
    "SELECT * FROM a FULL OUTER JOIN b ON a.x = b.x",
    level=O2_Physical,
  )
  assert_true(plan_o2.contains("FULL OUTER JOIN"))
  assert_true(plan_o2.contains("HashJoin(FULL OUTER JOIN"))
  assert_true(plan_o2.contains("build=right"))
  assert_false(plan_o2.contains("MergeJoin"))
  for
    lv in [
      @plan.OptLevel::O3_DPhypCBO,
      O4_Cascades,
      O5_Vectorized,
      O6_LateMat,
      O7_HolisticFusion,
      O8_CompiledPipeline,
    ] {
    let p = db7.explain(
      "SELECT * FROM a FULL OUTER JOIN b ON a.x = b.x",
      level=lv,
    )
    assert_true(p.contains("FULL OUTER JOIN"))
    assert_false(p.contains("MergeJoin"))
  }
  let plan_nl = db7.explain(
    "SELECT * FROM a FULL OUTER JOIN b ON a.x < b.x",
    level=O2_Physical,
  )
  assert_true(plan_nl.contains("NestedLoopJoin(FULL OUTER JOIN)"))
  let plan_using = db7.explain(
    "SELECT * FROM a FULL JOIN b USING (x)",
    level=O2_Physical,
  )
  assert_true(plan_using.contains("FULL OUTER JOIN"))
  assert_true(plan_using.contains("Project("))
  let analyze = db7.explain(
    "SELECT * FROM a FULL OUTER JOIN b ON a.x = b.x",
    level=O2_Physical,
    analyze=true,
  )
  assert_true(analyze.contains("FULL OUTER JOIN"))
  assert_true(analyze.contains("rows="))
}

///|
test "Round 10: FULL JOIN chained with INNER/LEFT joins and self-join (O0..O8)" {
  let (db0, db7) = r10_fj_setup()

  // (a FULL JOIN b) INNER JOIN c.
  let r_inner = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT a.id, b.id, c.id FROM a FULL JOIN b ON a.x = b.x JOIN c ON b.x = c.x",
    ordered=false,
  )
  assert_eq(r_inner.rows.length(), 1)
  r10_fj_cell_int(r_inner, 0, 0, 1)
  r10_fj_cell_int(r_inner, 0, 1, 1)
  r10_fj_cell_int(r_inner, 0, 2, 1)

  // (a FULL JOIN b) LEFT JOIN c.
  let r_left = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT a.id, b.id, c.id FROM a FULL JOIN b ON a.x = b.x LEFT JOIN c ON b.x = c.x ORDER BY COALESCE(a.id, 999) ASC, COALESCE(b.id, 999) ASC, COALESCE(c.id, 999) ASC",
    ordered=true,
  )
  assert_eq(r_left.rows.length(), 5)
  r10_fj_cell_int(r_left, 0, 0, 1)
  r10_fj_cell_int(r_left, 0, 1, 1)
  r10_fj_cell_int(r_left, 0, 2, 1)
  r10_fj_cell_int(r_left, 1, 0, 2)
  assert_true(r10_fj_cell_is_null(r_left, 1, 1))
  assert_true(r10_fj_cell_is_null(r_left, 1, 2))
  r10_fj_cell_int(r_left, 2, 0, 3)
  assert_true(r10_fj_cell_is_null(r_left, 2, 1))
  assert_true(r10_fj_cell_is_null(r_left, 2, 2))
  assert_true(r10_fj_cell_is_null(r_left, 3, 0))
  r10_fj_cell_int(r_left, 3, 1, 2)
  assert_true(r10_fj_cell_is_null(r_left, 3, 2))
  assert_true(r10_fj_cell_is_null(r_left, 4, 0))
  r10_fj_cell_int(r_left, 4, 1, 4)
  assert_true(r10_fj_cell_is_null(r_left, 4, 2))

  // (a LEFT JOIN b) FULL JOIN c.
  let r_left_full = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT a.id, b.id, c.id FROM a LEFT JOIN b ON a.x = b.x FULL JOIN c ON b.x = c.x ORDER BY COALESCE(a.id, 999) ASC, COALESCE(b.id, 999) ASC, COALESCE(c.id, 999) ASC",
    ordered=true,
  )
  assert_eq(r_left_full.rows.length(), 4)
  r10_fj_cell_int(r_left_full, 0, 0, 1)
  r10_fj_cell_int(r_left_full, 0, 1, 1)
  r10_fj_cell_int(r_left_full, 0, 2, 1)
  r10_fj_cell_int(r_left_full, 1, 0, 2)
  assert_true(r10_fj_cell_is_null(r_left_full, 1, 1))
  assert_true(r10_fj_cell_is_null(r_left_full, 1, 2))
  r10_fj_cell_int(r_left_full, 2, 0, 3)
  assert_true(r10_fj_cell_is_null(r_left_full, 2, 1))
  assert_true(r10_fj_cell_is_null(r_left_full, 2, 2))
  assert_true(r10_fj_cell_is_null(r_left_full, 3, 0))
  assert_true(r10_fj_cell_is_null(r_left_full, 3, 1))
  r10_fj_cell_int(r_left_full, 3, 2, 5)

  // Self FULL JOIN with aliases: NULL keys never match themselves.
  let r_self = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT l.id, r.id FROM a l FULL JOIN a r ON l.x = r.x ORDER BY COALESCE(l.id, 999) ASC, COALESCE(r.id, 999) ASC",
    ordered=true,
  )
  assert_eq(r_self.rows.length(), 4)
  r10_fj_cell_int(r_self, 0, 0, 1)
  r10_fj_cell_int(r_self, 0, 1, 1)
  r10_fj_cell_int(r_self, 1, 0, 2)
  r10_fj_cell_int(r_self, 1, 1, 2)
  r10_fj_cell_int(r_self, 2, 0, 3)
  assert_true(r10_fj_cell_is_null(r_self, 2, 1))
  assert_true(r10_fj_cell_is_null(r_self, 3, 0))
  r10_fj_cell_int(r_self, 3, 1, 3)

  // FULL JOIN with ON filter chained into INNER JOIN.
  let r_chain_filter = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT a.id, b.id, c.id FROM a FULL JOIN b ON a.x = b.x AND a.v <> 'a2' JOIN c ON b.x = c.x ORDER BY COALESCE(a.id, 999) ASC, COALESCE(b.id, 999) ASC, COALESCE(c.id, 999) ASC",
    ordered=true,
  )
  assert_eq(r_chain_filter.rows.length(), 1)
  r10_fj_cell_int(r_chain_filter, 0, 0, 1)
  r10_fj_cell_int(r_chain_filter, 0, 1, 1)
  r10_fj_cell_int(r_chain_filter, 0, 2, 1)
}

///|
test "Round 10: FULL JOIN optimizer equivalence across O0..O8 with ANALYZE stats" {
  let (db0, db7) = r10_fj_setup()
  let (ns0, ns7) = r10_fj_setup_no_stats()

  let queries = [
    "SELECT l.k AS lk, l.lv, r.k AS rk, r.rv FROM adv_rj_l l FULL OUTER JOIN adv_rj_r r ON l.k = r.k ORDER BY COALESCE(l.k, r.k, 999) ASC, COALESCE(l.lv, '') ASC, COALESCE(r.rv, '') ASC",
    "SELECT * FROM adv_rj_l l FULL OUTER JOIN adv_rj_r r USING (k) ORDER BY COALESCE(k, 999) ASC, COALESCE(lv, '') ASC, COALESCE(rv, '') ASC",
    "SELECT * FROM a FULL JOIN b USING (x) ORDER BY COALESCE(x, 999) ASC, COALESCE(a.id, 999) ASC, COALESCE(b.id, 999) ASC",
    "SELECT * FROM u_l FULL JOIN u_r USING (k1, k2) ORDER BY COALESCE(k1, 999) ASC, COALESCE(k2, 999) ASC, COALESCE(lv, '') ASC, COALESCE(rv, '') ASC",
    "SELECT * FROM a FULL JOIN b USING (x) FULL JOIN c USING (x) ORDER BY COALESCE(x, 999) ASC, COALESCE(a.id, 999) ASC, COALESCE(b.id, 999) ASC, COALESCE(c.id, 999) ASC",
    "SELECT l.k, l.lv, r.k, r.rv FROM adv_rj_l l FULL JOIN adv_rj_r r ON l.k = r.k AND l.lv <> 'L2b' ORDER BY COALESCE(l.k, r.k, 999) ASC, COALESCE(l.lv, '') ASC, COALESCE(r.rv, '') ASC",
    "SELECT l.k, r.k FROM adv_rj_l l FULL JOIN adv_rj_r r ON l.k < r.k ORDER BY COALESCE(l.k, 999) ASC, COALESCE(l.lv, '') ASC, COALESCE(r.k, 999) ASC, COALESCE(r.rv, '') ASC",
    "SELECT COALESCE(l.k, r.k) AS k, COUNT(*) AS cnt, COUNT(l.lv) AS lcnt, COUNT(r.rv) AS rcnt FROM adv_rj_l l FULL OUTER JOIN adv_rj_r r ON l.k = r.k GROUP BY COALESCE(l.k, r.k) ORDER BY COALESCE(l.k, r.k, 999) ASC",
    "SELECT a.id, b.id, c.id FROM a FULL JOIN b ON a.x = b.x LEFT JOIN c ON b.x = c.x ORDER BY COALESCE(a.id, 999) ASC, COALESCE(b.id, 999) ASC, COALESCE(c.id, 999) ASC",
    "SELECT l.k, l.lv, x.id FROM adv_rj_l l FULL OUTER JOIN adv_empty x ON l.k = x.id ORDER BY COALESCE(l.k, 999) ASC, COALESCE(l.lv, '') ASC",
  ]
  for q in queries {
    let r_stats = r10_fj_assert_equiv_all(db0, db7, q, ordered=true)
    let r_nostats = r10_fj_assert_equiv_all(ns0, ns7, q, ordered=true)
    assert_true(@types.results_equiv(r_stats, r_nostats, ordered=true))
  }

  // ANALYZE after data changes must not change results.
  let _ = db0.exec_script("ANALYZE;")
  let _ = db7.exec_script("ANALYZE;")
  let r_after = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM a FULL JOIN b USING (x) ORDER BY COALESCE(x, 999) ASC, COALESCE(a.id, 999) ASC, COALESCE(b.id, 999) ASC",
    ordered=true,
  )
  assert_eq(r_after.rows.length(), 5)
}

///|
test "Round 10: FULL OUTER JOIN conformance A104-A108 semantics (O0..O8)" {
  let (db0, db7) = r10_fj_setup()

  // A104: basic ON.
  let a104 = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT l.k AS lk, l.lv, r.k AS rk, r.rv FROM adv_rj_l l FULL OUTER JOIN adv_rj_r r ON l.k = r.k ORDER BY COALESCE(l.k, r.k, 999) ASC, COALESCE(l.lv, '') ASC, COALESCE(r.rv, '') ASC",
    ordered=true,
  )
  assert_eq(a104.rows.length(), 7)

  // A105: USING.
  let a105 = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM adv_rj_l l FULL OUTER JOIN adv_rj_r r USING (k) ORDER BY COALESCE(k, 999) ASC, COALESCE(lv, '') ASC, COALESCE(rv, '') ASC",
    ordered=true,
  )
  assert_eq(a105.columns.length(), 3)
  assert_eq(a105.rows.length(), 7)

  // A106: WHERE unmatched only.
  let a106 = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT l.k AS lk, r.k AS rk FROM adv_rj_l l FULL OUTER JOIN adv_rj_r r ON l.k = r.k WHERE l.k IS NULL OR r.k IS NULL ORDER BY COALESCE(l.k, r.k, 999) ASC, COALESCE(l.lv, '') ASC, COALESCE(r.rv, '') ASC",
    ordered=true,
  )
  assert_eq(a106.rows.length(), 4)

  // A107: aggregate + NULL group.
  let a107 = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT COALESCE(l.k, r.k) AS k, COUNT(*) AS cnt, COUNT(l.lv) AS lcnt, COUNT(r.rv) AS rcnt FROM adv_rj_l l FULL OUTER JOIN adv_rj_r r ON l.k = r.k GROUP BY COALESCE(l.k, r.k) ORDER BY COALESCE(l.k, r.k, 999) ASC",
    ordered=true,
  )
  assert_eq(a107.rows.length(), 5)
  assert_true(r10_fj_cell_is_null(a107, 4, 0))
  r10_fj_cell_int(a107, 4, 1, 2)
  r10_fj_cell_int(a107, 4, 2, 1)
  r10_fj_cell_int(a107, 4, 3, 1)

  // A108: empty right table.
  let a108 = r10_fj_assert_equiv_all(
    db0,
    db7,
    "SELECT l.k, l.lv, x.id FROM adv_rj_l l FULL OUTER JOIN adv_empty x ON l.k = x.id ORDER BY COALESCE(l.k, 999) ASC, COALESCE(l.lv, '') ASC",
    ordered=true,
  )
  assert_eq(a108.rows.length(), 5)
  assert_true(r10_fj_cell_is_null(a108, 0, 2))
  assert_true(r10_fj_cell_is_null(a108, 4, 2))
}
