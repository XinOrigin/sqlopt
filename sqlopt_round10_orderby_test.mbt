///|
/// Round 10 (`R10-W2-05`): compound `ORDER BY` + `SELECT *` + `GROUP BY` fixes.
/// Covers multi-key mixed ASC/DESC, expression/alias/ordinal `ORDER BY`,
/// `SELECT *` expansion across JOIN/USING/NATURAL and duplicate column names,
/// `GROUP BY` with SELECT-list aliases/ordinals/expressions, A19/A20/A21/
/// A78-A80/A96 regressions, EXPLAIN/EXPLAIN ANALYZE, and bit-exact
/// `O0 === O1 === ... === O8` equivalence.

///|
fn r10_ob_as_int(v : @types.Value) -> Int32 {
  match v {
    Int(i) => i
    _ => abort("Expected Int value")
  }
}

///|
fn r10_ob_as_str(v : @types.Value) -> String {
  match v {
    Str(s) => s
    _ => abort("Expected Str value")
  }
}

///|
fn r10_ob_as_float(v : @types.Value) -> Double {
  match v {
    Float(f) => f
    Int(i) => i.to_double()
    _ => abort("Expected Float value")
  }
}

///|
fn r10_ob_err(f : () -> Unit raise @types.SqlOptError) -> String {
  try {
    f()
    ""
  } catch {
    e => e.message()
  }
}

///|
fn r10_ob_assert_equiv_all(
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
    let r = db7.query_with_level(sql_text, lv)
    assert_true(@types.results_equiv(r0, r, ordered~))
  }
  r0
}

///|
fn r10_ob_setup() -> (@sqlopt.Database, @sqlopt.Database) raise {
  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db7 = @sqlopt.Database::new(level=O7_HolisticFusion)
  let script =
    #|CREATE TABLE t1 (id INT NOT NULL, a INT, b INT, grp TEXT);
    #|INSERT INTO t1 VALUES (1, 2, 5, 'x'), (2, 1, 5, 'x'), (3, 2, 3, 'y'), (4, NULL, 1, 'y'), (5, 1, NULL, NULL), (6, 2, 5, 'z');
    #|CREATE TABLE t2 (id INT NOT NULL, a INT, c TEXT);
    #|INSERT INTO t2 VALUES (1, 10, 'p'), (2, 20, 'q'), (3, 30, 'r');
    #|CREATE TABLE j1 (k INT, x INT);
    #|INSERT INTO j1 VALUES (1, 10), (2, 20), (3, 30), (NULL, 40);
    #|CREATE TABLE j2 (k INT, y INT);
    #|INSERT INTO j2 VALUES (2, 200), (3, 300), (4, 400), (NULL, 500);
    #|CREATE TABLE da (id INT, d_id INT, v INT);
    #|INSERT INTO da VALUES (1, 10, 100), (2, 20, 200);
    #|CREATE TABLE db (id INT, d_id INT, w INT);
    #|INSERT INTO db VALUES (1, 10, 1000), (3, 30, 3000);
    #|CREATE TABLE small (k INT, tag TEXT);
    #|INSERT INTO small VALUES (0, 'z'), (1, 'y'), (2, 'x'), (3, 'w'), (4, 'v'), (5, 'u'), (6, 't');
    #|CREATE TABLE dup (k INT, tag TEXT);
    #|INSERT INTO dup VALUES (0, 'd0'), (1, 'd1'), (1, 'd1b'), (2, 'd2'), (2, 'd2b'), (3, 'd3');
    #|CREATE TABLE dst (g TEXT, c INT);
    #|CREATE TABLE adv_emp (e_id INT NOT NULL, d_id INT, name TEXT NOT NULL, salary INT, bonus FLOAT, active BOOL, tier TEXT);
    #|INSERT INTO adv_emp VALUES
    #|  (101, 1, 'Alice', 120, 15.5, TRUE, 'SR'),
    #|  (102, 1, 'Bob', 80, NULL, TRUE, 'JR'),
    #|  (103, 1, 'Cara', NULL, -5.25, FALSE, NULL),
    #|  (104, 2, 'Dan', 200, 0.0, TRUE, 'SR'),
    #|  (105, 4, 'Eve', 90, 10.0, FALSE, 'MID'),
    #|  (106, NULL, 'Orphan', 150, NULL, NULL, NULL);
    #|CREATE TABLE adv_strings (s_id INT NOT NULL, grp INT NOT NULL, code TEXT, pat_target TEXT);
    #|INSERT INTO adv_strings VALUES
    #|  (1, 1, '', 'foo_bar'), (2, 1, 'A', 'fooXbar'), (3, 1, 'AA', 'fooXXbar'), (4, 1, 'B', 'FOO_bar'),
    #|  (5, 2, 'a', 'A123Z'), (6, 2, '10', 'AZ'), (7, 2, '2', NULL), (8, 2, NULL, 'plain'),
    #|  (9, 99, NULL, NULL), (10, 99, NULL, 'only_pat');
    #|CREATE TABLE adv_nums (n_id INT NOT NULL, grp INT, a INT, b INT, f FLOAT);
    #|INSERT INTO adv_nums VALUES
    #|  (1, -10, -7, 2, -3.5), (2, -10, -7, 2, -1.5), (3, -10, 15, -4, 4.0),
    #|  (4, -1, 0, 3, 0.0), (5, -1, NULL, 5, 12.5), (6, 3, NULL, 1, NULL),
    #|  (7, 3, NULL, 2, NULL), (8, NULL, -1, 2, 10.0), (9, NULL, -1, 2, 20.0), (10, NULL, 5, NULL, NULL);
    #|CREATE VIEW v_grp AS SELECT grp AS g, COUNT(*) AS c FROM t1 GROUP BY g;
    #|CREATE VIEW v_ord AS SELECT grp, COUNT(*) AS c FROM t1 GROUP BY 1;
    #|CREATE VIEW v_expr AS SELECT a + b AS s, COUNT(*) AS c FROM t1 GROUP BY s;
    #|CREATE VIEW v_star AS SELECT * FROM t1 GROUP BY grp;
  let _ = db0.exec_script(script)
  let _ = db7.exec_script(script)
  let big_sb = StringBuilder()
  big_sb.write_string(
    "CREATE TABLE big (id INT NOT NULL, a INT, b INT, grp TEXT);\n",
  )
  big_sb.write_string("INSERT INTO big VALUES ")
  for i in 1..<131 {
    if i > 1 {
      big_sb.write_string(",")
    }
    let a = if i % 13 == 0 { "NULL" } else { (i % 7).to_string() }
    let b = if i % 11 == 0 { "NULL" } else { (i % 5).to_string() }
    let grp = "'g" + (i % 11).to_string() + "'"
    big_sb.write_string(
      "(" + i.to_string() + "," + a + "," + b + "," + grp + ")",
    )
  }
  big_sb.write_string(";\nANALYZE;\n")
  let big_script = big_sb.to_string()
  let _ = db0.exec_script(big_script)
  let _ = db7.exec_script(big_script)
  (db0, db7)
}

///|
test "Round 10: multi-key mixed ASC/DESC ORDER BY with expressions, aliases and ordinals (O0..O8)" {
  let (db0, db7) = r10_ob_setup()

  let r_asc_desc = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT id, a, b FROM t1 ORDER BY a ASC, b DESC, id ASC",
    ordered=true,
  )
  assert_eq(r_asc_desc.rows.length(), 6)
  assert_eq(r10_ob_as_int(r_asc_desc.rows[0][0]), 5)
  assert_eq(r10_ob_as_int(r_asc_desc.rows[1][0]), 2)
  assert_eq(r10_ob_as_int(r_asc_desc.rows[2][0]), 1)
  assert_eq(r10_ob_as_int(r_asc_desc.rows[3][0]), 6)
  assert_eq(r10_ob_as_int(r_asc_desc.rows[4][0]), 3)
  assert_eq(r10_ob_as_int(r_asc_desc.rows[5][0]), 4)

  let r_desc_asc = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT id, a, b FROM t1 ORDER BY a DESC, b ASC, id ASC",
    ordered=true,
  )
  assert_eq(r10_ob_as_int(r_desc_asc.rows[0][0]), 4)
  assert_eq(r10_ob_as_int(r_desc_asc.rows[1][0]), 3)
  assert_eq(r10_ob_as_int(r_desc_asc.rows[2][0]), 1)
  assert_eq(r10_ob_as_int(r_desc_asc.rows[3][0]), 6)
  assert_eq(r10_ob_as_int(r_desc_asc.rows[4][0]), 2)
  assert_eq(r10_ob_as_int(r_desc_asc.rows[5][0]), 5)

  let r_asc_asc = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT id, a, b FROM t1 ORDER BY a ASC, b ASC, id ASC",
    ordered=true,
  )
  assert_eq(r10_ob_as_int(r_asc_asc.rows[0][0]), 2)
  assert_eq(r10_ob_as_int(r_asc_asc.rows[1][0]), 5)
  assert_eq(r10_ob_as_int(r_asc_asc.rows[5][0]), 4)

  let r_desc_desc = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT id, a, b FROM t1 ORDER BY a DESC, b DESC, id ASC",
    ordered=true,
  )
  assert_eq(r10_ob_as_int(r_desc_desc.rows[0][0]), 4)
  assert_eq(r10_ob_as_int(r_desc_desc.rows[1][0]), 1)
  assert_eq(r10_ob_as_int(r_desc_desc.rows[2][0]), 6)
  assert_eq(r10_ob_as_int(r_desc_desc.rows[3][0]), 3)
  assert_eq(r10_ob_as_int(r_desc_desc.rows[4][0]), 5)
  assert_eq(r10_ob_as_int(r_desc_desc.rows[5][0]), 2)

  let r_expr = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT id, a, b FROM t1 ORDER BY a + b DESC, id ASC",
    ordered=true,
  )
  assert_eq(r10_ob_as_int(r_expr.rows[0][0]), 4)
  assert_eq(r10_ob_as_int(r_expr.rows[1][0]), 5)
  assert_eq(r10_ob_as_int(r_expr.rows[2][0]), 1)
  assert_eq(r10_ob_as_int(r_expr.rows[3][0]), 6)
  assert_eq(r10_ob_as_int(r_expr.rows[4][0]), 2)
  assert_eq(r10_ob_as_int(r_expr.rows[5][0]), 3)

  let r_alias = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a AS x, b AS y, id FROM t1 ORDER BY x DESC, y ASC, id ASC",
    ordered=true,
  )
  assert_eq(r_alias.columns[0], "x")
  assert_eq(r_alias.columns[1], "y")
  assert_eq(r10_ob_as_int(r_alias.rows[0][2]), 4)
  assert_eq(r10_ob_as_int(r_alias.rows[1][2]), 3)
  assert_eq(r10_ob_as_int(r_alias.rows[5][2]), 5)

  let r_alias_expr = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a AS x, b AS y, id FROM t1 ORDER BY x + 0 DESC, y ASC, id ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_alias, r_alias_expr, ordered=true))

  let r_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a, b, id FROM t1 ORDER BY 1 DESC, 2 ASC, 3 ASC",
    ordered=true,
  )
  assert_eq(r10_ob_as_int(r_ord.rows[0][2]), 4)
  assert_eq(r10_ob_as_int(r_ord.rows[1][2]), 3)
  assert_eq(r10_ob_as_int(r_ord.rows[5][2]), 5)

  let r_ord_mix = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a, b, id FROM t1 ORDER BY 1 DESC, b ASC, 3 ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_ord, r_ord_mix, ordered=true))

  let r_lim = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT id, a, b FROM t1 ORDER BY a DESC, b ASC, id ASC LIMIT 3 OFFSET 1",
    ordered=true,
  )
  assert_eq(r_lim.rows.length(), 3)
  assert_eq(r10_ob_as_int(r_lim.rows[0][0]), 3)
  assert_eq(r10_ob_as_int(r_lim.rows[1][0]), 1)
  assert_eq(r10_ob_as_int(r_lim.rows[2][0]), 6)

  let r_lim0 = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT id, a, b FROM t1 ORDER BY a DESC, b ASC, id ASC LIMIT 0",
    ordered=true,
  )
  assert_eq(r_lim0.rows.length(), 0)

  let r_lim_all = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT id, a, b FROM t1 ORDER BY a DESC, b ASC, id ASC LIMIT 100",
    ordered=true,
  )
  assert_eq(r_lim_all.rows.length(), 6)

  let r_lim_off = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT id, a, b FROM t1 ORDER BY a DESC, b ASC, id ASC LIMIT 2 OFFSET 100",
    ordered=true,
  )
  assert_eq(r_lim_off.rows.length(), 0)

  let r_dist = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT DISTINCT a, b FROM t1 ORDER BY a DESC, b ASC",
    ordered=true,
  )
  assert_eq(r_dist.rows.length(), 5)
  assert_true(r_dist.rows[0][0] is Null)
  assert_eq(r10_ob_as_int(r_dist.rows[1][0]), 2)
  assert_eq(r10_ob_as_int(r_dist.rows[1][1]), 3)

  let r_dist_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT DISTINCT a, b FROM t1 ORDER BY 1 DESC, 2 ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_dist, r_dist_ord, ordered=true))

  let r_dist_expr = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT DISTINCT a, b FROM t1 ORDER BY a + 0 DESC, b ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_dist, r_dist_expr, ordered=true))

  let r_win = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT id, ROW_NUMBER() OVER (ORDER BY a DESC, b ASC, id ASC) AS rn FROM t1 ORDER BY rn DESC, id ASC",
    ordered=true,
  )
  assert_eq(r_win.rows.length(), 6)
  assert_eq(r10_ob_as_int(r_win.rows[0][0]), 5)
  assert_eq(r10_ob_as_int(r_win.rows[0][1]), 6)

  let r_win_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT id, ROW_NUMBER() OVER (ORDER BY a DESC, b ASC, id ASC) AS rn FROM t1 ORDER BY 2 DESC, 1 ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_win, r_win_ord, ordered=true))

  let r_win_expr = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT id, ROW_NUMBER() OVER (ORDER BY a DESC, b ASC, id ASC) AS rn FROM t1 ORDER BY rn + 0 DESC, id ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_win, r_win_expr, ordered=true))

  let r_win_direct = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT id FROM t1 ORDER BY ROW_NUMBER() OVER (ORDER BY a DESC, b ASC, id ASC) DESC, id ASC",
    ordered=true,
  )
  assert_eq(r_win_direct.rows.length(), 6)
  assert_eq(r10_ob_as_int(r_win_direct.rows[0][0]), 5)
}

