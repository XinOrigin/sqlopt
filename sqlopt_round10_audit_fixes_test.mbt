///|
/// Round 10 (`R10-W2-06`): negative OFFSET / LIMIT, duplicate column names,
/// CREATE TABLE duplicate column rejection, and A168 special-character SQL
/// semantics. Every query is checked for bit-exact `O0 === ... === O8`
/// equivalence.

///|
fn r10_af_as_int(v : @types.Value) -> Int32 {
  match v {
    Int(i) => i
    _ => abort("Expected Int value")
  }
}

///|
fn r10_af_as_str(v : @types.Value) -> String {
  match v {
    Str(s) => s
    _ => abort("Expected Str value")
  }
}

///|
fn r10_af_err(f : () -> Unit raise @types.SqlOptError) -> String {
  try {
    f()
    ""
  } catch {
    e => e.message()
  }
}

///|
fn r10_af_assert_equiv_all(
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
    assert_eq(r.columns.length(), r0.columns.length())
    for i in 0..<r0.columns.length() {
      assert_eq(r.columns[i], r0.columns[i])
    }
  }
  r0
}

///|
fn r10_af_setup() -> (@sqlopt.Database, @sqlopt.Database) raise {
  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db7 = @sqlopt.Database::new(level=O7_HolisticFusion)
  let script = "CREATE TABLE adv_dept (d_id INT NOT NULL, d_name TEXT NOT NULL, budget FLOAT);" +
    "CREATE TABLE adv_emp (e_id INT NOT NULL, d_id INT, name TEXT NOT NULL, salary INT, bonus FLOAT, active BOOL, tier TEXT);" +
    "INSERT INTO adv_dept VALUES (1, 'ENG', 500.5), (2, 'SALES', 0.0), (3, 'GHOST', NULL), (4, 'IDLE', -25.0);" +
    "INSERT INTO adv_emp VALUES (101, 1, 'Alice', 120, 1.5, TRUE, 'SR'), (102, 1, 'Bob', 80, NULL, TRUE, 'JR'), (103, 1, 'Cara', NULL, 0.0, FALSE, NULL), (104, 2, 'Dan', 200, 2.5, TRUE, 'SR'), (105, 4, 'Eve', 90, NULL, FALSE, 'MID'), (106, NULL, 'Orphan', 150, 3.0, NULL, NULL);" +
    "CREATE TABLE t (a INT, b INT);" +
    "INSERT INTO t VALUES (1, 30), (2, 20), (3, 10);" +
    "CREATE TABLE adv_json (id INT NOT NULL, s TEXT);" +
    "INSERT INTO adv_json VALUES (1, 'a\"b'), (2, 'a\\b'), (3, 'line1\nline2'), (4, 'tab\there'), (5, 'cr\rhere'), (6, 'ctrl\u{1}char'), (7, '中文🚀');" +
    "ANALYZE;"
  let _ = db0.exec_script(script)
  let _ = db7.exec_script(script)
  (db0, db7)
}