///|
test "Round 10: multi-key mixed ASC/DESC ORDER BY on aggregates, joins, set ops and large inputs (O0..O8)" {
  let (db0, db7) = r10_ob_setup()

  let r_agg = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT grp, SUM(a) AS s, COUNT(*) AS c FROM t1 GROUP BY grp ORDER BY s DESC, grp ASC",
    ordered=true,
  )
  assert_eq(r_agg.rows.length(), 4)
  assert_eq(r10_ob_as_str(r_agg.rows[0][0]), "x")
  assert_eq(r10_ob_as_int(r_agg.rows[0][1]), 3)
  assert_eq(r10_ob_as_int(r_agg.rows[1][1]), 2)
  assert_eq(r10_ob_as_str(r_agg.rows[1][0]), "y")
  assert_eq(r10_ob_as_str(r_agg.rows[2][0]), "z")
  assert_true(r_agg.rows[3][0] is Null)

  let r_agg_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT grp, SUM(a) AS s, COUNT(*) AS c FROM t1 GROUP BY grp ORDER BY 2 DESC, 1 ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_agg, r_agg_ord, ordered=true))

  let r_agg_expr = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT grp, SUM(a) AS s, COUNT(*) AS c FROM t1 GROUP BY grp ORDER BY s + 1 DESC, grp ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_agg, r_agg_expr, ordered=true))

  let r_agg_alias = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT grp AS g, COUNT(*) AS c FROM t1 GROUP BY g ORDER BY c DESC, g ASC",
    ordered=true,
  )
  assert_eq(r_agg_alias.rows.length(), 4)
  assert_eq(r10_ob_as_str(r_agg_alias.rows[0][0]), "x")
  assert_eq(r10_ob_as_int(r_agg_alias.rows[0][1]), 2)
  assert_eq(r10_ob_as_str(r_agg_alias.rows[1][0]), "y")
  assert_eq(r10_ob_as_str(r_agg_alias.rows[2][0]), "z")
  assert_true(r_agg_alias.rows[3][0] is Null)

  let r_agg_alias_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT grp AS g, COUNT(*) AS c FROM t1 GROUP BY 1 ORDER BY 2 DESC, 1 ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_agg_alias, r_agg_alias_ord, ordered=true))

  let r_agg_2key = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a, b, COUNT(*) AS c FROM t1 GROUP BY a, b ORDER BY c DESC, a ASC, b DESC",
    ordered=true,
  )
  assert_eq(r_agg_2key.rows.length(), 5)
  assert_eq(r10_ob_as_int(r_agg_2key.rows[0][0]), 2)
  assert_eq(r10_ob_as_int(r_agg_2key.rows[0][1]), 5)
  assert_eq(r10_ob_as_int(r_agg_2key.rows[0][2]), 2)

  let r_agg_2key_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a, b, COUNT(*) AS c FROM t1 GROUP BY 1, 2 ORDER BY 3 DESC, 1 ASC, 2 DESC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_agg_2key, r_agg_2key_ord, ordered=true))

  let r_agg_expr_key = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a + b AS s, COUNT(*) AS c FROM t1 GROUP BY a + b ORDER BY s DESC, c ASC",
    ordered=true,
  )
  assert_eq(r_agg_expr_key.rows.length(), 4)
  assert_true(r_agg_expr_key.rows[0][0] is Null)
  assert_eq(r10_ob_as_int(r_agg_expr_key.rows[0][1]), 2)
  assert_eq(r10_ob_as_int(r_agg_expr_key.rows[1][0]), 7)
  assert_eq(r10_ob_as_int(r_agg_expr_key.rows[2][0]), 6)
  assert_eq(r10_ob_as_int(r_agg_expr_key.rows[3][0]), 5)

  let r_agg_expr_key_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a + b AS s, COUNT(*) AS c FROM t1 GROUP BY 1 ORDER BY s DESC, c ASC",
    ordered=true,
  )
  assert_true(
    @types.results_equiv(r_agg_expr_key, r_agg_expr_key_ord, ordered=true),
  )

  let r_agg_win = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT grp, RANK() OVER (ORDER BY SUM(a) DESC) AS rk FROM t1 GROUP BY grp ORDER BY rk ASC, grp ASC",
    ordered=true,
  )
  assert_eq(r_agg_win.rows.length(), 4)
  assert_eq(r10_ob_as_str(r_agg_win.rows[0][0]), "x")
  assert_eq(r10_ob_as_int(r_agg_win.rows[0][1]), 1)
  assert_eq(r10_ob_as_str(r_agg_win.rows[1][0]), "y")
  assert_eq(r10_ob_as_int(r_agg_win.rows[1][1]), 2)
  assert_eq(r10_ob_as_str(r_agg_win.rows[2][0]), "z")
  assert_eq(r10_ob_as_int(r_agg_win.rows[2][1]), 2)
  assert_true(r_agg_win.rows[3][0] is Null)
  assert_eq(r10_ob_as_int(r_agg_win.rows[3][1]), 4)

  let r_agg_win_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT grp, RANK() OVER (ORDER BY SUM(a) DESC) AS rk FROM t1 GROUP BY 1 ORDER BY 2 ASC, 1 ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_agg_win, r_agg_win_ord, ordered=true))

  let r_join = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT k AS kk, x, y FROM j1 FULL JOIN j2 USING (k) ORDER BY kk DESC, x ASC, y ASC",
    ordered=true,
  )
  assert_eq(r_join.rows.length(), 6)
  assert_true(r_join.rows[0][0] is Null)
  assert_eq(r10_ob_as_int(r_join.rows[0][1]), 40)
  assert_true(r_join.rows[1][0] is Null)
  assert_true(r_join.rows[1][1] is Null)
  assert_eq(r10_ob_as_int(r_join.rows[2][0]), 4)
  assert_eq(r10_ob_as_int(r_join.rows[5][0]), 1)

  let r_nat = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT k AS kk, x, y FROM j1 NATURAL FULL JOIN j2 ORDER BY kk DESC, x ASC, y ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_join, r_nat, ordered=true))

  let r_join_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT k AS kk, x, y FROM j1 FULL JOIN j2 USING (k) ORDER BY 1 DESC, 2 ASC, 3 ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_join, r_join_ord, ordered=true))

  let r_nat_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT k AS kk, x, y FROM j1 NATURAL FULL JOIN j2 ORDER BY 1 DESC, 2 ASC, 3 ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_join, r_nat_ord, ordered=true))

  let r_join_expr = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT k AS kk, x, y FROM j1 FULL JOIN j2 USING (k) ORDER BY kk + 0 DESC, x ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_join, r_join_expr, ordered=true))

  let r_nat_expr = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT k AS kk, x, y FROM j1 NATURAL FULL JOIN j2 ORDER BY kk + 0 DESC, x ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_join, r_nat_expr, ordered=true))

  let r_union_all = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a AS x, b AS y FROM t1 UNION ALL SELECT a, b FROM t1 ORDER BY x DESC, y ASC",
    ordered=true,
  )
  assert_eq(r_union_all.rows.length(), 12)
  assert_true(r_union_all.rows[0][0] is Null)
  assert_eq(r10_ob_as_int(r_union_all.rows[0][1]), 1)

  let r_union_all_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a AS x, b AS y FROM t1 UNION ALL SELECT a, b FROM t1 ORDER BY 1 DESC, 2 ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_union_all, r_union_all_ord, ordered=true))

  let r_union = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a AS x, b AS y FROM t1 UNION SELECT a, b FROM t1 ORDER BY x DESC, y ASC",
    ordered=true,
  )
  assert_eq(r_union.rows.length(), 5)
  assert_true(r_union.rows[0][0] is Null)

  let r_intersect = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a AS x, b AS y FROM t1 INTERSECT SELECT a, b FROM t1 ORDER BY x DESC, y ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_union, r_intersect, ordered=true))

  let r_except = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a AS x, b AS y FROM t1 EXCEPT SELECT a, b FROM t1 ORDER BY x DESC, y ASC",
    ordered=true,
  )
  assert_eq(r_except.rows.length(), 0)

  let r_big1 = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT id, a, b FROM big ORDER BY a ASC, b DESC, id ASC LIMIT 20 OFFSET 30",
    ordered=true,
  )
  assert_eq(r_big1.rows.length(), 20)
  assert_eq(r10_ob_as_int(r_big1.rows[0][0]), 106)
  assert_eq(r10_ob_as_int(r_big1.rows[19][0]), 51)

  let r_big2 = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT id, a, b FROM big ORDER BY a DESC, b ASC, id ASC LIMIT 20 OFFSET 30",
    ordered=true,
  )
  assert_eq(r_big2.rows.length(), 20)
  assert_eq(r10_ob_as_int(r_big2.rows[0][0]), 96)
  assert_eq(r10_ob_as_int(r_big2.rows[19][0]), 67)

  let r_big_grp = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT grp, COUNT(*) AS c FROM big GROUP BY grp ORDER BY c DESC, grp ASC LIMIT 5 OFFSET 2",
    ordered=true,
  )
  assert_eq(r_big_grp.rows.length(), 5)
  assert_eq(r10_ob_as_str(r_big_grp.rows[0][0]), "g3")
  assert_eq(r10_ob_as_int(r_big_grp.rows[0][1]), 12)
  assert_eq(r10_ob_as_str(r_big_grp.rows[4][0]), "g7")
  assert_eq(r10_ob_as_int(r_big_grp.rows[4][1]), 12)

  let r_big_m = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT id % 100 AS m, COUNT(*) AS c FROM big GROUP BY m ORDER BY c DESC, m ASC LIMIT 10 OFFSET 5",
    ordered=true,
  )
  assert_eq(r_big_m.rows.length(), 10)
  assert_eq(r10_ob_as_int(r_big_m.rows[0][0]), 6)
  assert_eq(r10_ob_as_int(r_big_m.rows[0][1]), 2)
  assert_eq(r10_ob_as_int(r_big_m.rows[9][0]), 15)

  let r_big_ab = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a, b, COUNT(*) AS c FROM big GROUP BY a, b ORDER BY c DESC, a ASC, b DESC LIMIT 10 OFFSET 3",
    ordered=true,
  )
  assert_eq(r_big_ab.rows.length(), 10)
  assert_eq(r10_ob_as_int(r_big_ab.rows[0][0]), 2)
  assert_eq(r10_ob_as_int(r_big_ab.rows[0][1]), 3)
  assert_eq(r10_ob_as_int(r_big_ab.rows[0][2]), 4)
  assert_eq(r10_ob_as_int(r_big_ab.rows[9][0]), 0)
  assert_eq(r10_ob_as_int(r_big_ab.rows[9][1]), 1)
  assert_eq(r10_ob_as_int(r_big_ab.rows[9][2]), 3)

  let r_big_win = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT id, ROW_NUMBER() OVER (ORDER BY a DESC, b ASC, id ASC) AS rn FROM big ORDER BY rn DESC LIMIT 20 OFFSET 30",
    ordered=true,
  )
  assert_eq(r_big_win.rows.length(), 20)
  assert_eq(r10_ob_as_int(r_big_win.rows[0][0]), 1)
  assert_eq(r10_ob_as_int(r_big_win.rows[0][1]), 100)
  assert_eq(r10_ob_as_int(r_big_win.rows[19][0]), 51)
  assert_eq(r10_ob_as_int(r_big_win.rows[19][1]), 81)

  let r_big_join = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT big.id, small.tag FROM big JOIN small ON big.a = small.k ORDER BY big.a DESC, big.id ASC, small.tag ASC LIMIT 20 OFFSET 10",
    ordered=true,
  )
  assert_eq(r_big_join.rows.length(), 20)
  assert_eq(r10_ob_as_int(r_big_join.rows[0][0]), 83)
  assert_eq(r10_ob_as_str(r_big_join.rows[0][1]), "t")
  assert_eq(r10_ob_as_int(r_big_join.rows[19][0]), 103)
  assert_eq(r10_ob_as_str(r_big_join.rows[19][1]), "u")

  let r_big_star = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM big JOIN small ON big.a = small.k ORDER BY 1 DESC, 2 ASC, 6 ASC LIMIT 20 OFFSET 10",
    ordered=true,
  )
  assert_eq(r_big_star.rows.length(), 20)
  assert_eq(r10_ob_as_int(r_big_star.rows[0][0]), 119)
  assert_eq(r10_ob_as_int(r_big_star.rows[0][1]), 0)
  assert_eq(r10_ob_as_int(r_big_star.rows[0][2]), 4)
  assert_eq(r10_ob_as_str(r_big_star.rows[0][3]), "g9")
  assert_eq(r10_ob_as_int(r_big_star.rows[0][4]), 0)
  assert_eq(r10_ob_as_str(r_big_star.rows[0][5]), "z")
  assert_eq(r10_ob_as_int(r_big_star.rows[19][0]), 98)
  assert_eq(r10_ob_as_int(r_big_star.rows[19][1]), 0)
  assert_eq(r10_ob_as_int(r_big_star.rows[19][2]), 3)
  assert_eq(r10_ob_as_str(r_big_star.rows[19][3]), "g10")
  assert_eq(r10_ob_as_int(r_big_star.rows[19][4]), 0)
  assert_eq(r10_ob_as_str(r_big_star.rows[19][5]), "z")
}

///|
test "Round 10: A19/A20/A21/A78-A80/A96 ORDER BY + LIMIT/OFFSET regression (O0..O8)" {
  let (db0, db7) = r10_ob_setup()

  let r_a19 = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT e_id, name, COALESCE(salary, -1) AS eff_sal FROM adv_emp ORDER BY eff_sal DESC, e_id ASC LIMIT 3 OFFSET 2",
    ordered=true,
  )
  assert_eq(r_a19.columns.length(), 3)
  assert_eq(r_a19.columns[2], "eff_sal")
  assert_eq(r_a19.rows.length(), 3)
  assert_eq(r10_ob_as_int(r_a19.rows[0][0]), 101)
  assert_eq(r10_ob_as_str(r_a19.rows[0][1]), "Alice")
  assert_eq(r10_ob_as_int(r_a19.rows[0][2]), 120)
  assert_eq(r10_ob_as_int(r_a19.rows[1][0]), 105)
  assert_eq(r10_ob_as_int(r_a19.rows[1][2]), 90)
  assert_eq(r10_ob_as_int(r_a19.rows[2][0]), 102)
  assert_eq(r10_ob_as_int(r_a19.rows[2][2]), 80)

  let r_a19_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT e_id, name, COALESCE(salary, -1) AS eff_sal FROM adv_emp ORDER BY 3 DESC, 1 ASC LIMIT 3 OFFSET 2",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_a19, r_a19_ord, ordered=true))

  let r_a19_expr = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT e_id, name, COALESCE(salary, -1) AS eff_sal FROM adv_emp ORDER BY COALESCE(salary, -1) DESC, e_id ASC LIMIT 3 OFFSET 2",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_a19, r_a19_expr, ordered=true))

  let r_a20 = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT e_id, bonus FROM adv_emp ORDER BY bonus ASC, e_id ASC LIMIT 5 OFFSET 1",
    ordered=true,
  )
  assert_eq(r_a20.rows.length(), 5)
  assert_eq(r10_ob_as_int(r_a20.rows[0][0]), 104)
  assert_true(@types.value_equiv(r_a20.rows[0][1], Float(0.0)))
  assert_eq(r10_ob_as_int(r_a20.rows[1][0]), 105)
  assert_eq(r10_ob_as_float(r_a20.rows[1][1]), 10.0)
  assert_eq(r10_ob_as_int(r_a20.rows[2][0]), 101)
  assert_eq(r10_ob_as_float(r_a20.rows[2][1]), 15.5)
  assert_eq(r10_ob_as_int(r_a20.rows[3][0]), 102)
  assert_true(r_a20.rows[3][1] is Null)
  assert_eq(r10_ob_as_int(r_a20.rows[4][0]), 106)
  assert_true(r_a20.rows[4][1] is Null)

  let r_a20_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT e_id, bonus FROM adv_emp ORDER BY 2 ASC, 1 ASC LIMIT 5 OFFSET 1",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_a20, r_a20_ord, ordered=true))

  let r_a21 = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT e_id, bonus FROM adv_emp ORDER BY bonus DESC, e_id ASC LIMIT 5",
    ordered=true,
  )
  assert_eq(r_a21.rows.length(), 5)
  assert_eq(r10_ob_as_int(r_a21.rows[0][0]), 102)
  assert_true(r_a21.rows[0][1] is Null)
  assert_eq(r10_ob_as_int(r_a21.rows[1][0]), 106)
  assert_true(r_a21.rows[1][1] is Null)
  assert_eq(r10_ob_as_int(r_a21.rows[2][0]), 101)
  assert_eq(r10_ob_as_float(r_a21.rows[2][1]), 15.5)
  assert_eq(r10_ob_as_int(r_a21.rows[3][0]), 105)
  assert_eq(r10_ob_as_float(r_a21.rows[3][1]), 10.0)
  assert_eq(r10_ob_as_int(r_a21.rows[4][0]), 104)
  assert_eq(r10_ob_as_float(r_a21.rows[4][1]), 0.0)

  let r_a21_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT e_id, bonus FROM adv_emp ORDER BY 2 DESC, 1 ASC LIMIT 5",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_a21, r_a21_ord, ordered=true))

  let r_a78 = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT e_id, bonus, salary FROM adv_emp ORDER BY bonus ASC, salary DESC, e_id ASC LIMIT 4 OFFSET 1",
    ordered=true,
  )
  assert_eq(r_a78.rows.length(), 4)
  assert_eq(r10_ob_as_int(r_a78.rows[0][0]), 104)
  assert_eq(r10_ob_as_float(r_a78.rows[0][1]), 0.0)
  assert_eq(r10_ob_as_int(r_a78.rows[0][2]), 200)
  assert_eq(r10_ob_as_int(r_a78.rows[1][0]), 105)
  assert_eq(r10_ob_as_float(r_a78.rows[1][1]), 10.0)
  assert_eq(r10_ob_as_int(r_a78.rows[1][2]), 90)
  assert_eq(r10_ob_as_int(r_a78.rows[2][0]), 101)
  assert_eq(r10_ob_as_float(r_a78.rows[2][1]), 15.5)
  assert_eq(r10_ob_as_int(r_a78.rows[2][2]), 120)
  assert_eq(r10_ob_as_int(r_a78.rows[3][0]), 106)
  assert_true(r_a78.rows[3][1] is Null)
  assert_eq(r10_ob_as_int(r_a78.rows[3][2]), 150)

  let r_a78_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT e_id, bonus, salary FROM adv_emp ORDER BY 2 ASC, 3 DESC, 1 ASC LIMIT 4 OFFSET 1",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_a78, r_a78_ord, ordered=true))

  let r_a79 = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT s_id, code FROM adv_strings ORDER BY code ASC, s_id DESC LIMIT 5 OFFSET 2",
    ordered=true,
  )
  assert_eq(r_a79.rows.length(), 5)
  assert_eq(r10_ob_as_int(r_a79.rows[0][0]), 7)
  assert_eq(r10_ob_as_str(r_a79.rows[0][1]), "2")
  assert_eq(r10_ob_as_int(r_a79.rows[1][0]), 2)
  assert_eq(r10_ob_as_str(r_a79.rows[1][1]), "A")
  assert_eq(r10_ob_as_int(r_a79.rows[2][0]), 3)
  assert_eq(r10_ob_as_str(r_a79.rows[2][1]), "AA")
  assert_eq(r10_ob_as_int(r_a79.rows[3][0]), 4)
  assert_eq(r10_ob_as_str(r_a79.rows[3][1]), "B")
  assert_eq(r10_ob_as_int(r_a79.rows[4][0]), 5)
  assert_eq(r10_ob_as_str(r_a79.rows[4][1]), "a")

  let r_a79_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT s_id, code FROM adv_strings ORDER BY 2 ASC, 1 DESC LIMIT 5 OFFSET 2",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_a79, r_a79_ord, ordered=true))

  let r_a80 = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT s_id, code FROM adv_strings ORDER BY code DESC, s_id ASC LIMIT 4",
    ordered=true,
  )
  assert_eq(r_a80.rows.length(), 4)
  assert_eq(r10_ob_as_int(r_a80.rows[0][0]), 8)
  assert_true(r_a80.rows[0][1] is Null)
  assert_eq(r10_ob_as_int(r_a80.rows[1][0]), 9)
  assert_true(r_a80.rows[1][1] is Null)
  assert_eq(r10_ob_as_int(r_a80.rows[2][0]), 10)
  assert_true(r_a80.rows[2][1] is Null)
  assert_eq(r10_ob_as_int(r_a80.rows[3][0]), 5)
  assert_eq(r10_ob_as_str(r_a80.rows[3][1]), "a")

  let r_a80_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT s_id, code FROM adv_strings ORDER BY 2 DESC, 1 ASC LIMIT 4",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_a80, r_a80_ord, ordered=true))

  let r_a96 = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT grp, COUNT(*) AS cnt FROM adv_nums GROUP BY grp HAVING COUNT(*) >= 2 ORDER BY grp ASC LIMIT 2 OFFSET 1",
    ordered=true,
  )
  assert_eq(r_a96.rows.length(), 2)
  assert_eq(r10_ob_as_int(r_a96.rows[0][0]), -1)
  assert_eq(r10_ob_as_int(r_a96.rows[0][1]), 2)
  assert_eq(r10_ob_as_int(r_a96.rows[1][0]), 3)
  assert_eq(r10_ob_as_int(r_a96.rows[1][1]), 2)

  let r_a96_alias = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT grp AS g, COUNT(*) AS cnt FROM adv_nums GROUP BY g HAVING COUNT(*) >= 2 ORDER BY g ASC LIMIT 2 OFFSET 1",
    ordered=true,
  )
  assert_eq(r_a96_alias.rows.length(), 2)
  assert_eq(r10_ob_as_int(r_a96_alias.rows[0][0]), -1)
  assert_eq(r10_ob_as_int(r_a96_alias.rows[1][0]), 3)

  let r_a96_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT grp, COUNT(*) AS cnt FROM adv_nums GROUP BY 1 HAVING COUNT(*) >= 2 ORDER BY 1 ASC LIMIT 2 OFFSET 1",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_a96, r_a96_ord, ordered=true))

  let r_a96_mixed = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT grp, COUNT(*) AS cnt FROM adv_nums GROUP BY grp HAVING COUNT(*) >= 2 ORDER BY 2 DESC, 1 ASC LIMIT 2 OFFSET 1",
    ordered=true,
  )
  assert_eq(r_a96_mixed.rows.length(), 2)
  assert_true(r_a96_mixed.rows[0][0] is Null)
  assert_eq(r10_ob_as_int(r_a96_mixed.rows[0][1]), 3)
  assert_eq(r10_ob_as_int(r_a96_mixed.rows[1][0]), -1)
  assert_eq(r10_ob_as_int(r_a96_mixed.rows[1][1]), 2)
}