///|
test "Round 10 audit fixes: negative OFFSET/LIMIT parser, SQLite semantics and O0..O8 equivalence" {
  let sel_neg_off = @sql.parse_select_sql(
    "SELECT a FROM t ORDER BY a LIMIT 2 OFFSET -1",
  )
  assert_eq(sel_neg_off.limit, Some(2))
  assert_eq(sel_neg_off.offset, Some(-1))

  let sel_neg_lim = @sql.parse_select_sql(
    "SELECT a FROM t ORDER BY a LIMIT -1 OFFSET 2",
  )
  assert_eq(sel_neg_lim.limit, Some(-1))
  assert_eq(sel_neg_lim.offset, Some(2))

  let sel_plus = @sql.parse_select_sql(
    "SELECT a FROM t ORDER BY a LIMIT +2 OFFSET +1",
  )
  assert_eq(sel_plus.limit, Some(2))
  assert_eq(sel_plus.offset, Some(1))

  let (db0, db7) = r10_af_setup()

  // A165: negative OFFSET clamps to 0.
  let r_a165 = r10_af_assert_equiv_all(
    db0,
    db7,
    "SELECT e_id FROM adv_emp ORDER BY e_id ASC LIMIT 2 OFFSET -1",
    ordered=true,
  )
  assert_eq(r_a165.columns.length(), 1)
  assert_eq(r_a165.columns[0], "e_id")
  assert_eq(r_a165.rows.length(), 2)
  assert_eq(r10_af_as_int(r_a165.rows[0][0]), 101)
  assert_eq(r10_af_as_int(r_a165.rows[1][0]), 102)

  // A166: negative LIMIT means no upper bound; OFFSET still applies.
  let r_a166 = r10_af_assert_equiv_all(
    db0,
    db7,
    "SELECT e_id FROM adv_emp ORDER BY e_id ASC LIMIT -1 OFFSET 2",
    ordered=true,
  )
  assert_eq(r_a166.rows.length(), 4)
  assert_eq(r10_af_as_int(r_a166.rows[0][0]), 103)
  assert_eq(r10_af_as_int(r_a166.rows[1][0]), 104)
  assert_eq(r10_af_as_int(r_a166.rows[2][0]), 105)
  assert_eq(r10_af_as_int(r_a166.rows[3][0]), 106)

  // LIMIT 0 is distinct from LIMIT -1.
  let r_zero = r10_af_assert_equiv_all(
    db0,
    db7,
    "SELECT e_id FROM adv_emp ORDER BY e_id ASC LIMIT 0 OFFSET -1",
    ordered=true,
  )
  assert_eq(r_zero.rows.length(), 0)

  let r_all = r10_af_assert_equiv_all(
    db0,
    db7,
    "SELECT e_id FROM adv_emp ORDER BY e_id ASC LIMIT -1 OFFSET 0",
    ordered=true,
  )
  assert_eq(r_all.rows.length(), 6)

  let r_neg_both = r10_af_assert_equiv_all(
    db0,
    db7,
    "SELECT e_id FROM adv_emp ORDER BY e_id ASC LIMIT -5 OFFSET -2",
    ordered=true,
  )
  assert_eq(r_neg_both.rows.length(), 6)

  let r_neg_off_5 = r10_af_assert_equiv_all(
    db0,
    db7,
    "SELECT e_id FROM adv_emp ORDER BY e_id ASC LIMIT 2 OFFSET -5",
    ordered=true,
  )
  assert_eq(r_neg_off_5.rows.length(), 2)
  assert_eq(r10_af_as_int(r_neg_off_5.rows[0][0]), 101)
  assert_eq(r10_af_as_int(r_neg_off_5.rows[1][0]), 102)

  let r_plus = r10_af_assert_equiv_all(
    db0,
    db7,
    "SELECT e_id FROM adv_emp ORDER BY e_id ASC LIMIT +2 OFFSET +1",
    ordered=true,
  )
  assert_eq(r_plus.rows.length(), 2)
  assert_eq(r10_af_as_int(r_plus.rows[0][0]), 102)
  assert_eq(r10_af_as_int(r_plus.rows[1][0]), 103)

  let r_min_int = r10_af_assert_equiv_all(
    db0,
    db7,
    "SELECT e_id FROM adv_emp ORDER BY e_id ASC LIMIT -2147483648 OFFSET 1",
    ordered=true,
  )
  assert_eq(r_min_int.rows.length(), 5)
  assert_eq(r10_af_as_int(r_min_int.rows[0][0]), 102)

  let r_past = r10_af_assert_equiv_all(
    db0,
    db7,
    "SELECT e_id FROM adv_emp ORDER BY e_id ASC LIMIT 2 OFFSET 100",
    ordered=true,
  )
  assert_eq(r_past.rows.length(), 0)

  let r_neg_past = r10_af_assert_equiv_all(
    db0,
    db7,
    "SELECT e_id FROM adv_emp ORDER BY e_id ASC LIMIT -1 OFFSET 100",
    ordered=true,
  )
  assert_eq(r_neg_past.rows.length(), 0)

  let r_max = r10_af_assert_equiv_all(
    db0,
    db7,
    "SELECT e_id FROM adv_emp ORDER BY e_id ASC LIMIT 2147483647 OFFSET 2147483647",
    ordered=true,
  )
  assert_eq(r_max.rows.length(), 0)

  // Aggregate + negative LIMIT / LIMIT 0.
  let r_agg_neg = r10_af_assert_equiv_all(
    db0,
    db7,
    "SELECT COUNT(*) FROM adv_emp LIMIT -1 OFFSET 0",
    ordered=true,
  )
  assert_eq(r_agg_neg.rows.length(), 1)
  assert_eq(r10_af_as_int(r_agg_neg.rows[0][0]), 6)

  let r_agg_zero = r10_af_assert_equiv_all(
    db0,
    db7,
    "SELECT COUNT(*) FROM adv_emp LIMIT 0",
    ordered=true,
  )
  assert_eq(r_agg_zero.rows.length(), 0)

  // Compound set-op tail with negative LIMIT / OFFSET.
  let r_setop_neg_lim = r10_af_assert_equiv_all(
    db0,
    db7,
    (
      #|SELECT e_id FROM adv_emp WHERE e_id <= 103
      #|UNION ALL
      #|SELECT e_id FROM adv_emp WHERE e_id >= 104
      #|ORDER BY e_id ASC LIMIT -1 OFFSET 2
    ),
    ordered=true,
  )
  assert_eq(r_setop_neg_lim.rows.length(), 4)
  assert_eq(r10_af_as_int(r_setop_neg_lim.rows[0][0]), 103)
  assert_eq(r10_af_as_int(r_setop_neg_lim.rows[3][0]), 106)

  let r_setop_neg_off = r10_af_assert_equiv_all(
    db0,
    db7,
    (
      #|SELECT e_id FROM adv_emp WHERE e_id <= 103
      #|UNION ALL
      #|SELECT e_id FROM adv_emp WHERE e_id >= 104
      #|ORDER BY e_id ASC LIMIT 2 OFFSET -1
    ),
    ordered=true,
  )
  assert_eq(r_setop_neg_off.rows.length(), 2)
  assert_eq(r10_af_as_int(r_setop_neg_off.rows[0][0]), 101)
  assert_eq(r10_af_as_int(r_setop_neg_off.rows[1][0]), 102)

  // Negative LIMIT inside a CTE body.
  let r_cte_neg = r10_af_assert_equiv_all(
    db0,
    db7,
    (
      #|WITH c AS (
      #|  SELECT e_id FROM adv_emp ORDER BY e_id ASC LIMIT -1 OFFSET 4
      #|)
      #|SELECT e_id FROM c ORDER BY e_id ASC
    ),
    ordered=true,
  )
  assert_eq(r_cte_neg.rows.length(), 2)
  assert_eq(r10_af_as_int(r_cte_neg.rows[0][0]), 105)
  assert_eq(r10_af_as_int(r_cte_neg.rows[1][0]), 106)

  // Direct executor API defense: negative offset clamps to 0, limit < 0 yields 0 rows.
  let stats = @types.ExecStats::new()
  let rows : Array[Array[@types.Value]] = [
    [@types.Value::Int(1)],
    [@types.Value::Int(2)],
    [@types.Value::Int(3)],
  ]
  let direct_all = @exec.sort_limit_set_op_rows(rows, [], None, -1, stats)
  assert_eq(direct_all.length(), 3)
  let direct_first2 = @exec.sort_limit_set_op_rows(rows, [], Some(2), -5, stats)
  assert_eq(direct_first2.length(), 2)
  assert_eq(r10_af_as_int(direct_first2[0][0]), 1)
  let direct_zero = @exec.sort_limit_set_op_rows(rows, [], Some(0), -1, stats)
  assert_eq(direct_zero.length(), 0)
  let direct_past = @exec.sort_limit_set_op_rows(rows, [], None, 10, stats)
  assert_eq(direct_past.length(), 0)
  let direct_neg_lim = @exec.sort_limit_set_op_rows(
    rows,
    [],
    Some(-1),
    0,
    stats,
  )
  assert_eq(direct_neg_lim.length(), 0)
}