///|
test "Round 10: SELECT * expansion across JOIN/USING/NATURAL and duplicate column names (O0..O8)" {
  let (db0, db7) = r10_ob_setup()

  let r_on = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM j1 JOIN j2 ON j1.k = j2.k ORDER BY j1.k ASC, j2.y ASC",
    ordered=true,
  )
  assert_eq(r_on.columns.length(), 4)
  assert_eq(r_on.columns[0], "k")
  assert_eq(r_on.columns[1], "x")
  assert_eq(r_on.columns[2], "k")
  assert_eq(r_on.columns[3], "y")
  assert_eq(r_on.rows.length(), 2)
  assert_eq(r10_ob_as_int(r_on.rows[0][0]), 2)
  assert_eq(r10_ob_as_int(r_on.rows[0][3]), 200)

  let r_using = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM j1 JOIN j2 USING (k) ORDER BY k ASC",
    ordered=true,
  )
  assert_eq(r_using.columns.length(), 3)
  assert_eq(r_using.columns[0], "k")
  assert_eq(r_using.columns[1], "x")
  assert_eq(r_using.columns[2], "y")
  assert_eq(r_using.rows.length(), 2)
  assert_eq(r10_ob_as_int(r_using.rows[0][0]), 2)
  assert_eq(r10_ob_as_int(r_using.rows[1][0]), 3)

  let r_left = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM j1 LEFT JOIN j2 USING (k) ORDER BY k ASC, x ASC",
    ordered=true,
  )
  assert_eq(r_left.rows.length(), 4)
  assert_eq(r10_ob_as_int(r_left.rows[0][0]), 1)
  assert_true(r_left.rows[0][2] is Null)
  assert_true(r_left.rows[3][0] is Null)
  assert_eq(r10_ob_as_int(r_left.rows[3][1]), 40)

  let r_right = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM j1 RIGHT JOIN j2 USING (k) ORDER BY k ASC, y ASC",
    ordered=true,
  )
  assert_eq(r_right.rows.length(), 4)
  assert_eq(r10_ob_as_int(r_right.rows[0][0]), 2)
  assert_eq(r10_ob_as_int(r_right.rows[2][0]), 4)
  assert_true(r_right.rows[2][1] is Null)
  assert_true(r_right.rows[3][0] is Null)
  assert_eq(r10_ob_as_int(r_right.rows[3][2]), 500)

  let r_full = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM j1 FULL JOIN j2 USING (k) ORDER BY k ASC, x ASC, y ASC",
    ordered=true,
  )
  assert_eq(r_full.rows.length(), 6)
  assert_eq(r10_ob_as_int(r_full.rows[0][0]), 1)
  assert_eq(r10_ob_as_int(r_full.rows[3][0]), 4)
  assert_true(r_full.rows[4][0] is Null)
  assert_eq(r10_ob_as_int(r_full.rows[4][1]), 40)
  assert_true(r_full.rows[5][0] is Null)
  assert_true(r_full.rows[5][1] is Null)

  let r_nat = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM j1 NATURAL JOIN j2 ORDER BY k ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_using, r_nat, ordered=true))

  let r_nat_left = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM j1 NATURAL LEFT JOIN j2 ORDER BY k ASC, x ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_left, r_nat_left, ordered=true))

  let r_nat_right = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM j1 NATURAL RIGHT JOIN j2 ORDER BY k ASC, y ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_right, r_nat_right, ordered=true))

  let r_nat_full = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM j1 NATURAL FULL JOIN j2 ORDER BY k ASC, x ASC, y ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_full, r_nat_full, ordered=true))

  let r_both = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT j1.*, j2.* FROM j1 JOIN j2 USING (k) ORDER BY k ASC, j1.x ASC, j2.y ASC",
    ordered=true,
  )
  assert_eq(r_both.columns.length(), 4)
  assert_eq(r_both.columns[0], "k")
  assert_eq(r_both.columns[1], "x")
  assert_eq(r_both.columns[2], "k")
  assert_eq(r_both.columns[3], "y")
  assert_eq(r_both.rows.length(), 2)

  let r_j1_star = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT j1.* FROM j1 FULL JOIN j2 USING (k) ORDER BY k ASC, x ASC",
    ordered=true,
  )
  assert_eq(r_j1_star.columns.length(), 2)
  assert_eq(r_j1_star.columns[0], "k")
  assert_eq(r_j1_star.columns[1], "x")
  assert_eq(r_j1_star.rows.length(), 6)
  assert_eq(r10_ob_as_int(r_j1_star.rows[3][0]), 4)
  assert_true(r_j1_star.rows[4][0] is Null)
  assert_eq(r10_ob_as_int(r_j1_star.rows[4][1]), 40)

  let r_j2_star = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT j2.* FROM j1 FULL JOIN j2 USING (k) ORDER BY k ASC, y ASC",
    ordered=true,
  )
  assert_eq(r_j2_star.columns.length(), 2)
  assert_eq(r_j2_star.columns[0], "k")
  assert_eq(r_j2_star.columns[1], "y")
  assert_eq(r_j2_star.rows.length(), 6)
  assert_true(r_j2_star.rows[0][0] is Null)
  assert_true(r_j2_star.rows[0][1] is Null)
  assert_eq(r10_ob_as_int(r_j2_star.rows[1][0]), 2)
  assert_eq(r10_ob_as_int(r_j2_star.rows[2][0]), 3)
  assert_eq(r10_ob_as_int(r_j2_star.rows[3][0]), 4)
  assert_true(r_j2_star.rows[4][0] is Null)
  assert_eq(r10_ob_as_int(r_j2_star.rows[4][1]), 500)
  assert_true(r_j2_star.rows[5][0] is Null)
  assert_true(r_j2_star.rows[5][1] is Null)

  let r_dup_on = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM da JOIN db ON da.id = db.id ORDER BY da.id ASC",
    ordered=true,
  )
  assert_eq(r_dup_on.columns.length(), 6)
  assert_eq(r_dup_on.columns[0], "id")
  assert_eq(r_dup_on.columns[1], "d_id")
  assert_eq(r_dup_on.columns[2], "v")
  assert_eq(r_dup_on.columns[3], "id")
  assert_eq(r_dup_on.columns[4], "d_id")
  assert_eq(r_dup_on.columns[5], "w")
  assert_eq(r_dup_on.rows.length(), 1)
  assert_eq(r10_ob_as_int(r_dup_on.rows[0][0]), 1)
  assert_eq(r10_ob_as_int(r_dup_on.rows[0][3]), 1)

  let r_dup_using = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM da JOIN db USING (d_id) ORDER BY d_id ASC, da.id ASC, db.id ASC",
    ordered=true,
  )
  assert_eq(r_dup_using.columns.length(), 5)
  assert_eq(r_dup_using.columns[0], "id")
  assert_eq(r_dup_using.columns[1], "d_id")
  assert_eq(r_dup_using.columns[2], "v")
  assert_eq(r_dup_using.columns[3], "id")
  assert_eq(r_dup_using.columns[4], "w")
  assert_eq(r_dup_using.rows.length(), 1)

  let r_dup_left = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM da LEFT JOIN db USING (d_id) ORDER BY d_id ASC, da.id ASC",
    ordered=true,
  )
  assert_eq(r_dup_left.rows.length(), 2)
  assert_eq(r10_ob_as_int(r_dup_left.rows[1][0]), 2)
  assert_true(r_dup_left.rows[1][3] is Null)

  let r_dup_right = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM da RIGHT JOIN db USING (d_id) ORDER BY d_id ASC, db.id ASC",
    ordered=true,
  )
  assert_eq(r_dup_right.rows.length(), 2)
  assert_true(r_dup_right.rows[1][0] is Null)
  assert_eq(r10_ob_as_int(r_dup_right.rows[1][3]), 3)

  let r_dup_full = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM da FULL JOIN db USING (d_id) ORDER BY d_id ASC, da.id ASC, db.id ASC",
    ordered=true,
  )
  assert_eq(r_dup_full.rows.length(), 3)
  assert_eq(r10_ob_as_int(r_dup_full.rows[0][1]), 10)
  assert_eq(r10_ob_as_int(r_dup_full.rows[1][1]), 20)
  assert_eq(r10_ob_as_int(r_dup_full.rows[2][1]), 30)
  assert_true(r_dup_full.rows[2][0] is Null)

  let r_dup_nat = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM da NATURAL JOIN db ORDER BY id ASC, d_id ASC",
    ordered=true,
  )
  assert_eq(r_dup_nat.columns.length(), 4)
  assert_eq(r_dup_nat.columns[0], "id")
  assert_eq(r_dup_nat.columns[1], "d_id")
  assert_eq(r_dup_nat.columns[2], "v")
  assert_eq(r_dup_nat.columns[3], "w")
  assert_eq(r_dup_nat.rows.length(), 1)
  assert_eq(r10_ob_as_int(r_dup_nat.rows[0][0]), 1)
  assert_eq(r10_ob_as_int(r_dup_nat.rows[0][1]), 10)

  let r_dup_nat_left = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM da NATURAL LEFT JOIN db ORDER BY id ASC, d_id ASC",
    ordered=true,
  )
  assert_eq(r_dup_nat_left.rows.length(), 2)
  assert_eq(r10_ob_as_int(r_dup_nat_left.rows[1][0]), 2)
  assert_true(r_dup_nat_left.rows[1][3] is Null)

  let r_dup_nat_right = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM da NATURAL RIGHT JOIN db ORDER BY id ASC, d_id ASC",
    ordered=true,
  )
  assert_eq(r_dup_nat_right.rows.length(), 2)
  assert_eq(r10_ob_as_int(r_dup_nat_right.rows[1][0]), 3)
  assert_true(r_dup_nat_right.rows[1][2] is Null)

  let r_dup_nat_full = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM da NATURAL FULL JOIN db ORDER BY id ASC, d_id ASC",
    ordered=true,
  )
  assert_eq(r_dup_nat_full.rows.length(), 3)
  assert_eq(r10_ob_as_int(r_dup_nat_full.rows[0][0]), 1)
  assert_eq(r10_ob_as_int(r_dup_nat_full.rows[1][0]), 2)
  assert_eq(r10_ob_as_int(r_dup_nat_full.rows[2][0]), 3)

  let r_full_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM da FULL JOIN db USING (d_id) ORDER BY 1 DESC, 2 ASC, 3 ASC, 4 ASC, 5 ASC",
    ordered=true,
  )
  assert_eq(r_full_ord.rows.length(), 3)
  assert_true(r_full_ord.rows[0][0] is Null)
  assert_eq(r10_ob_as_int(r_full_ord.rows[0][1]), 30)
  assert_eq(r10_ob_as_int(r_full_ord.rows[1][0]), 2)
  assert_eq(r10_ob_as_int(r_full_ord.rows[2][0]), 1)

  let r_nat_full_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM da NATURAL FULL JOIN db ORDER BY 1 DESC, 2 ASC, 3 ASC, 4 ASC",
    ordered=true,
  )
  assert_eq(r_nat_full_ord.rows.length(), 3)
  assert_eq(r10_ob_as_int(r_nat_full_ord.rows[0][0]), 3)
  assert_eq(r10_ob_as_int(r_nat_full_ord.rows[1][0]), 2)
  assert_eq(r10_ob_as_int(r_nat_full_ord.rows[2][0]), 1)

  let r_full_did_desc = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM da FULL JOIN db USING (d_id) ORDER BY d_id DESC, da.id ASC, db.id ASC",
    ordered=true,
  )
  assert_true(r_full_did_desc.rows[0][0] is Null)
  assert_eq(r10_ob_as_int(r_full_did_desc.rows[0][1]), 30)
  assert_eq(r10_ob_as_int(r_full_did_desc.rows[2][1]), 10)

  let r_nat_did_desc = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM da NATURAL FULL JOIN db ORDER BY d_id DESC, id ASC, v ASC, w ASC",
    ordered=true,
  )
  assert_eq(r10_ob_as_int(r_nat_did_desc.rows[0][0]), 3)
  assert_eq(r10_ob_as_int(r_nat_did_desc.rows[2][0]), 1)

  let r_full_qual = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM da FULL JOIN db USING (d_id) ORDER BY da.d_id DESC, db.d_id ASC, da.id ASC",
    ordered=true,
  )
  assert_true(r_full_qual.rows[0][0] is Null)
  assert_eq(r10_ob_as_int(r_full_qual.rows[0][1]), 30)
  assert_eq(r10_ob_as_int(r_full_qual.rows[2][1]), 10)

  let r_full_ord2 = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM da FULL JOIN db USING (d_id) ORDER BY 2 DESC, 4 ASC",
    ordered=true,
  )
  assert_true(r_full_ord2.rows[0][0] is Null)
  assert_eq(r10_ob_as_int(r_full_ord2.rows[0][1]), 30)
  assert_eq(r10_ob_as_int(r_full_ord2.rows[2][1]), 10)

  let r_derived_dup = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM (SELECT * FROM da JOIN db ON da.id = db.id) t",
    ordered=false,
  )
  assert_eq(r_derived_dup.columns.length(), 6)
  assert_eq(r_derived_dup.columns[0], "id")
  assert_eq(r_derived_dup.columns[3], "id")
  assert_eq(r_derived_dup.columns[4], "d_id")
  assert_eq(r_derived_dup.rows.length(), 1)

  let r_derived_full = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM (SELECT * FROM da FULL JOIN db USING (d_id)) t ORDER BY 1 DESC, 2 ASC, 3 ASC, 4 ASC, 5 ASC",
    ordered=true,
  )
  assert_eq(r_derived_full.columns.length(), 5)
  assert_true(r_derived_full.rows[0][0] is Null)
  assert_eq(r10_ob_as_int(r_derived_full.rows[0][1]), 30)

  let r_derived_nat = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM (SELECT * FROM j1 NATURAL FULL JOIN j2) t ORDER BY 1 DESC, 2 ASC, 3 ASC",
    ordered=true,
  )
  assert_eq(r_derived_nat.columns.length(), 3)
  assert_eq(r_derived_nat.rows.length(), 6)
  assert_true(r_derived_nat.rows[0][0] is Null)
  assert_eq(r10_ob_as_int(r_derived_nat.rows[0][1]), 40)
  assert_true(r_derived_nat.rows[1][0] is Null)
  assert_true(r_derived_nat.rows[1][1] is Null)

  let r_dup_nat_derived = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM (SELECT 1 AS x, 2 AS x) a NATURAL FULL JOIN (SELECT 1 AS x) b",
    ordered=false,
  )
  assert_eq(r_dup_nat_derived.columns.length(), 2)
  assert_eq(r_dup_nat_derived.columns[0], "x")
  assert_eq(r_dup_nat_derived.columns[1], "x")
  assert_eq(r_dup_nat_derived.rows.length(), 1)
  assert_eq(r10_ob_as_int(r_dup_nat_derived.rows[0][0]), 1)
  assert_eq(r10_ob_as_int(r_dup_nat_derived.rows[0][1]), 2)

  let r_dup_using_derived = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM (SELECT 1 AS x, 2 AS x) a FULL JOIN (SELECT 1 AS x) b USING (x)",
    ordered=false,
  )
  assert_eq(r_dup_using_derived.columns.length(), 2)
  assert_eq(r_dup_using_derived.rows.length(), 1)
  assert_eq(r10_ob_as_int(r_dup_using_derived.rows[0][0]), 1)
  assert_eq(r10_ob_as_int(r_dup_using_derived.rows[0][1]), 2)

  let r_cross = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM j1 CROSS JOIN j2 ORDER BY j1.k ASC, j2.k ASC, j1.x ASC",
    ordered=true,
  )
  assert_eq(r_cross.columns.length(), 4)
  assert_eq(r_cross.rows.length(), 16)
  assert_eq(r10_ob_as_int(r_cross.rows[0][0]), 1)
  assert_eq(r10_ob_as_int(r_cross.rows[0][2]), 2)
  assert_true(r_cross.rows[15][0] is Null)
  assert_true(r_cross.rows[15][2] is Null)

  let r_comma = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM j1, j2 ORDER BY j1.k ASC, j2.k ASC, j1.x ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_cross, r_comma, ordered=true))

  let r_nat_cross = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM j1 NATURAL CROSS JOIN j2 ORDER BY k ASC",
    ordered=true,
  )
  assert_eq(r_nat_cross.columns.length(), 3)
  assert_eq(r_nat_cross.rows.length(), 2)
  assert_eq(r10_ob_as_int(r_nat_cross.rows[0][0]), 2)

  let r_big_join = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM big JOIN small ON big.a = small.k ORDER BY 1 DESC, 2 ASC, 6 ASC LIMIT 20 OFFSET 10",
    ordered=true,
  )
  assert_eq(r_big_join.rows.length(), 20)
  assert_eq(r10_ob_as_int(r_big_join.rows[0][0]), 119)
  assert_eq(r10_ob_as_int(r_big_join.rows[19][0]), 98)

  let r_big_dup = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM big JOIN dup ON big.a = dup.k ORDER BY 1 DESC, 2 ASC, 6 ASC LIMIT 20 OFFSET 10",
    ordered=true,
  )
  assert_eq(r_big_dup.rows.length(), 20)
  assert_eq(r10_ob_as_int(r_big_dup.rows[0][0]), 120)
  assert_eq(r10_ob_as_str(r_big_dup.rows[0][5]), "d1b")
  assert_eq(r10_ob_as_int(r_big_dup.rows[19][0]), 98)
  assert_eq(r10_ob_as_str(r_big_dup.rows[19][5]), "d0")
}