///|
test "Round 10 audit fixes: duplicate column names, ORDER BY leftmost alias and GROUP BY/HAVING (A167, O0..O8)" {
  let (db0, db7) = r10_af_setup()

  // A167: SELECT * over a JOIN keeps both d_id columns.
  let r_a167 = r10_af_assert_equiv_all(
    db0,
    db7,
    (
      #|SELECT * FROM adv_emp e JOIN adv_dept d ON e.d_id = d.d_id
      #|ORDER BY e.e_id ASC
    ),
    ordered=true,
  )
  let expected_cols = [
    "e_id", "d_id", "name", "salary", "bonus", "active", "tier", "d_id", "d_name",
    "budget",
  ]
  assert_eq(r_a167.columns.length(), 10)
  for i in 0..<expected_cols.length() {
    assert_eq(r_a167.columns[i], expected_cols[i])
  }
  assert_eq(r_a167.rows.length(), 5)
  assert_eq(r10_af_as_int(r_a167.rows[0][0]), 101)
  assert_eq(r10_af_as_int(r_a167.rows[0][1]), 1)
  assert_eq(r10_af_as_str(r_a167.rows[0][2]), "Alice")
  assert_eq(r10_af_as_int(r_a167.rows[0][3]), 120)
  assert_eq(r10_af_as_int(r_a167.rows[0][7]), 1)
  assert_eq(r10_af_as_str(r_a167.rows[0][8]), "ENG")
  assert_eq(r10_af_as_int(r_a167.rows[4][0]), 105)
  assert_eq(r10_af_as_int(r_a167.rows[4][7]), 4)
  assert_eq(r10_af_as_str(r_a167.rows[4][8]), "IDLE")

  // SELECT a, a keeps duplicate output column names.
  let r_dup_proj = r10_af_assert_equiv_all(
    db0,
    db7,
    "SELECT a, a FROM t ORDER BY a ASC",
    ordered=true,
  )
  assert_eq(r_dup_proj.columns.length(), 2)
  assert_eq(r_dup_proj.columns[0], "a")
  assert_eq(r_dup_proj.columns[1], "a")
  assert_eq(r_dup_proj.rows.length(), 3)
  for i in 0..<3 {
    assert_eq(r10_af_as_int(r_dup_proj.rows[i][0]), i + 1)
    assert_eq(r10_af_as_int(r_dup_proj.rows[i][1]), i + 1)
  }

  // SELECT x AS a, y AS a keeps duplicate aliases.
  let r_dup_alias = r10_af_assert_equiv_all(
    db0,
    db7,
    "SELECT a AS x, b AS x FROM t ORDER BY 1 ASC",
    ordered=true,
  )
  assert_eq(r_dup_alias.columns.length(), 2)
  assert_eq(r_dup_alias.columns[0], "x")
  assert_eq(r_dup_alias.columns[1], "x")
  assert_eq(r_dup_alias.rows.length(), 3)
  assert_eq(r10_af_as_int(r_dup_alias.rows[0][0]), 1)
  assert_eq(r10_af_as_int(r_dup_alias.rows[0][1]), 30)

  // ORDER BY duplicate alias resolves to the leftmost SELECT alias.
  let r_left_a = r10_af_assert_equiv_all(
    db0,
    db7,
    "SELECT a AS x, b AS x FROM t ORDER BY x ASC",
    ordered=true,
  )
  assert_eq(r_left_a.columns[0], "x")
  assert_eq(r_left_a.columns[1], "x")
  assert_eq(r_left_a.rows.length(), 3)
  assert_eq(r10_af_as_int(r_left_a.rows[0][0]), 1)
  assert_eq(r10_af_as_int(r_left_a.rows[0][1]), 30)
  assert_eq(r10_af_as_int(r_left_a.rows[1][0]), 2)
  assert_eq(r10_af_as_int(r_left_a.rows[2][0]), 3)

  let r_left_b = r10_af_assert_equiv_all(
    db0,
    db7,
    "SELECT b AS x, a AS x FROM t ORDER BY x ASC",
    ordered=true,
  )
  assert_eq(r_left_b.rows.length(), 3)
  assert_eq(r10_af_as_int(r_left_b.rows[0][0]), 10)
  assert_eq(r10_af_as_int(r_left_b.rows[0][1]), 3)
  assert_eq(r10_af_as_int(r_left_b.rows[1][0]), 20)
  assert_eq(r10_af_as_int(r_left_b.rows[2][0]), 30)

  // Ordinal ORDER BY still selects the requested output column.
  let r_ord2 = r10_af_assert_equiv_all(
    db0,
    db7,
    "SELECT a AS x, b AS x FROM t ORDER BY 2 ASC",
    ordered=true,
  )
  assert_eq(r10_af_as_int(r_ord2.rows[0][0]), 3)
  assert_eq(r10_af_as_int(r_ord2.rows[0][1]), 10)
  assert_eq(r10_af_as_int(r_ord2.rows[2][0]), 1)
  assert_eq(r10_af_as_int(r_ord2.rows[2][1]), 30)

  // GROUP BY / HAVING with duplicate aliases: leftmost alias, no false error.
  let r_group_dup = r10_af_assert_equiv_all(
    db0,
    db7,
    (
      #|SELECT a AS x, b AS x, COUNT(*) FROM t
      #|GROUP BY a, b HAVING x > 1 ORDER BY x ASC
    ),
    ordered=true,
  )
  assert_eq(r_group_dup.columns.length(), 3)
  assert_eq(r_group_dup.columns[0], "x")
  assert_eq(r_group_dup.columns[1], "x")
  assert_eq(r_group_dup.rows.length(), 2)
  assert_eq(r10_af_as_int(r_group_dup.rows[0][0]), 2)
  assert_eq(r10_af_as_int(r_group_dup.rows[0][1]), 20)
  assert_eq(r10_af_as_int(r_group_dup.rows[1][0]), 3)
  assert_eq(r10_af_as_int(r_group_dup.rows[1][1]), 10)

  let r_group_dup_order = r10_af_assert_equiv_all(
    db0,
    db7,
    (
      #|SELECT a AS x, b AS x, COUNT(*) FROM t
      #|GROUP BY a, b ORDER BY x ASC
    ),
    ordered=true,
  )
  assert_eq(r_group_dup_order.rows.length(), 3)
  assert_eq(r10_af_as_int(r_group_dup_order.rows[0][0]), 1)
  assert_eq(r10_af_as_int(r_group_dup_order.rows[1][0]), 2)
  assert_eq(r10_af_as_int(r_group_dup_order.rows[2][0]), 3)

  let r_group_dup_cols = r10_af_assert_equiv_all(
    db0,
    db7,
    (
      #|SELECT a, a, COUNT(*) FROM t
      #|GROUP BY a HAVING a > 0 ORDER BY a ASC
    ),
    ordered=true,
  )
  assert_eq(r_group_dup_cols.columns.length(), 3)
  assert_eq(r_group_dup_cols.columns[0], "a")
  assert_eq(r_group_dup_cols.columns[1], "a")
  assert_eq(r_group_dup_cols.rows.length(), 3)

  let r_join_group_dup = r10_af_assert_equiv_all(
    db0,
    db7,
    (
      #|SELECT e.d_id AS x, d.d_id AS x, COUNT(*) FROM adv_emp e
      #|JOIN adv_dept d ON e.d_id = d.d_id
      #|GROUP BY e.d_id, d.d_id HAVING x > 0 ORDER BY x ASC
    ),
    ordered=true,
  )
  assert_eq(r_join_group_dup.columns.length(), 3)
  assert_eq(r_join_group_dup.columns[0], "x")
  assert_eq(r_join_group_dup.columns[1], "x")
  assert_eq(r_join_group_dup.rows.length(), 3)
  assert_eq(r10_af_as_int(r_join_group_dup.rows[0][0]), 1)
  assert_eq(r10_af_as_int(r_join_group_dup.rows[0][2]), 3)
  assert_eq(r10_af_as_int(r_join_group_dup.rows[1][0]), 2)
  assert_eq(r10_af_as_int(r_join_group_dup.rows[2][0]), 4)

  // Derived table with duplicate output names.
  let r_derived_dup = r10_af_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM (SELECT 1 AS a, 2 AS a)",
    ordered=true,
  )
  assert_eq(r_derived_dup.columns.length(), 2)
  assert_eq(r_derived_dup.columns[0], "a")
  assert_eq(r_derived_dup.columns[1], "a")
  assert_eq(r10_af_as_int(r_derived_dup.rows[0][0]), 1)
  assert_eq(r10_af_as_int(r_derived_dup.rows[0][1]), 2)

  // Compound ORDER BY duplicate alias also resolves to the leftmost branch column.
  let r_setop_alias = r10_af_assert_equiv_all(
    db0,
    db7,
    "SELECT 3 AS x, 1 AS x UNION ALL SELECT 1, 2 ORDER BY x ASC",
    ordered=true,
  )
  assert_eq(r_setop_alias.columns.length(), 2)
  assert_eq(r_setop_alias.columns[0], "x")
  assert_eq(r_setop_alias.columns[1], "x")
  assert_eq(r_setop_alias.rows.length(), 2)
  assert_eq(r10_af_as_int(r_setop_alias.rows[0][0]), 1)
  assert_eq(r10_af_as_int(r_setop_alias.rows[1][0]), 3)
}