///|
test "Round 10: GROUP BY with SELECT-list aliases, ordinals and expressions (O0..O8)" {
  let (db0, db7) = r10_ob_setup()

  let r_g = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT grp AS g, COUNT(*) AS c FROM t1 GROUP BY g ORDER BY c DESC, g ASC",
    ordered=true,
  )
  assert_eq(r_g.columns[0], "g")
  assert_eq(r_g.columns[1], "c")
  assert_eq(r_g.rows.length(), 4)
  assert_eq(r10_ob_as_str(r_g.rows[0][0]), "x")
  assert_eq(r10_ob_as_int(r_g.rows[0][1]), 2)
  assert_eq(r10_ob_as_str(r_g.rows[1][0]), "y")
  assert_eq(r10_ob_as_str(r_g.rows[2][0]), "z")
  assert_true(r_g.rows[3][0] is Null)

  let r_g_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT grp AS g, COUNT(*) AS c FROM t1 GROUP BY 1 ORDER BY c DESC, g ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_g, r_g_ord, ordered=true))

  let r_g_ord2 = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT grp AS g, COUNT(*) AS c FROM t1 GROUP BY g ORDER BY 2 DESC, 1 ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_g, r_g_ord2, ordered=true))

  let r_g_ord3 = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT grp AS g, COUNT(*) AS c FROM t1 GROUP BY 1 ORDER BY 2 DESC, 1 ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_g, r_g_ord3, ordered=true))

  let r_g_having = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT grp AS g, COUNT(*) AS c FROM t1 GROUP BY g HAVING g IS NOT NULL ORDER BY g DESC",
    ordered=true,
  )
  assert_eq(r_g_having.rows.length(), 3)
  assert_eq(r10_ob_as_str(r_g_having.rows[0][0]), "z")
  assert_eq(r10_ob_as_str(r_g_having.rows[1][0]), "y")
  assert_eq(r10_ob_as_str(r_g_having.rows[2][0]), "x")

  let r_g_having_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT grp AS g, COUNT(*) AS c FROM t1 GROUP BY 1 HAVING g IS NOT NULL ORDER BY 1 DESC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_g_having, r_g_having_ord, ordered=true))

  let r_g_having_c = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT grp AS g, COUNT(*) AS c FROM t1 GROUP BY g HAVING c > 1 ORDER BY c DESC, g ASC",
    ordered=true,
  )
  assert_eq(r_g_having_c.rows.length(), 2)
  assert_eq(r10_ob_as_str(r_g_having_c.rows[0][0]), "x")
  assert_eq(r10_ob_as_str(r_g_having_c.rows[1][0]), "y")

  let r_g_having_c_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT grp AS g, COUNT(*) AS c FROM t1 GROUP BY 1 HAVING c > 1 ORDER BY c DESC, g ASC",
    ordered=true,
  )
  assert_true(
    @types.results_equiv(r_g_having_c, r_g_having_c_ord, ordered=true),
  )

  let r_a = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a AS x, COUNT(*) AS c FROM t1 GROUP BY x ORDER BY x DESC",
    ordered=true,
  )
  assert_eq(r_a.rows.length(), 3)
  assert_true(r_a.rows[0][0] is Null)
  assert_eq(r10_ob_as_int(r_a.rows[0][1]), 1)
  assert_eq(r10_ob_as_int(r_a.rows[1][0]), 2)
  assert_eq(r10_ob_as_int(r_a.rows[1][1]), 3)
  assert_eq(r10_ob_as_int(r_a.rows[2][0]), 1)
  assert_eq(r10_ob_as_int(r_a.rows[2][1]), 2)

  let r_a_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a AS x, COUNT(*) AS c FROM t1 GROUP BY 1 ORDER BY 1 DESC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_a, r_a_ord, ordered=true))

  let r_a_c = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a AS x, COUNT(*) AS c FROM t1 GROUP BY x ORDER BY c DESC, x ASC",
    ordered=true,
  )
  assert_eq(r10_ob_as_int(r_a_c.rows[0][0]), 2)
  assert_eq(r10_ob_as_int(r_a_c.rows[0][1]), 3)
  assert_eq(r10_ob_as_int(r_a_c.rows[1][0]), 1)
  assert_eq(r10_ob_as_int(r_a_c.rows[1][1]), 2)
  assert_true(r_a_c.rows[2][0] is Null)
  assert_eq(r10_ob_as_int(r_a_c.rows[2][1]), 1)

  let r_a_c_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a AS x, COUNT(*) AS c FROM t1 GROUP BY 1 ORDER BY c DESC, x ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_a_c, r_a_c_ord, ordered=true))

  let r_s = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a + b AS s, COUNT(*) AS c FROM t1 GROUP BY s ORDER BY s DESC",
    ordered=true,
  )
  assert_eq(r_s.rows.length(), 4)
  assert_true(r_s.rows[0][0] is Null)
  assert_eq(r10_ob_as_int(r_s.rows[0][1]), 2)
  assert_eq(r10_ob_as_int(r_s.rows[1][0]), 7)
  assert_eq(r10_ob_as_int(r_s.rows[1][1]), 2)
  assert_eq(r10_ob_as_int(r_s.rows[2][0]), 6)
  assert_eq(r10_ob_as_int(r_s.rows[3][0]), 5)

  let r_s_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a + b AS s, COUNT(*) AS c FROM t1 GROUP BY 1 ORDER BY s DESC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_s, r_s_ord, ordered=true))

  let r_s_having = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a + b AS s, COUNT(*) AS c FROM t1 GROUP BY s HAVING s > 1 ORDER BY s DESC",
    ordered=true,
  )
  assert_eq(r_s_having.rows.length(), 3)
  assert_eq(r10_ob_as_int(r_s_having.rows[0][0]), 7)
  assert_eq(r10_ob_as_int(r_s_having.rows[1][0]), 6)
  assert_eq(r10_ob_as_int(r_s_having.rows[2][0]), 5)

  let r_s_having_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a + b AS s, COUNT(*) AS c FROM t1 GROUP BY 1 HAVING s > 1 ORDER BY s DESC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_s_having, r_s_having_ord, ordered=true))

  let r_s_c = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a + b AS s, COUNT(*) AS c FROM t1 GROUP BY s ORDER BY c DESC, s ASC",
    ordered=true,
  )
  assert_eq(r10_ob_as_int(r_s_c.rows[0][0]), 7)
  assert_eq(r10_ob_as_int(r_s_c.rows[0][1]), 2)
  assert_true(r_s_c.rows[1][0] is Null)
  assert_eq(r10_ob_as_int(r_s_c.rows[1][1]), 2)
  assert_eq(r10_ob_as_int(r_s_c.rows[2][0]), 5)
  assert_eq(r10_ob_as_int(r_s_c.rows[3][0]), 6)

  let r_s_c_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a + b AS s, COUNT(*) AS c FROM t1 GROUP BY 1 ORDER BY c DESC, s ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_s_c, r_s_c_ord, ordered=true))

  let r_s_expr = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a + b AS s, COUNT(*) AS c FROM t1 GROUP BY s ORDER BY s + 1 DESC, c ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_s, r_s_expr, ordered=true))

  let r_s_expr_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a + b AS s, COUNT(*) AS c FROM t1 GROUP BY 1 ORDER BY s + 1 DESC, c ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_s, r_s_expr_ord, ordered=true))

  let r_coal = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT COALESCE(grp, 'zzz') AS g, COUNT(*) AS c FROM t1 GROUP BY g ORDER BY g ASC",
    ordered=true,
  )
  assert_eq(r_coal.rows.length(), 4)
  assert_eq(r10_ob_as_str(r_coal.rows[0][0]), "x")
  assert_eq(r10_ob_as_str(r_coal.rows[1][0]), "y")
  assert_eq(r10_ob_as_str(r_coal.rows[2][0]), "z")
  assert_eq(r10_ob_as_str(r_coal.rows[3][0]), "zzz")

  let r_coal_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT COALESCE(grp, 'zzz') AS g, COUNT(*) AS c FROM t1 GROUP BY 1 ORDER BY 1 ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_coal, r_coal_ord, ordered=true))

  let r_case = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT CASE WHEN a > 1 THEN 'hi' ELSE 'lo' END AS c, COUNT(*) AS n FROM t1 GROUP BY c ORDER BY c ASC",
    ordered=true,
  )
  assert_eq(r_case.rows.length(), 2)
  assert_eq(r10_ob_as_str(r_case.rows[0][0]), "hi")
  assert_eq(r10_ob_as_int(r_case.rows[0][1]), 3)
  assert_eq(r10_ob_as_str(r_case.rows[1][0]), "lo")
  assert_eq(r10_ob_as_int(r_case.rows[1][1]), 3)

  let r_case_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT CASE WHEN a > 1 THEN 'hi' ELSE 'lo' END AS c, COUNT(*) AS n FROM t1 GROUP BY 1 ORDER BY 1 ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_case, r_case_ord, ordered=true))

  let r_isnull = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a IS NULL AS n, COUNT(*) AS c FROM t1 GROUP BY n ORDER BY n ASC",
    ordered=true,
  )
  assert_eq(r_isnull.rows.length(), 2)
  assert_true(@types.value_equiv(r_isnull.rows[0][0], Bool(false)))
  assert_eq(r10_ob_as_int(r_isnull.rows[0][1]), 5)
  assert_true(@types.value_equiv(r_isnull.rows[1][0], Bool(true)))
  assert_eq(r10_ob_as_int(r_isnull.rows[1][1]), 1)

  let r_isnull_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a IS NULL AS n, COUNT(*) AS c FROM t1 GROUP BY 1 ORDER BY 1 ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_isnull, r_isnull_ord, ordered=true))

  let r_in = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a IN (1, 2) AS f, COUNT(*) AS c FROM t1 GROUP BY f ORDER BY f ASC",
    ordered=true,
  )
  assert_eq(r_in.rows.length(), 2)
  assert_true(@types.value_equiv(r_in.rows[0][0], Bool(true)))
  assert_eq(r10_ob_as_int(r_in.rows[0][1]), 5)
  assert_true(r_in.rows[1][0] is Null)
  assert_eq(r10_ob_as_int(r_in.rows[1][1]), 1)

  let r_between = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a BETWEEN 1 AND 2 AS f, COUNT(*) AS c FROM t1 GROUP BY f ORDER BY f ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_in, r_between, ordered=true))

  let r_lit = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT 1 AS one, COUNT(*) AS c FROM t1 GROUP BY one",
    ordered=true,
  )
  assert_eq(r_lit.rows.length(), 1)
  assert_eq(r10_ob_as_int(r_lit.rows[0][0]), 1)
  assert_eq(r10_ob_as_int(r_lit.rows[0][1]), 6)

  let r_lit_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT 1 AS one, COUNT(*) AS c FROM t1 GROUP BY 1",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_lit, r_lit_ord, ordered=true))

  let r_nofrom = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT 1 GROUP BY 1",
    ordered=true,
  )
  assert_eq(r_nofrom.rows.length(), 1)
  assert_eq(r10_ob_as_int(r_nofrom.rows[0][0]), 1)

  let r_nofrom_alias = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT 1 AS x GROUP BY x",
    ordered=true,
  )
  assert_eq(r_nofrom_alias.columns[0], "x")
  assert_eq(r10_ob_as_int(r_nofrom_alias.rows[0][0]), 1)

  let r_nofrom_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT 1 AS x GROUP BY 1",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_nofrom_alias, r_nofrom_ord, ordered=true))

  let r_alias_expr = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a AS x, a + 1 AS y, COUNT(*) AS c FROM t1 GROUP BY x, x + 1 ORDER BY x ASC",
    ordered=true,
  )
  assert_eq(r_alias_expr.rows.length(), 3)
  assert_eq(r10_ob_as_int(r_alias_expr.rows[0][0]), 1)
  assert_eq(r10_ob_as_int(r_alias_expr.rows[0][1]), 2)
  assert_eq(r10_ob_as_int(r_alias_expr.rows[0][2]), 2)
  assert_eq(r10_ob_as_int(r_alias_expr.rows[1][0]), 2)
  assert_eq(r10_ob_as_int(r_alias_expr.rows[1][1]), 3)
  assert_eq(r10_ob_as_int(r_alias_expr.rows[1][2]), 3)
  assert_true(r_alias_expr.rows[2][0] is Null)
  assert_true(r_alias_expr.rows[2][1] is Null)
  assert_eq(r10_ob_as_int(r_alias_expr.rows[2][2]), 1)

  let r_alias_expr2 = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a + b AS s, a + b + 1 AS t, COUNT(*) AS c FROM t1 GROUP BY s, s + 1 ORDER BY s ASC",
    ordered=true,
  )
  assert_eq(r_alias_expr2.rows.length(), 4)
  assert_eq(r10_ob_as_int(r_alias_expr2.rows[0][0]), 5)
  assert_eq(r10_ob_as_int(r_alias_expr2.rows[0][1]), 6)
  assert_eq(r10_ob_as_int(r_alias_expr2.rows[0][2]), 1)
  assert_eq(r10_ob_as_int(r_alias_expr2.rows[1][0]), 6)
  assert_eq(r10_ob_as_int(r_alias_expr2.rows[1][1]), 7)
  assert_eq(r10_ob_as_int(r_alias_expr2.rows[2][0]), 7)
  assert_eq(r10_ob_as_int(r_alias_expr2.rows[2][1]), 8)
  assert_eq(r10_ob_as_int(r_alias_expr2.rows[2][2]), 2)
  assert_true(r_alias_expr2.rows[3][0] is Null)
  assert_true(r_alias_expr2.rows[3][1] is Null)
  assert_eq(r10_ob_as_int(r_alias_expr2.rows[3][2]), 2)

  let r_dup_alias = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a AS x, b AS x, COUNT(*) AS c FROM t1 GROUP BY x, b ORDER BY 1 ASC, 2 ASC",
    ordered=true,
  )
  assert_eq(r_dup_alias.rows.length(), 5)
  assert_eq(r10_ob_as_int(r_dup_alias.rows[0][0]), 1)
  assert_eq(r10_ob_as_int(r_dup_alias.rows[0][1]), 5)
  assert_eq(r10_ob_as_int(r_dup_alias.rows[0][2]), 1)
  assert_eq(r10_ob_as_int(r_dup_alias.rows[1][0]), 1)
  assert_true(r_dup_alias.rows[1][1] is Null)
  assert_eq(r10_ob_as_int(r_dup_alias.rows[2][0]), 2)
  assert_eq(r10_ob_as_int(r_dup_alias.rows[2][1]), 3)
  assert_eq(r10_ob_as_int(r_dup_alias.rows[3][0]), 2)
  assert_eq(r10_ob_as_int(r_dup_alias.rows[3][1]), 5)
  assert_eq(r10_ob_as_int(r_dup_alias.rows[3][2]), 2)
  assert_true(r_dup_alias.rows[4][0] is Null)
  assert_eq(r10_ob_as_int(r_dup_alias.rows[4][1]), 1)

  let r_dup_alias_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a AS x, b AS x, COUNT(*) AS c FROM t1 GROUP BY 1, 2 ORDER BY 1 ASC, 2 ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_dup_alias, r_dup_alias_ord, ordered=true))

  let r_using_g = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT k AS kk, COUNT(*) AS c FROM j1 JOIN j2 USING (k) GROUP BY kk ORDER BY kk DESC",
    ordered=true,
  )
  assert_eq(r_using_g.rows.length(), 2)
  assert_eq(r10_ob_as_int(r_using_g.rows[0][0]), 3)
  assert_eq(r10_ob_as_int(r_using_g.rows[1][0]), 2)

  let r_using_g_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT k AS kk, COUNT(*) AS c FROM j1 JOIN j2 USING (k) GROUP BY 1 ORDER BY 1 DESC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_using_g, r_using_g_ord, ordered=true))

  let r_right_g = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT k AS kk, COUNT(*) AS c FROM j1 RIGHT JOIN j2 USING (k) GROUP BY kk ORDER BY kk DESC",
    ordered=true,
  )
  assert_eq(r_right_g.rows.length(), 4)
  assert_true(r_right_g.rows[0][0] is Null)
  assert_eq(r10_ob_as_int(r_right_g.rows[1][0]), 4)
  assert_eq(r10_ob_as_int(r_right_g.rows[3][0]), 2)

  let r_full_g = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT k AS kk, COUNT(*) AS c FROM j1 FULL JOIN j2 USING (k) GROUP BY kk ORDER BY kk DESC",
    ordered=true,
  )
  assert_eq(r_full_g.rows.length(), 5)
  assert_true(r_full_g.rows[0][0] is Null)
  assert_eq(r10_ob_as_int(r_full_g.rows[0][1]), 2)
  assert_eq(r10_ob_as_int(r_full_g.rows[1][0]), 4)
  assert_eq(r10_ob_as_int(r_full_g.rows[4][0]), 1)

  let r_nat_g = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT k AS kk, COUNT(*) AS c FROM j1 NATURAL JOIN j2 GROUP BY kk ORDER BY kk DESC",
    ordered=true,
  )
  assert_eq(r_nat_g.rows.length(), 2)
  assert_eq(r10_ob_as_int(r_nat_g.rows[0][0]), 3)

  let r_nat_full_g = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT k AS kk, COUNT(*) AS c FROM j1 NATURAL FULL JOIN j2 GROUP BY kk ORDER BY kk DESC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_full_g, r_nat_full_g, ordered=true))

  let r_full_g_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT k AS kk, COUNT(*) AS c FROM j1 FULL JOIN j2 USING (k) GROUP BY 1 ORDER BY 1 DESC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_full_g, r_full_g_ord, ordered=true))

  let r_nat_full_g_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT k AS kk, COUNT(*) AS c FROM j1 NATURAL FULL JOIN j2 GROUP BY 1 ORDER BY 1 DESC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_full_g, r_nat_full_g_ord, ordered=true))

  let r_full_g_having = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT k AS kk, COUNT(*) AS c FROM j1 FULL JOIN j2 USING (k) GROUP BY kk HAVING kk IS NOT NULL ORDER BY kk DESC",
    ordered=true,
  )
  assert_eq(r_full_g_having.rows.length(), 4)
  assert_eq(r10_ob_as_int(r_full_g_having.rows[0][0]), 4)
  assert_eq(r10_ob_as_int(r_full_g_having.rows[3][0]), 1)

  let r_dist_g = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT DISTINCT grp AS g, COUNT(*) AS c FROM t1 GROUP BY g ORDER BY c DESC, g ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_g, r_dist_g, ordered=true))

  let r_dist_g_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT DISTINCT grp AS g, COUNT(*) AS c FROM t1 GROUP BY 1 ORDER BY c DESC, g ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_g, r_dist_g_ord, ordered=true))

  let r_lim_g = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT grp AS g, COUNT(*) AS c FROM t1 GROUP BY g ORDER BY c DESC, g ASC LIMIT 2 OFFSET 1",
    ordered=true,
  )
  assert_eq(r_lim_g.rows.length(), 2)
  assert_eq(r10_ob_as_str(r_lim_g.rows[0][0]), "y")
  assert_eq(r10_ob_as_str(r_lim_g.rows[1][0]), "z")

  let r_lim_g_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT grp AS g, COUNT(*) AS c FROM t1 GROUP BY 1 ORDER BY c DESC, g ASC LIMIT 2 OFFSET 1",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_lim_g, r_lim_g_ord, ordered=true))

  let r_win_g = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT grp AS g, RANK() OVER (ORDER BY COUNT(*) DESC) AS rk FROM t1 GROUP BY g ORDER BY rk ASC, g ASC",
    ordered=true,
  )
  assert_eq(r_win_g.rows.length(), 4)
  assert_eq(r10_ob_as_str(r_win_g.rows[0][0]), "x")
  assert_eq(r10_ob_as_int(r_win_g.rows[0][1]), 1)
  assert_eq(r10_ob_as_str(r_win_g.rows[1][0]), "y")
  assert_eq(r10_ob_as_int(r_win_g.rows[1][1]), 1)
  assert_eq(r10_ob_as_str(r_win_g.rows[2][0]), "z")
  assert_eq(r10_ob_as_int(r_win_g.rows[2][1]), 3)
  assert_true(r_win_g.rows[3][0] is Null)
  assert_eq(r10_ob_as_int(r_win_g.rows[3][1]), 3)

  let r_win_g_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT grp AS g, RANK() OVER (ORDER BY COUNT(*) DESC) AS rk FROM t1 GROUP BY 1 ORDER BY rk ASC, g ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_win_g, r_win_g_ord, ordered=true))

  let r_win_g_ord2 = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT grp AS g, RANK() OVER (ORDER BY COUNT(*) DESC) AS rk FROM t1 GROUP BY g ORDER BY 2 ASC, 1 ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_win_g, r_win_g_ord2, ordered=true))

  let r_win_g_ord3 = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT grp AS g, RANK() OVER (ORDER BY COUNT(*) DESC) AS rk FROM t1 GROUP BY 1 ORDER BY 2 ASC, 1 ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_win_g, r_win_g_ord3, ordered=true))

  let r_cte_g = r10_ob_assert_equiv_all(
    db0,
    db7,
    "WITH c AS (SELECT grp AS g, COUNT(*) AS c FROM t1 GROUP BY g) SELECT * FROM c ORDER BY c DESC, g ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_g, r_cte_g, ordered=true))

  let r_cte_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "WITH c AS (SELECT grp, COUNT(*) AS c FROM t1 GROUP BY 1) SELECT * FROM c ORDER BY c DESC, grp ASC",
    ordered=true,
  )
  assert_eq(r_cte_ord.rows.length(), 4)
  assert_eq(r10_ob_as_str(r_cte_ord.rows[0][0]), "x")

  let r_cte_expr = r10_ob_assert_equiv_all(
    db0,
    db7,
    "WITH c AS (SELECT a + b AS s, COUNT(*) AS c FROM t1 GROUP BY s) SELECT * FROM c ORDER BY c DESC, s ASC",
    ordered=true,
  )
  assert_eq(r_cte_expr.rows.length(), 4)
  assert_eq(r10_ob_as_int(r_cte_expr.rows[0][0]), 7)

  let r_view_g = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM v_grp ORDER BY c DESC, g ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_g, r_view_g, ordered=true))

  let r_view_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM v_ord ORDER BY c DESC, grp ASC",
    ordered=true,
  )
  assert_eq(r_view_ord.rows.length(), 4)
  assert_eq(r10_ob_as_str(r_view_ord.rows[0][0]), "x")

  let r_view_expr = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM v_expr ORDER BY c DESC, s ASC",
    ordered=true,
  )
  assert_eq(r_view_expr.rows.length(), 4)
  assert_eq(r10_ob_as_int(r_view_expr.rows[0][0]), 7)

  let r_setop_g = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT grp AS g, COUNT(*) AS c FROM t1 GROUP BY g UNION ALL SELECT grp, COUNT(*) FROM t1 GROUP BY 1 ORDER BY g ASC, c DESC",
    ordered=true,
  )
  assert_eq(r_setop_g.rows.length(), 8)
  assert_eq(r10_ob_as_str(r_setop_g.rows[0][0]), "x")
  assert_eq(r10_ob_as_int(r_setop_g.rows[0][1]), 2)

  let r_setop_expr = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a + b AS s, COUNT(*) AS c FROM t1 GROUP BY s UNION ALL SELECT a + b, COUNT(*) FROM t1 GROUP BY 1 ORDER BY s ASC, c DESC",
    ordered=true,
  )
  assert_eq(r_setop_expr.rows.length(), 8)
  assert_eq(r10_ob_as_int(r_setop_expr.rows[0][0]), 5)

  let r_big_g = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT grp AS g, COUNT(*) AS c FROM big GROUP BY g ORDER BY c DESC, g ASC",
    ordered=true,
  )
  assert_eq(r_big_g.rows.length(), 11)

  let r_big_g_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT grp AS g, COUNT(*) AS c FROM big GROUP BY 1 ORDER BY c DESC, g ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_big_g, r_big_g_ord, ordered=true))

  let r_big_m = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT id % 100 AS m, COUNT(*) AS c FROM big GROUP BY m ORDER BY c DESC, m ASC LIMIT 10 OFFSET 5",
    ordered=true,
  )
  assert_eq(r_big_m.rows.length(), 10)
  assert_eq(r10_ob_as_int(r_big_m.rows[0][0]), 6)

  let r_big_m_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT id % 100 AS m, COUNT(*) AS c FROM big GROUP BY 1 ORDER BY c DESC, m ASC LIMIT 10 OFFSET 5",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_big_m, r_big_m_ord, ordered=true))

  let r_big_ab = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a, b, COUNT(*) AS c FROM big GROUP BY a, b ORDER BY c DESC, a ASC, b DESC",
    ordered=true,
  )
  assert_eq(r_big_ab.rows.length(), 47)

  let r_big_ab_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a, b, COUNT(*) AS c FROM big GROUP BY 1, 2 ORDER BY c DESC, a ASC, b DESC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_big_ab, r_big_ab_ord, ordered=true))

  // INSERT ... SELECT with GROUP BY alias/ordinal.
  let ins_alias = "INSERT INTO dst SELECT grp AS g, COUNT(*) FROM t1 GROUP BY g"
  let ins_ord = "INSERT INTO dst SELECT grp, COUNT(*) FROM t1 GROUP BY 1"
  let _ = db0.exec_script(ins_alias)
  let _ = db7.exec_script(ins_alias)
  let _ = db0.exec_script(ins_ord)
  let _ = db7.exec_script(ins_ord)
  let r_dst0 = db0.query("SELECT * FROM dst ORDER BY g ASC, c ASC")
  let r_dst7 = db7.query("SELECT * FROM dst ORDER BY g ASC, c ASC")
  assert_true(@types.results_equiv(r_dst0, r_dst7, ordered=true))
  assert_eq(r_dst7.rows.length(), 8)
  assert_eq(r10_ob_as_str(r_dst7.rows[0][0]), "x")
  assert_eq(r10_ob_as_int(r_dst7.rows[0][1]), 2)
}

///|
test "Round 10: GROUP BY with SELECT * rejection and invalid GROUP BY terms" {
  let (db0, db7) = r10_ob_setup()

  let star_errs : Array[String] = [
    "SELECT * FROM t1 GROUP BY grp", "SELECT * FROM t1 GROUP BY 1", "SELECT t1.* FROM t1 GROUP BY 1",
    "SELECT *, COUNT(*) FROM t1", "SELECT * FROM j1 JOIN j2 USING (k) GROUP BY k",
    "SELECT * FROM j1 NATURAL FULL JOIN j2 GROUP BY k", "SELECT * FROM v_star",
  ]
  for q in star_errs {
    let msg = r10_ob_err(() => {
      let _ = db7.query(q)
    })
    assert_eq(
      msg, "BindError: SELECT * is not allowed with GROUP BY / aggregates",
    )
  }

  let range_errs : Array[(String, String)] = [
    (
      "SELECT grp FROM t1 GROUP BY 2", "BindError: GROUP BY term out of range: 2",
    ),
    (
      "SELECT grp FROM t1 GROUP BY 0", "BindError: GROUP BY term out of range: 0",
    ),
    (
      "SELECT grp FROM t1 GROUP BY -1", "BindError: GROUP BY term out of range: -1",
    ),
    ("SELECT 1 GROUP BY 2", "BindError: GROUP BY term out of range: 2"),
    ("SELECT * FROM t1 GROUP BY 5", "BindError: GROUP BY term out of range: 5"),
    (
      "SELECT a, COUNT(*) FROM t1 GROUP BY 3", "BindError: GROUP BY term out of range: 3",
    ),
  ]
  for pair in range_errs {
    let msg = r10_ob_err(() => {
      let _ = db7.query(pair.0)
    })
    assert_eq(msg, pair.1)
  }

  let agg_errs : Array[String] = [
    "SELECT a, COUNT(*) AS c FROM t1 GROUP BY c", "SELECT COUNT(*) AS c FROM t1 GROUP BY c",
    "SELECT a, COUNT(*) FROM t1 GROUP BY 2", "SELECT 1 AS one, COUNT(*) AS c FROM t1 GROUP BY 2",
    "SELECT a, COUNT(*) FROM t1 GROUP BY 1 + SUM(b)",
  ]
  for q in agg_errs {
    let msg = r10_ob_err(() => {
      let _ = db7.query(q)
    })
    assert_eq(msg, "BindError: Aggregate functions are not allowed in GROUP BY")
  }

  let win_errs : Array[String] = [
    "SELECT a, ROW_NUMBER() OVER () AS rn FROM t1 GROUP BY rn", "SELECT a, SUM(b) OVER () AS s FROM t1 GROUP BY s",
    "SELECT a, ROW_NUMBER() OVER () AS rn FROM t1 GROUP BY 1 + rn",
  ]
  for q in win_errs {
    let msg = r10_ob_err(() => {
      let _ = db7.query(q)
    })
    assert_eq(
      msg, "BindError: Window functions are not allowed in WHERE, JOIN ON, GROUP BY, or HAVING",
    )
  }

  let unknown_msg = r10_ob_err(() => {
    let _ = db7.query("SELECT a AS x, COUNT(*) FROM t1 GROUP BY missing")
  })
  assert_eq(unknown_msg, "BindError: Unknown column: missing")

  let input_wins_b = r10_ob_err(() => {
    let _ = db7.query("SELECT a AS b, COUNT(*) FROM t1 GROUP BY b")
  })
  assert_true(input_wins_b.contains("must appear in GROUP BY"))

  let input_wins_k = r10_ob_err(() => {
    let _ = db7.query("SELECT x AS k, COUNT(*) FROM j1 GROUP BY k")
  })
  assert_true(input_wins_k.contains("must appear in GROUP BY"))

  let alias_expr_mismatch = r10_ob_err(() => {
    let _ = db7.query("SELECT a + b AS s, COUNT(*) FROM t1 GROUP BY s + 1")
  })
  assert_true(alias_expr_mismatch.contains("must appear in GROUP BY"))

  let alias_expr_mismatch2 = r10_ob_err(() => {
    let _ = db7.query("SELECT a AS x, COUNT(*) FROM t1 GROUP BY x + 1")
  })
  assert_true(alias_expr_mismatch2.contains("must appear in GROUP BY"))

  let _ = db0
}