///|
test "Round 10 audit fixes: CREATE TABLE duplicate column names rejection (case-insensitive)" {
  let db = @sqlopt.Database::new(level=O0_Baseline)
  let epoch0 = db.catalog.schema_epoch

  let err_dup = r10_af_err(() => {
    let _ = db.exec_script("CREATE TABLE dup (a INT, a INT)")
  })
  assert_eq(err_dup, "BindError: duplicate column name: a")
  assert_eq(db.catalog.schema_epoch, epoch0)
  assert_true(db.catalog.get_table("dup") is None)

  let err_after = r10_af_err(() => {
    let _ = db.query("SELECT * FROM dup")
  })
  assert_eq(err_after, "BindError: Unknown table: dup")

  let err_case = r10_af_err(() => {
    let _ = db.exec_script("CREATE TABLE dup2 (a INT, A INT)")
  })
  assert_eq(err_case, "BindError: duplicate column name: a")

  let err_quoted = r10_af_err(() => {
    let _ = db.exec_script("CREATE TABLE dup3 (\"a\" INT, a INT)")
  })
  assert_eq(err_quoted, "BindError: duplicate column name: a")

  let err_three = r10_af_err(() => {
    let _ = db.exec_script("CREATE TABLE dup4 (a INT, b INT, a TEXT)")
  })
  assert_eq(err_three, "BindError: duplicate column name: a")

  let err_script = r10_af_err(() => {
    let _ = db.exec_script(
      "CREATE TABLE dup5 (a INT, a INT); INSERT INTO dup5 VALUES (1);",
    )
  })
  assert_eq(err_script, "BindError: duplicate column name: a")
  assert_true(db.catalog.get_table("dup5") is None)
  assert_eq(db.catalog.schema_epoch, epoch0)

  // Direct Catalog::create_table API rejects duplicates without registering the table.
  let cat = @types.Catalog::new()
  let cat_epoch0 = cat.schema_epoch
  let err_api = r10_af_err(() => {
    let _ = cat.create_table("dup_api", [
      { name: "a", col_type: TInt, nullable: true, },
      { name: "A", col_type: TStr, nullable: true, },
    ])
  })
  assert_eq(err_api, "BindError: duplicate column name: A")
  assert_eq(cat.schema_epoch, cat_epoch0)
  assert_true(cat.get_table("dup_api") is None)

  // Normal DDL regression: unique columns still work end-to-end.
  let epoch1 = db.catalog.schema_epoch
  let _ = db.exec_script(
    (
      #|CREATE TABLE ok (id INT NOT NULL, name TEXT NULL, flag BOOL);
      #|INSERT INTO ok VALUES (1, 'x', TRUE), (2, NULL, FALSE);
      #|ANALYZE;
    ),
  )
  assert_true(db.catalog.schema_epoch > epoch1)
  let r_ok = db.query("SELECT id, name, flag FROM ok ORDER BY id ASC")
  assert_eq(r_ok.columns.length(), 3)
  assert_eq(r_ok.columns[0], "id")
  assert_eq(r_ok.columns[1], "name")
  assert_eq(r_ok.columns[2], "flag")
  assert_eq(r_ok.rows.length(), 2)
  assert_eq(r10_af_as_int(r_ok.rows[0][0]), 1)
  assert_eq(r10_af_as_str(r_ok.rows[0][1]), "x")
  assert_eq(r10_af_as_int(r_ok.rows[1][0]), 2)

  let _ = db.exec_script("CREATE TABLE ok2 (a INT, b INT)")
  assert_true(db.catalog.get_table("ok2") is Some(_))
}