///|
test "Round 10: EXPLAIN and EXPLAIN ANALYZE for mixed ORDER BY, SELECT * joins and GROUP BY aliases (O0..O8)" {
  let (db0, db7) = r10_ob_setup()
  let _ = db0
  let queries : Array[(String, Int32)] = [
    (
      "SELECT grp AS g, COUNT(*) AS c FROM t1 GROUP BY g ORDER BY c DESC, g ASC",
      4,
    ),
    (
      "SELECT grp AS g, COUNT(*) AS c FROM t1 GROUP BY 1 ORDER BY c DESC, g ASC",
      4,
    ),
    ("SELECT a + b AS s, COUNT(*) AS c FROM t1 GROUP BY s ORDER BY s DESC", 4),
    ("SELECT * FROM j1 FULL JOIN j2 USING (k) ORDER BY k DESC, x ASC", 6),
    ("SELECT * FROM j1 NATURAL FULL JOIN j2 ORDER BY k DESC, x ASC", 6),
    ("SELECT * FROM da JOIN db ON da.id = db.id ORDER BY 1 DESC, 2 ASC", 1),
    (
      "SELECT k AS kk, COUNT(*) AS c FROM j1 FULL JOIN j2 USING (k) GROUP BY kk ORDER BY c DESC, kk ASC",
      5,
    ),
  ]
  let levels : Array[@plan.OptLevel] = [
    @plan.OptLevel::O0_Baseline,
    O1_Rewrite,
    O2_Physical,
    O3_DPhypCBO,
    O4_Cascades,
    O5_Vectorized,
    O6_LateMat,
    O7_HolisticFusion,
    O8_CompiledPipeline,
  ]
  for pair in queries {
    let q = pair.0
    let expected_rows = pair.1
    for lv in levels {
      let plan = db7.explain(q, level=lv)
      assert_true(plan.contains("Optimization Level: " + lv.name()))
      assert_true(plan.contains("--- Logical Plan ---"))
      assert_true(plan.contains("--- Physical Plan ---"))
      let analyzed = db7.explain(q, level=lv, analyze=true)
      assert_true(analyzed.contains("--- Execution Stats ---"))
      assert_true(analyzed.contains("output_rows=" + expected_rows.to_string()))
      let r = db7.query_with_level(q, lv)
      assert_eq(r.rows.length(), expected_rows)
    }
  }
}

///|
test "Round 10: compound ORDER BY leftmost branch and SELECT * without FROM / CREATE TABLE duplicate columns regression (O0..O8)" {
  let (db0, db7) = r10_ob_setup()

  let r_union = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT id AS a FROM t2 UNION SELECT id AS b FROM t1 ORDER BY a ASC",
    ordered=true,
  )
  assert_eq(r_union.columns.length(), 1)
  assert_eq(r_union.columns[0], "a")
  assert_eq(r_union.rows.length(), 6)

  let r_union_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT id AS a FROM t2 UNION SELECT id AS b FROM t1 ORDER BY 1 DESC",
    ordered=true,
  )
  assert_eq(r_union_ord.rows.length(), 6)
  assert_eq(r10_ob_as_int(r_union_ord.rows[0][0]), 6)

  let r_union_multi = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a AS x, b AS y FROM t1 UNION ALL SELECT a, b FROM t1 ORDER BY x DESC, y ASC",
    ordered=true,
  )
  assert_eq(r_union_multi.rows.length(), 12)

  let r_union_multi_ord = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a AS x, b AS y FROM t1 UNION ALL SELECT a, b FROM t1 ORDER BY 1 DESC, 2 ASC",
    ordered=true,
  )
  assert_true(
    @types.results_equiv(r_union_multi, r_union_multi_ord, ordered=true),
  )

  let r_union_multi_mix = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT a AS x, b AS y FROM t1 UNION ALL SELECT a, b FROM t1 ORDER BY x DESC, 2 ASC",
    ordered=true,
  )
  assert_true(
    @types.results_equiv(r_union_multi, r_union_multi_mix, ordered=true),
  )

  let err_right = r10_ob_err(() => {
    let _ = db7.query(
      "SELECT id AS a FROM t2 UNION SELECT id AS b FROM t1 ORDER BY b ASC",
    )
  })
  assert_eq(
    err_right, "BindError: ORDER BY term does not match any column in the result set: b",
  )

  let err_ord = r10_ob_err(() => {
    let _ = db7.query(
      "SELECT id AS a FROM t2 UNION SELECT id AS b FROM t1 ORDER BY 2 ASC",
    )
  })
  assert_eq(err_ord, "BindError: ORDER BY term out of range: 2")

  let err_ord0 = r10_ob_err(() => {
    let _ = db7.query(
      "SELECT id AS a FROM t2 UNION SELECT id AS b FROM t1 ORDER BY 0 ASC",
    )
  })
  assert_eq(err_ord0, "BindError: ORDER BY term out of range: 0")

  let err_expr = r10_ob_err(() => {
    let _ = db7.query(
      "SELECT id AS a FROM t2 UNION SELECT id AS b FROM t1 ORDER BY a + 1 ASC",
    )
  })
  assert_eq(
    err_expr, "BindError: ORDER BY term does not match any column in the result set",
  )

  let err_star = r10_ob_err(() => {
    let _ = db7.query("SELECT *")
  })
  assert_eq(err_star, "BindError: SELECT * requires a FROM clause")

  let err_tstar = r10_ob_err(() => {
    let _ = db7.query("SELECT t.*")
  })
  assert_eq(err_tstar, "BindError: SELECT * requires a FROM clause")

  let err_star_agg = r10_ob_err(() => {
    let _ = db7.query("SELECT *, COUNT(*)")
  })
  assert_eq(err_star_agg, "BindError: SELECT * requires a FROM clause")

  let r_one = r10_ob_assert_equiv_all(db0, db7, "SELECT 1", ordered=true)
  assert_eq(r_one.rows.length(), 1)
  assert_eq(r10_ob_as_int(r_one.rows[0][0]), 1)

  let r_one_alias = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT 1 AS x",
    ordered=true,
  )
  assert_eq(r_one_alias.columns[0], "x")
  assert_eq(r10_ob_as_int(r_one_alias.rows[0][0]), 1)

  let r_derived = r10_ob_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM (SELECT 1 AS x)",
    ordered=true,
  )
  assert_eq(r_derived.columns[0], "x")
  assert_eq(r10_ob_as_int(r_derived.rows[0][0]), 1)

  let err_dup1 = r10_ob_err(() => {
    let _ = db7.exec_script("CREATE TABLE dup1 (a INT, A TEXT)")
  })
  assert_eq(err_dup1, "BindError: duplicate column name: a")

  let err_dup2 = r10_ob_err(() => {
    let _ = db7.exec_script("CREATE TABLE dup2 (a INT, a TEXT)")
  })
  assert_eq(err_dup2, "BindError: duplicate column name: a")

  let _ = db7.exec_script("CREATE TABLE ok (a INT, b INT)")

  let err_view_conflict = r10_ob_err(() => {
    let _ = db7.exec_script("CREATE TABLE v_grp (a INT)")
  })
  assert_eq(err_view_conflict, "BindError: View already exists: v_grp")

  let err_table_conflict = r10_ob_err(() => {
    let _ = db7.exec_script("CREATE TABLE ok (a INT)")
  })
  assert_eq(err_table_conflict, "BindError: Table already exists: ok")

  let err_view_star = r10_ob_err(() => {
    let _ = db7.query("SELECT * FROM v_star")
  })
  assert_eq(
    err_view_star, "BindError: SELECT * is not allowed with GROUP BY / aggregates",
  )

  let _ = db0
}