///|
test "Round 10 audit fixes: A168 special characters and quoted alias across O0..O8" {
  let (db0, db7) = r10_af_setup()

  let r_a168 = r10_af_assert_equiv_all(
    db0,
    db7,
    "SELECT id, s, id AS \"weird\"\"col\" FROM adv_json ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r_a168.columns.length(), 3)
  assert_eq(r_a168.columns[0], "id")
  assert_eq(r_a168.columns[1], "s")
  assert_eq(r_a168.columns[2], "weird\"col")
  assert_eq(r_a168.rows.length(), 7)
  assert_eq(r10_af_as_str(r_a168.rows[0][1]), "a\"b")
  assert_eq(r10_af_as_str(r_a168.rows[1][1]), "a\\b")
  assert_eq(r10_af_as_str(r_a168.rows[2][1]), "line1\nline2")
  assert_eq(r10_af_as_str(r_a168.rows[3][1]), "tab\there")
  assert_eq(r10_af_as_str(r_a168.rows[4][1]), "cr\rhere")
  assert_eq(r10_af_as_str(r_a168.rows[5][1]), "ctrl\u{1}char")
  assert_eq(r10_af_as_str(r_a168.rows[6][1]), "中文🚀")
  for i in 0..<7 {
    assert_eq(r10_af_as_int(r_a168.rows[i][0]), i + 1)
    assert_eq(r10_af_as_int(r_a168.rows[i][2]), i + 1)
  }

  // Error messages may carry control characters from quoted identifiers.
  let err_ctrl = r10_af_err(() => {
    let _ = db0.query("SELECT \"a\u{1}b\" FROM adv_json")
  })
  assert_true(err_ctrl.contains("a\u{1}b"))
  let err_table_ctrl = r10_af_err(() => {
    let _ = db0.query("SELECT * FROM \"t\u{1}x\"")
  })
  assert_true(err_table_ctrl.contains("t\u{1}x"))

  // Literal strings with quotes, backslashes and newlines.
  let r_lit = r10_af_assert_equiv_all(
    db0,
    db7,
    "SELECT 'quote\"and\\slash' AS s, 'line1\nline2' AS t",
    ordered=true,
  )
  assert_eq(r_lit.columns.length(), 2)
  assert_eq(r_lit.columns[0], "s")
  assert_eq(r_lit.columns[1], "t")
  assert_eq(r10_af_as_str(r_lit.rows[0][0]), "quote\"and\\slash")
  assert_eq(r10_af_as_str(r_lit.rows[0][1]), "line1\nline2")
}
