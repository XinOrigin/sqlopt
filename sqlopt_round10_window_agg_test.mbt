///|
/// Round 10 (`v1.5.0`) Wave 1 — Window Aggregates `SUM / AVG / COUNT OVER`:
/// - Parser/AST: `OVER (PARTITION BY ... ORDER BY ...)`, `COUNT(*) OVER`, `COUNT(expr) OVER`,
///   `SUM/AVG OVER`, expression arguments, and malformed-form rejection.
/// - Semantics: default `RANGE UNBOUNDED PRECEDING AND CURRENT ROW` peers frame,
///   whole-partition frame without `ORDER BY`, NULL/float semantics, empty input,
///   DESC / multi-key / nullable window ordering, `WHERE` before window,
///   `GROUP BY` + window, derived tables, CTE, JOIN, DISTINCT, LIMIT/OFFSET,
///   ORDER BY alias/direct expression/ordinal, EXPLAIN labels.
/// - Bit-exact `O0_Baseline === O1 === ... === O8_CompiledPipeline`.

///|
fn r10_wa_setup() -> (@sqlopt.Database, @sqlopt.Database) raise {
  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db7 = @sqlopt.Database::new(level=O7_HolisticFusion)
  let script =
    #|CREATE TABLE adv_win (id INT NOT NULL, grp TEXT, k INT, v INT, f FLOAT);
    #|INSERT INTO adv_win VALUES
    #|  (1, 'A', 10, 5, 1.5),
    #|  (2, 'A', 10, 7, 2.5),
    #|  (3, 'A', 20, 3, 4.0),
    #|  (4, 'A', 30, NULL, NULL),
    #|  (5, 'B', 10, 100, 10.0),
    #|  (6, 'B', 20, 200, NULL),
    #|  (7, NULL, 10, 1, -0.5),
    #|  (8, NULL, 20, 2, NULL);
    #|CREATE TABLE adv_win_null (id INT NOT NULL, grp TEXT, k INT, v INT);
    #|INSERT INTO adv_win_null VALUES
    #|  (1, 'A', 10, 5),
    #|  (2, 'A', NULL, 7),
    #|  (3, 'A', 20, 3),
    #|  (4, 'A', NULL, 4),
    #|  (5, 'B', 10, 100);
    #|CREATE TABLE adv_empty (id INT NOT NULL, v INT);
    #|CREATE TABLE adv_all_null (grp TEXT, v INT);
    #|INSERT INTO adv_all_null VALUES ('X', NULL), ('X', NULL), ('Y', 4);
    #|ANALYZE;
  let _ = db0.exec_script(script)
  let _ = db7.exec_script(script)
  (db0, db7)
}

///|
fn r10_wa_assert_all_levels(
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
fn r10_wa_int(v : @types.Value) -> Int32 raise {
  match v {
    Int(x) => x
    _ => fail("expected Int, got " + v.format())
  }
}

///|
fn r10_wa_float(v : @types.Value) -> Double raise {
  match v {
    Float(x) => x
    Int(x) => x.to_double()
    _ => fail("expected Float, got " + v.format())
  }
}

///|
fn r10_wa_assert_float(v : @types.Value, expected : Double) -> Unit raise {
  let got = r10_wa_float(v)
  assert_true((got - expected).abs() <= 1.0e-9)
}

///|
fn r10_wa_assert_null(v : @types.Value) -> Unit raise {
  assert_true(v is Null)
}

///|
fn r10_wa_query_err(db : @sqlopt.Database, sql_text : String) -> String {
  try {
    let _ = db.query(sql_text)
    ""
  } catch {
    e => e.message()
  }
}

///|
fn r10_wa_parse_err(sql_text : String) -> String {
  try {
    let _ = @sql.parse_select_sql(sql_text)
    ""
  } catch {
    e => e.message()
  }
}

///|
test "Round 10: parser accepts SUM/AVG/COUNT OVER and rejects malformed forms" {
  let sel_sum = @sql.parse_select_sql(
    "SELECT id, SUM(v) OVER (PARTITION BY grp ORDER BY k ASC) AS s FROM adv_win",
  )
  match sel_sum.projections[1] {
    @sql.ExprItem(
      expr=@sql.Window(func~, arg~, partition_by~, order_by~, frame~),
      ..
    ) => {
      assert_true(func == @sql.WindowFunc::Sum)
      assert_true(arg is Some(_))
      assert_eq(partition_by.length(), 1)
      assert_eq(order_by.length(), 1)
      assert_true(order_by[0].asc)
      assert_eq(
        @sql.Expr::Window(func~, arg~, partition_by~, order_by~, frame~).format(),
        "SUM(v) OVER (PARTITION BY grp ORDER BY k ASC)",
      )
    }
    _ => fail("expected Window expression for SUM")
  }

  let sel_count_star = @sql.parse_select_sql(
    "SELECT COUNT(*) OVER () AS c FROM adv_win",
  )
  match sel_count_star.projections[0] {
    @sql.ExprItem(expr=@sql.Window(func~, arg~, ..), ..) => {
      assert_true(func == @sql.WindowFunc::CountStar)
      assert_true(arg is None)
      assert_eq(
        @sql.Expr::Window(func~, arg~, partition_by=[], order_by=[], frame=None).format(),
        "COUNT(*) OVER ()",
      )
    }
    _ => fail("expected Window expression for COUNT(*)")
  }

  let sel_avg = @sql.parse_select_sql(
    "SELECT AVG(f) OVER (ORDER BY k DESC) AS a FROM adv_win",
  )
  match sel_avg.projections[0] {
    @sql.ExprItem(
      expr=@sql.Window(func~, arg~, partition_by~, order_by~, frame~),
      ..
    ) => {
      assert_true(func == @sql.WindowFunc::Avg)
      assert_eq(partition_by.length(), 0)
      assert_eq(order_by.length(), 1)
      assert_true(!order_by[0].asc)
      assert_eq(
        @sql.Expr::Window(func~, arg~, partition_by~, order_by~, frame~).format(),
        "AVG(f) OVER (ORDER BY k DESC)",
      )
    }
    _ => fail("expected Window expression for AVG")
  }

  let sel_count = @sql.parse_select_sql(
    "SELECT COUNT(v) OVER (PARTITION BY grp) AS c FROM adv_win",
  )
  match sel_count.projections[0] {
    @sql.ExprItem(
      expr=@sql.Window(func~, arg~, partition_by~, order_by~, frame~),
      ..
    ) => {
      assert_true(func == @sql.WindowFunc::Count)
      assert_true(arg is Some(_))
      assert_eq(partition_by.length(), 1)
      assert_eq(order_by.length(), 0)
      assert_eq(
        @sql.Expr::Window(func~, arg~, partition_by~, order_by~, frame~).format(),
        "COUNT(v) OVER (PARTITION BY grp)",
      )
    }
    _ => fail("expected Window expression for COUNT(v)")
  }

  let sel_rn = @sql.parse_select_sql(
    "SELECT ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k ASC, id ASC) AS rn FROM adv_win",
  )
  match sel_rn.projections[0] {
    @sql.ExprItem(
      expr=@sql.Window(func~, arg~, partition_by~, order_by~, frame~),
      ..
    ) => {
      assert_true(func == @sql.WindowFunc::RowNumber)
      assert_true(arg is None)
      assert_eq(partition_by.length(), 1)
      assert_eq(order_by.length(), 2)
      assert_eq(
        @sql.Expr::Window(func~, arg~, partition_by~, order_by~, frame~).format(),
        "ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k ASC, id ASC)",
      )
    }
    _ => fail("expected Window expression for ROW_NUMBER")
  }

  let sel_rank = @sql.parse_select_sql(
    "SELECT RANK() OVER (ORDER BY k DESC) AS rk FROM adv_win",
  )
  match sel_rank.projections[0] {
    @sql.ExprItem(
      expr=@sql.Window(func~, arg~, partition_by~, order_by~, frame~),
      ..
    ) => {
      assert_true(func == @sql.WindowFunc::Rank)
      assert_true(arg is None)
      assert_eq(partition_by.length(), 0)
      assert_eq(order_by.length(), 1)
      assert_eq(
        @sql.Expr::Window(func~, arg~, partition_by~, order_by~, frame~).format(),
        "RANK() OVER (ORDER BY k DESC)",
      )
    }
    _ => fail("expected Window expression for RANK")
  }

  // Malformed forms: exact parser error messages.
  let e_distinct = r10_wa_parse_err(
    "SELECT SUM(DISTINCT v) OVER () FROM adv_win",
  )
  assert_true(
    e_distinct.contains("DISTINCT is not supported for window functions"),
  )
  let e_avg_distinct = r10_wa_parse_err(
    "SELECT AVG(DISTINCT v) OVER () FROM adv_win",
  )
  assert_true(
    e_avg_distinct.contains("DISTINCT is not supported for window functions"),
  )
  let e_min = r10_wa_parse_err("SELECT MIN(v) OVER () FROM adv_win")
  assert_true(e_min.contains("Unsupported window function: MIN"))
  let e_max = r10_wa_parse_err("SELECT MAX(v) OVER () FROM adv_win")
  assert_true(e_max.contains("Unsupported window function: MAX"))
  let e_part = r10_wa_parse_err(
    "SELECT SUM(v) OVER (PARTITION grp) FROM adv_win",
  )
  assert_true(e_part.contains("Expected keyword BY after PARTITION"))
  let e_bad = r10_wa_parse_err("SELECT SUM(v) OVER (foo) FROM adv_win")
  assert_true(
    e_bad.contains("Expected keyword PARTITION or ORDER in OVER clause"),
  )
  let e_bad2 = r10_wa_parse_err(
    "SELECT SUM(v) OVER (PARTITION BY grp foo) FROM adv_win",
  )
  assert_true(
    e_bad2.contains("Expected keyword PARTITION or ORDER in OVER clause"),
  )
  let e_rparen = r10_wa_parse_err("SELECT SUM(v) OVER (ORDER BY v FROM adv_win")
  assert_true(e_rparen.contains("Expected ')'"))
  let e_lparen = r10_wa_parse_err("SELECT SUM(v) OVER FROM adv_win")
  assert_true(e_lparen.contains("Expected '('"))
  let e_rn_over = r10_wa_parse_err("SELECT ROW_NUMBER() FROM adv_win")
  assert_true(e_rn_over.contains("ROW_NUMBER/RANK require an OVER clause"))
  let e_rank_over = r10_wa_parse_err("SELECT RANK() FROM adv_win")
  assert_true(e_rank_over.contains("ROW_NUMBER/RANK require an OVER clause"))
  let e_rn_arg = r10_wa_parse_err("SELECT ROW_NUMBER(v) OVER () FROM adv_win")
  assert_true(e_rn_arg.contains("ROW_NUMBER/RANK take no arguments"))
  let e_rank_arg = r10_wa_parse_err("SELECT RANK(v) OVER () FROM adv_win")
  assert_true(e_rank_arg.contains("ROW_NUMBER/RANK take no arguments"))
}

///|
test "Round 10: SUM/AVG/COUNT OVER default frame (whole partition vs RANGE peers)" {
  let (db0, db7) = r10_wa_setup()

  // A121: default RANGE frame includes peers (A k=10 peers both get 12).
  let r121 = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, grp, k, SUM(v) OVER (PARTITION BY grp ORDER BY k ASC) AS s FROM adv_win ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r121.rows.length(), 8)
  let exp121 = [12, 12, 15, 15, 100, 300, 1, 3]
  for i in 0..<8 {
    assert_eq(r10_wa_int(r121.rows[i][3]), exp121[i])
  }

  // A122: whole partition without ORDER BY.
  let r122 = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, grp, SUM(v) OVER (PARTITION BY grp) AS s FROM adv_win ORDER BY id ASC",
    ordered=true,
  )
  let exp122 = [15, 15, 15, 15, 300, 300, 3, 3]
  for i in 0..<8 {
    assert_eq(r10_wa_int(r122.rows[i][2]), exp122[i])
  }

  // A123: SUM OVER () over the whole result set.
  let r123 = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, SUM(v) OVER () AS total FROM adv_win ORDER BY id ASC",
    ordered=true,
  )
  for i in 0..<8 {
    assert_eq(r10_wa_int(r123.rows[i][1]), 318)
  }

  // A124: AVG cumulative + NULL/float.
  let r124 = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, grp, AVG(v) OVER (PARTITION BY grp ORDER BY k ASC) AS a FROM adv_win ORDER BY id ASC",
    ordered=true,
  )
  let exp124 = [6.0, 6.0, 5.0, 5.0, 100.0, 150.0, 1.0, 1.5]
  for i in 0..<8 {
    r10_wa_assert_float(r124.rows[i][2], exp124[i])
  }

  // A125: COUNT(*) counts NULL rows; COUNT(v) ignores NULL.
  let r125 = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, grp, COUNT(*) OVER (PARTITION BY grp) AS c_all, COUNT(v) OVER (PARTITION BY grp) AS c_v FROM adv_win ORDER BY id ASC",
    ordered=true,
  )
  let exp125_all = [4, 4, 4, 4, 2, 2, 2, 2]
  let exp125_v = [3, 3, 3, 3, 2, 2, 2, 2]
  for i in 0..<8 {
    assert_eq(r10_wa_int(r125.rows[i][2]), exp125_all[i])
    assert_eq(r10_wa_int(r125.rows[i][3]), exp125_v[i])
  }

  // A126: COUNT(*) cumulative peers.
  let r126 = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, grp, COUNT(*) OVER (PARTITION BY grp ORDER BY k ASC) AS c FROM adv_win ORDER BY id ASC",
    ordered=true,
  )
  let exp126 = [2, 2, 3, 4, 1, 2, 1, 2]
  for i in 0..<8 {
    assert_eq(r10_wa_int(r126.rows[i][2]), exp126[i])
  }
}

///|
test "Round 10: window functions with NULLs, empty tables, duplicate keys and DESC ordering" {
  let (db0, db7) = r10_wa_setup()

  // A130: WHERE filters before window computation.
  let r130 = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, grp, SUM(v) OVER (PARTITION BY grp ORDER BY k ASC) AS s FROM adv_win WHERE id <= 3 ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r130.rows.length(), 3)
  assert_eq(r10_wa_int(r130.rows[0][2]), 12)
  assert_eq(r10_wa_int(r130.rows[1][2]), 12)
  assert_eq(r10_wa_int(r130.rows[2][2]), 15)

  // A134: empty input produces 0 rows (not 1 row).
  let r134a = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, SUM(v) OVER () AS s FROM adv_empty ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r134a.rows.length(), 0)
  let r134b = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, ROW_NUMBER() OVER (ORDER BY id) AS rn FROM adv_empty ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r134b.rows.length(), 0)
  let r134c = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT COUNT(*) OVER () AS c FROM adv_empty",
    ordered=true,
  )
  assert_eq(r134c.rows.length(), 0)

  // A135: expression argument + float AVG.
  let r135 = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, grp, SUM(v + 1) OVER (PARTITION BY grp) AS s, AVG(f) OVER (PARTITION BY grp) AS af FROM adv_win ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r135.rows.length(), 8)
  for i in 0..<4 {
    assert_eq(r10_wa_int(r135.rows[i][2]), 18)
    r10_wa_assert_float(r135.rows[i][3], 8.0 / 3.0)
  }
  for i in 4..<6 {
    assert_eq(r10_wa_int(r135.rows[i][2]), 302)
    r10_wa_assert_float(r135.rows[i][3], 10.0)
  }
  for i in 6..<8 {
    assert_eq(r10_wa_int(r135.rows[i][2]), 5)
    r10_wa_assert_float(r135.rows[i][3], -0.5)
  }

  // DESC cumulative frame: all-NULL frame (id4) yields NULL; peers still share frame.
  let r_desc = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, grp, SUM(v) OVER (PARTITION BY grp ORDER BY k DESC) AS s FROM adv_win ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r10_wa_int(r_desc.rows[0][2]), 15)
  assert_eq(r10_wa_int(r_desc.rows[1][2]), 15)
  assert_eq(r10_wa_int(r_desc.rows[2][2]), 3)
  r10_wa_assert_null(r_desc.rows[3][2])
  assert_eq(r10_wa_int(r_desc.rows[4][2]), 300)
  assert_eq(r10_wa_int(r_desc.rows[5][2]), 200)
  assert_eq(r10_wa_int(r_desc.rows[6][2]), 3)
  assert_eq(r10_wa_int(r_desc.rows[7][2]), 2)

  // Multi-key ORDER BY k DESC, id ASC.
  let r_multi = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, SUM(v) OVER (ORDER BY k DESC, id ASC) AS s FROM adv_win ORDER BY id ASC",
    ordered=true,
  )
  let exp_multi = [210, 217, 3, -1, 317, 203, 318, 205]
  for i in 0..<8 {
    if exp_multi[i] < 0 {
      r10_wa_assert_null(r_multi.rows[i][1])
    } else {
      assert_eq(r10_wa_int(r_multi.rows[i][1]), exp_multi[i])
    }
  }

  // NULL partition key forms its own partition (rows 7,8 -> 3).
  let r_null_part = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, SUM(v) OVER (PARTITION BY grp) AS s FROM adv_win ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r10_wa_int(r_null_part.rows[6][1]), 3)
  assert_eq(r10_wa_int(r_null_part.rows[7][1]), 3)

  // Nullable window ORDER BY ASC: NULLS LAST (sqlopt convention).
  let r_null_asc = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, grp, k, SUM(v) OVER (PARTITION BY grp ORDER BY k ASC) AS s FROM adv_win_null ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r10_wa_int(r_null_asc.rows[0][3]), 5)
  assert_eq(r10_wa_int(r_null_asc.rows[1][3]), 19)
  assert_eq(r10_wa_int(r_null_asc.rows[2][3]), 8)
  assert_eq(r10_wa_int(r_null_asc.rows[3][3]), 19)
  assert_eq(r10_wa_int(r_null_asc.rows[4][3]), 100)

  // Nullable window ORDER BY DESC: NULLS FIRST.
  let r_null_desc = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, grp, k, SUM(v) OVER (PARTITION BY grp ORDER BY k DESC) AS s FROM adv_win_null ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r10_wa_int(r_null_desc.rows[0][3]), 19)
  assert_eq(r10_wa_int(r_null_desc.rows[1][3]), 11)
  assert_eq(r10_wa_int(r_null_desc.rows[2][3]), 14)
  assert_eq(r10_wa_int(r_null_desc.rows[3][3]), 11)
  assert_eq(r10_wa_int(r_null_desc.rows[4][3]), 100)

  // COUNT(*) peers with NULL ordering key.
  let r_null_cnt = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, COUNT(*) OVER (PARTITION BY grp ORDER BY k ASC) AS c FROM adv_win_null ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r10_wa_int(r_null_cnt.rows[0][1]), 1)
  assert_eq(r10_wa_int(r_null_cnt.rows[1][1]), 4)
  assert_eq(r10_wa_int(r_null_cnt.rows[2][1]), 2)
  assert_eq(r10_wa_int(r_null_cnt.rows[3][1]), 4)
  assert_eq(r10_wa_int(r_null_cnt.rows[4][1]), 1)

  // All-NULL partition: SUM/AVG return NULL, COUNT(v)=0, COUNT(*)=rows.
  let r_all_null = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT grp, SUM(v) OVER (PARTITION BY grp) AS s, AVG(v) OVER (PARTITION BY grp) AS a, COUNT(v) OVER (PARTITION BY grp) AS cv, COUNT(*) OVER (PARTITION BY grp) AS ca FROM adv_all_null ORDER BY grp ASC, ca ASC",
    ordered=true,
  )
  assert_eq(r_all_null.rows.length(), 3)
  assert_eq(r_all_null.rows[0][0].format(), "X")
  r10_wa_assert_null(r_all_null.rows[0][1])
  r10_wa_assert_null(r_all_null.rows[0][2])
  assert_eq(r10_wa_int(r_all_null.rows[0][3]), 0)
  assert_eq(r10_wa_int(r_all_null.rows[0][4]), 2)
  assert_eq(r_all_null.rows[2][0].format(), "Y")
  assert_eq(r10_wa_int(r_all_null.rows[2][1]), 4)
  r10_wa_assert_float(r_all_null.rows[2][2], 4.0)
  assert_eq(r10_wa_int(r_all_null.rows[2][3]), 1)
  assert_eq(r10_wa_int(r_all_null.rows[2][4]), 1)
}

///|
test "Round 10: window functions with WHERE, JOIN, CTE, derived tables, DISTINCT and LIMIT/OFFSET" {
  let (db0, db7) = r10_wa_setup()

  // A131: window computed on all rows, then outer ORDER BY / LIMIT / OFFSET.
  let r131 = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, ROW_NUMBER() OVER (ORDER BY id ASC) AS rn FROM adv_win ORDER BY id DESC LIMIT 3 OFFSET 1",
    ordered=true,
  )
  assert_eq(r131.rows.length(), 3)
  assert_eq(r10_wa_int(r131.rows[0][0]), 7)
  assert_eq(r10_wa_int(r131.rows[0][1]), 7)
  assert_eq(r10_wa_int(r131.rows[1][0]), 6)
  assert_eq(r10_wa_int(r131.rows[1][1]), 6)
  assert_eq(r10_wa_int(r131.rows[2][0]), 5)
  assert_eq(r10_wa_int(r131.rows[2][1]), 5)

  let r131_sum = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, SUM(v) OVER () AS total FROM adv_win ORDER BY id DESC LIMIT 3 OFFSET 1",
    ordered=true,
  )
  assert_eq(r131_sum.rows.length(), 3)
  for i in 0..<3 {
    assert_eq(r10_wa_int(r131_sum.rows[i][1]), 318)
  }

  // A132: window over GROUP BY aggregate results.
  let r132 = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT grp, SUM(v) AS sv, RANK() OVER (ORDER BY SUM(v) DESC) AS rk FROM adv_win GROUP BY grp ORDER BY rk ASC, COALESCE(grp, 'zzz') ASC",
    ordered=true,
  )
  assert_eq(r132.rows.length(), 3)
  assert_eq(r132.rows[0][0].format(), "B")
  assert_eq(r10_wa_int(r132.rows[0][1]), 300)
  assert_eq(r10_wa_int(r132.rows[0][2]), 1)
  assert_eq(r132.rows[1][0].format(), "A")
  assert_eq(r10_wa_int(r132.rows[1][1]), 15)
  assert_eq(r10_wa_int(r132.rows[1][2]), 2)
  r10_wa_assert_null(r132.rows[2][0])
  assert_eq(r10_wa_int(r132.rows[2][1]), 3)
  assert_eq(r10_wa_int(r132.rows[2][2]), 3)

  // A133: derived table Top-N per partition.
  let r133 = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, grp, k, rn FROM (SELECT id, grp, k, ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k DESC, id ASC) AS rn FROM adv_win) t WHERE rn <= 2 ORDER BY COALESCE(grp, 'zzz') ASC, rn ASC",
    ordered=true,
  )
  assert_eq(r133.rows.length(), 6)
  let exp133 = [4, 3, 6, 5, 8, 7]
  for i in 0..<6 {
    assert_eq(r10_wa_int(r133.rows[i][0]), exp133[i])
  }

  // JOIN + window.
  let r_join = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT a.id, SUM(a.v) OVER (PARTITION BY a.grp) AS s FROM adv_win a JOIN adv_win b ON a.id = b.id ORDER BY a.id ASC",
    ordered=true,
  )
  assert_eq(r_join.rows.length(), 8)
  let exp_join = [15, 15, 15, 15, 300, 300, 3, 3]
  for i in 0..<8 {
    assert_eq(r10_wa_int(r_join.rows[i][1]), exp_join[i])
  }

  // CTE + window.
  let r_cte = r10_wa_assert_all_levels(
    db0,
    db7,
    "WITH w AS (SELECT id, grp, v FROM adv_win) SELECT id, SUM(v) OVER (PARTITION BY grp) AS s FROM w ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r_cte.rows.length(), 8)
  for i in 0..<8 {
    assert_eq(r10_wa_int(r_cte.rows[i][1]), exp_join[i])
  }

  // Derived table + window.
  let r_derived = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, s FROM (SELECT id, SUM(v) OVER (PARTITION BY grp) AS s FROM adv_win) t ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r_derived.rows.length(), 8)
  for i in 0..<8 {
    assert_eq(r10_wa_int(r_derived.rows[i][1]), exp_join[i])
  }

  // DISTINCT + window (window computed before DISTINCT).
  let r_distinct = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT DISTINCT grp, SUM(v) OVER (PARTITION BY grp) AS s FROM adv_win ORDER BY grp ASC",
    ordered=true,
  )
  assert_eq(r_distinct.rows.length(), 3)
  assert_eq(r_distinct.rows[0][0].format(), "A")
  assert_eq(r10_wa_int(r_distinct.rows[0][1]), 15)
  assert_eq(r_distinct.rows[1][0].format(), "B")
  assert_eq(r10_wa_int(r_distinct.rows[1][1]), 300)
  r10_wa_assert_null(r_distinct.rows[2][0])
  assert_eq(r10_wa_int(r_distinct.rows[2][1]), 3)

  // GROUP BY + window aggregate arguments (SUM(SUM(v)) OVER () / AVG(SUM(v)) OVER ()).
  let r_gb_win = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT grp, COUNT(*) AS c, SUM(v) AS sv, SUM(SUM(v)) OVER () AS grand, AVG(SUM(v)) OVER () AS avg_sv FROM adv_win GROUP BY grp ORDER BY COALESCE(grp, 'zzz') ASC",
    ordered=true,
  )
  assert_eq(r_gb_win.rows.length(), 3)
  assert_eq(r_gb_win.rows[0][0].format(), "A")
  assert_eq(r10_wa_int(r_gb_win.rows[0][1]), 4)
  assert_eq(r10_wa_int(r_gb_win.rows[0][2]), 15)
  assert_eq(r10_wa_int(r_gb_win.rows[0][3]), 318)
  r10_wa_assert_float(r_gb_win.rows[0][4], 106.0)
  assert_eq(r_gb_win.rows[1][0].format(), "B")
  assert_eq(r10_wa_int(r_gb_win.rows[1][2]), 300)
  assert_eq(r10_wa_int(r_gb_win.rows[1][3]), 318)
  r10_wa_assert_float(r_gb_win.rows[1][4], 106.0)
  r10_wa_assert_null(r_gb_win.rows[2][0])
  assert_eq(r10_wa_int(r_gb_win.rows[2][2]), 3)
  assert_eq(r10_wa_int(r_gb_win.rows[2][3]), 318)
  r10_wa_assert_float(r_gb_win.rows[2][4], 106.0)

  // GROUP BY + window partitioned by group key.
  let r_gb_part = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT grp, SUM(v) AS sv, SUM(SUM(v)) OVER (PARTITION BY grp) AS s FROM adv_win GROUP BY grp ORDER BY COALESCE(grp, 'zzz') ASC",
    ordered=true,
  )
  assert_eq(r_gb_part.rows.length(), 3)
  assert_eq(r10_wa_int(r_gb_part.rows[0][2]), 15)
  assert_eq(r10_wa_int(r_gb_part.rows[1][2]), 300)
  assert_eq(r10_wa_int(r_gb_part.rows[2][2]), 3)
}

///|
test "Round 10: window functions in ORDER BY alias/direct expression and EXPLAIN labels" {
  let (db0, db7) = r10_wa_setup()

  // ORDER BY alias.
  let r_alias = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, SUM(v) OVER (PARTITION BY grp) AS s FROM adv_win ORDER BY s DESC, id ASC",
    ordered=true,
  )
  let exp_order = [5, 6, 1, 2, 3, 4, 7, 8]
  for i in 0..<8 {
    assert_eq(r10_wa_int(r_alias.rows[i][0]), exp_order[i])
  }

  // ORDER BY direct window expression.
  let r_direct = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id FROM adv_win ORDER BY SUM(v) OVER (PARTITION BY grp) DESC, id ASC",
    ordered=true,
  )
  for i in 0..<8 {
    assert_eq(r10_wa_int(r_direct.rows[i][0]), exp_order[i])
  }

  // ORDER BY ordinal referencing a window output column.
  let r_ord = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, SUM(v) OVER (PARTITION BY grp) AS s FROM adv_win ORDER BY 2 DESC, 1 ASC",
    ordered=true,
  )
  for i in 0..<8 {
    assert_eq(r10_wa_int(r_ord.rows[i][0]), exp_order[i])
  }

  // EXPLAIN / EXPLAIN ANALYZE labels across all optimization levels.
  let explain_sql = "SELECT id, SUM(v) OVER (PARTITION BY grp) AS s FROM adv_win"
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
    let plan = db0.explain(explain_sql, level=lv)
    assert_true(plan.contains("Window(specs=1)"))
    assert_true(plan.contains("WindowExec(specs=1)"))
  }
  let plan0_an = db0.explain(explain_sql, level=O0_Baseline, analyze=true)
  assert_true(plan0_an.contains("WindowExec(specs=1)"))
  assert_true(plan0_an.contains("Execution Stats"))
}

///|
test "Round 10: window function errors (WHERE/GROUP BY/aggregates/nested/DISTINCT/arity)" {
  let (db0, _) = r10_wa_setup()

  let e_where = r10_wa_query_err(
    db0, "SELECT id FROM adv_win WHERE SUM(v) OVER () > 1",
  )
  assert_true(
    e_where.contains(
      "Window functions are not allowed in WHERE, JOIN ON, GROUP BY, or HAVING",
    ),
  )
  let e_join = r10_wa_query_err(
    db0, "SELECT a.id FROM adv_win a JOIN adv_win b ON SUM(a.v) OVER () > 0",
  )
  assert_true(
    e_join.contains(
      "Window functions are not allowed in WHERE, JOIN ON, GROUP BY, or HAVING",
    ),
  )
  let e_group = r10_wa_query_err(
    db0, "SELECT grp FROM adv_win GROUP BY SUM(v) OVER ()",
  )
  assert_true(
    e_group.contains(
      "Window functions are not allowed in WHERE, JOIN ON, GROUP BY, or HAVING",
    ),
  )
  let e_having = r10_wa_query_err(
    db0, "SELECT grp FROM adv_win GROUP BY grp HAVING SUM(v) OVER () > 0",
  )
  assert_true(
    e_having.contains(
      "Window functions are not allowed in WHERE, JOIN ON, GROUP BY, or HAVING",
    ),
  )
  let e_nested = r10_wa_query_err(
    db0, "SELECT SUM(SUM(v) OVER ()) OVER () FROM adv_win",
  )
  assert_true(e_nested.contains("Window functions cannot be nested"))
  let e_nested2 = r10_wa_query_err(
    db0, "SELECT SUM(ROW_NUMBER() OVER ()) OVER () FROM adv_win",
  )
  assert_true(e_nested2.contains("Window functions cannot be nested"))
  let e_nested3 = r10_wa_query_err(
    db0, "SELECT SUM(ROW_NUMBER() OVER ()) FROM adv_win",
  )
  assert_true(e_nested3.contains("Window functions cannot be nested"))
  let e_nested4 = r10_wa_query_err(
    db0, "SELECT SUM(SUM(v) OVER ()) FROM adv_win",
  )
  assert_true(e_nested4.contains("Window functions cannot be nested"))
  let e_distinct = r10_wa_query_err(
    db0, "SELECT SUM(DISTINCT v) OVER () FROM adv_win",
  )
  assert_true(
    e_distinct.contains("DISTINCT is not supported for window functions"),
  )
  let e_min = r10_wa_query_err(db0, "SELECT MIN(v) OVER () FROM adv_win")
  assert_true(e_min.contains("Unsupported window function: MIN"))
  let e_max = r10_wa_query_err(db0, "SELECT MAX(v) OVER () FROM adv_win")
  assert_true(e_max.contains("Unsupported window function: MAX"))
  let e_rn_over = r10_wa_query_err(db0, "SELECT ROW_NUMBER() FROM adv_win")
  assert_true(e_rn_over.contains("ROW_NUMBER/RANK require an OVER clause"))
  let e_rn_arg = r10_wa_query_err(
    db0, "SELECT ROW_NUMBER(v) OVER () FROM adv_win",
  )
  assert_true(e_rn_arg.contains("ROW_NUMBER/RANK take no arguments"))
  let e_gb_col = r10_wa_query_err(
    db0, "SELECT grp, SUM(v) OVER (PARTITION BY grp) FROM adv_win GROUP BY grp",
  )
  assert_true(
    e_gb_col.contains("must appear in GROUP BY or inside an aggregate function"),
  )
  let e_gb_col2 = r10_wa_query_err(
    db0, "SELECT grp, SUM(v) OVER () FROM adv_win GROUP BY grp",
  )
  assert_true(
    e_gb_col2.contains(
      "must appear in GROUP BY or inside an aggregate function",
    ),
  )
}

///|
test "Round 10: window queries bit-exact O0..O8" {
  let (db0, db7) = r10_wa_setup()
  let queries = [
    "SELECT id, grp, k, SUM(v) OVER (PARTITION BY grp ORDER BY k ASC) AS s FROM adv_win ORDER BY id ASC",
    "SELECT id, grp, SUM(v) OVER (PARTITION BY grp) AS s FROM adv_win ORDER BY id ASC",
    "SELECT id, SUM(v) OVER () AS total FROM adv_win ORDER BY id ASC", "SELECT id, grp, AVG(v) OVER (PARTITION BY grp ORDER BY k ASC) AS a FROM adv_win ORDER BY id ASC",
    "SELECT id, grp, COUNT(*) OVER (PARTITION BY grp) AS c_all, COUNT(v) OVER (PARTITION BY grp) AS c_v FROM adv_win ORDER BY id ASC",
    "SELECT id, grp, COUNT(*) OVER (PARTITION BY grp ORDER BY k ASC) AS c FROM adv_win ORDER BY id ASC",
    "SELECT id, grp, SUM(v) OVER (PARTITION BY grp ORDER BY k ASC) AS s FROM adv_win WHERE id <= 3 ORDER BY id ASC",
    "SELECT id, grp, SUM(v + 1) OVER (PARTITION BY grp) AS s, AVG(f) OVER (PARTITION BY grp) AS af FROM adv_win ORDER BY id ASC",
    "SELECT id, grp, SUM(v) OVER (PARTITION BY grp ORDER BY k DESC) AS s FROM adv_win ORDER BY id ASC",
    "SELECT id, SUM(v) OVER (ORDER BY k DESC, id ASC) AS s FROM adv_win ORDER BY id ASC",
    "SELECT id, grp, k, SUM(v) OVER (PARTITION BY grp ORDER BY k ASC) AS s FROM adv_win_null ORDER BY id ASC",
    "SELECT id, grp, k, SUM(v) OVER (PARTITION BY grp ORDER BY k DESC) AS s FROM adv_win_null ORDER BY id ASC",
    "SELECT id, COUNT(*) OVER (PARTITION BY grp ORDER BY k ASC) AS c FROM adv_win_null ORDER BY id ASC",
    "SELECT grp, SUM(v) OVER (PARTITION BY grp) AS s, AVG(v) OVER (PARTITION BY grp) AS a, COUNT(v) OVER (PARTITION BY grp) AS cv, COUNT(*) OVER (PARTITION BY grp) AS ca FROM adv_all_null ORDER BY grp ASC, ca ASC",
    "SELECT id, SUM(v) OVER () AS s FROM adv_empty ORDER BY id ASC", "SELECT id, ROW_NUMBER() OVER (ORDER BY id ASC) AS rn FROM adv_win ORDER BY id DESC LIMIT 3 OFFSET 1",
    "SELECT grp, SUM(v) AS sv, RANK() OVER (ORDER BY SUM(v) DESC) AS rk FROM adv_win GROUP BY grp ORDER BY rk ASC, COALESCE(grp, 'zzz') ASC",
    "SELECT id, grp, k, rn FROM (SELECT id, grp, k, ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k DESC, id ASC) AS rn FROM adv_win) t WHERE rn <= 2 ORDER BY COALESCE(grp, 'zzz') ASC, rn ASC",
    "SELECT a.id, SUM(a.v) OVER (PARTITION BY a.grp) AS s FROM adv_win a JOIN adv_win b ON a.id = b.id ORDER BY a.id ASC",
    "WITH w AS (SELECT id, grp, v FROM adv_win) SELECT id, SUM(v) OVER (PARTITION BY grp) AS s FROM w ORDER BY id ASC",
    "SELECT DISTINCT grp, SUM(v) OVER (PARTITION BY grp) AS s FROM adv_win ORDER BY grp ASC",
    "SELECT grp, COUNT(*) AS c, SUM(v) AS sv, SUM(SUM(v)) OVER () AS grand, AVG(SUM(v)) OVER () AS avg_sv FROM adv_win GROUP BY grp ORDER BY COALESCE(grp, 'zzz') ASC",
    "SELECT id, SUM(v) OVER (PARTITION BY grp) AS s FROM adv_win ORDER BY s DESC, id ASC",
    "SELECT id FROM adv_win ORDER BY SUM(v) OVER (PARTITION BY grp) DESC, id ASC",
    "SELECT id, SUM(v) OVER (PARTITION BY grp) AS s FROM adv_win ORDER BY 2 DESC, 1 ASC",
    "SELECT id, SUM(v) OVER (PARTITION BY grp, k) AS s FROM adv_win ORDER BY id ASC",
    "SELECT id, ROW_NUMBER() OVER () AS rn FROM adv_win ORDER BY id ASC", "SELECT id, RANK() OVER (PARTITION BY grp) AS rk FROM adv_win ORDER BY id ASC",
    "SELECT DISTINCT SUM(v) OVER () AS s FROM adv_win", "SELECT grp, SUM(v) AS sv FROM adv_win GROUP BY grp ORDER BY SUM(SUM(v)) OVER () DESC, COALESCE(grp, 'zzz') ASC",
    "SELECT id, s FROM (SELECT id, grp, SUM(v) OVER (PARTITION BY grp) AS s FROM adv_win) t WHERE id <= 2 ORDER BY id ASC",
    "SELECT id, s FROM (SELECT id, grp, SUM(v) OVER (PARTITION BY grp) AS s FROM adv_win) t WHERE s > 100 ORDER BY id ASC",
    "SELECT id, SUM(v) OVER () AS s FROM adv_win WHERE id <= 2 UNION ALL SELECT id, SUM(v) OVER () AS s FROM adv_win WHERE id >= 7 ORDER BY id ASC",
    "SELECT id FROM adv_win a WHERE EXISTS (SELECT SUM(b.v) OVER () FROM adv_win b) ORDER BY id ASC",
    "SELECT id FROM adv_win a WHERE NOT EXISTS (SELECT SUM(b.v) OVER () FROM adv_empty b) ORDER BY id ASC",
    "SELECT *, SUM(v) OVER (PARTITION BY grp) AS s FROM adv_win ORDER BY id ASC",
    "SELECT id, SUM(v) OVER (PARTITION BY grp) AS s, COUNT(*) OVER (ORDER BY id ASC) AS c FROM adv_win ORDER BY id ASC",
    "SELECT grp, SUM(v) AS sv, RANK() OVER (ORDER BY SUM(v) DESC) AS rk FROM adv_win GROUP BY grp HAVING COUNT(*) >= 3 ORDER BY rk ASC, COALESCE(grp, 'zzz') ASC",
    "SELECT grp, SUM(v) AS sv, SUM(SUM(v)) OVER (ORDER BY SUM(v) ASC) AS cum FROM adv_win GROUP BY grp ORDER BY COALESCE(grp, 'zzz') ASC",
    "SELECT id, COUNT(v) OVER (PARTITION BY grp ORDER BY k ASC) AS c FROM adv_win ORDER BY id ASC",
    "SELECT id, SUM(f) OVER (PARTITION BY grp) AS sf FROM adv_win ORDER BY id ASC",
    "SELECT id, SUM(v * 2) OVER (PARTITION BY grp) AS s FROM adv_win ORDER BY id ASC",
    "SELECT id, COUNT(*) OVER () AS c FROM adv_empty GROUP BY id",
  ]
  for q in queries {
    let _ = r10_wa_assert_all_levels(db0, db7, q, ordered=true)
  }
  // Unordered query: multiset equivalence across all levels.
  let _ = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, SUM(v) OVER (PARTITION BY grp) AS s FROM adv_win",
    ordered=false,
  )
}

///|
test "Round 10: ROW_NUMBER and RANK partition/order/ties/NULL ordering" {
  let (db0, db7) = r10_wa_setup()

  // A118: ROW_NUMBER partition + full order.
  let r118 = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, grp, ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k ASC, id ASC) AS rn FROM adv_win ORDER BY id ASC",
    ordered=true,
  )
  let exp118 = [1, 2, 3, 4, 1, 2, 1, 2]
  for i in 0..<8 {
    assert_eq(r10_wa_int(r118.rows[i][2]), exp118[i])
  }

  // A119: RANK ties and gaps.
  let r119 = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, grp, k, RANK() OVER (PARTITION BY grp ORDER BY k ASC) AS rk FROM adv_win ORDER BY id ASC",
    ordered=true,
  )
  let exp119 = [1, 1, 3, 4, 1, 2, 1, 2]
  for i in 0..<8 {
    assert_eq(r10_wa_int(r119.rows[i][3]), exp119[i])
  }

  // A120: RANK global nullable key (ASC NULLS LAST).
  let r120 = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, grp, RANK() OVER (ORDER BY grp ASC) AS rk FROM adv_win ORDER BY id ASC",
    ordered=true,
  )
  let exp120 = [1, 1, 1, 1, 5, 5, 7, 7]
  for i in 0..<8 {
    assert_eq(r10_wa_int(r120.rows[i][2]), exp120[i])
  }

  // A127: ROW_NUMBER DESC + tie-breaker.
  let r127 = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, grp, ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k DESC, id ASC) AS rn FROM adv_win ORDER BY id ASC",
    ordered=true,
  )
  let exp127 = [3, 4, 2, 1, 2, 1, 2, 1]
  for i in 0..<8 {
    assert_eq(r10_wa_int(r127.rows[i][2]), exp127[i])
  }

  // A128: nullable ORDER BY ASC (NULLS LAST).
  let r128 = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, grp, k, ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k ASC, id ASC) AS rn FROM adv_win_null ORDER BY id ASC",
    ordered=true,
  )
  let exp128 = [1, 3, 2, 4, 1]
  for i in 0..<5 {
    assert_eq(r10_wa_int(r128.rows[i][3]), exp128[i])
  }

  // A129: nullable ORDER BY DESC + RANK (NULLS FIRST).
  let r129 = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, grp, k, RANK() OVER (PARTITION BY grp ORDER BY k DESC) AS rk FROM adv_win_null ORDER BY id ASC",
    ordered=true,
  )
  let exp129 = [4, 1, 3, 1, 1]
  for i in 0..<5 {
    assert_eq(r10_wa_int(r129.rows[i][3]), exp129[i])
  }

  // ROW_NUMBER() OVER () follows input order; RANK() OVER () / PARTITION BY are all 1.
  let r_rn_empty_over = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, ROW_NUMBER() OVER () AS rn FROM adv_win ORDER BY id ASC",
    ordered=true,
  )
  for i in 0..<8 {
    assert_eq(r10_wa_int(r_rn_empty_over.rows[i][1]), i + 1)
  }
  let r_rank_empty_over = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, RANK() OVER () AS rk FROM adv_win ORDER BY id ASC",
    ordered=true,
  )
  for i in 0..<8 {
    assert_eq(r10_wa_int(r_rank_empty_over.rows[i][1]), 1)
  }
  let r_rank_part = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, grp, RANK() OVER (PARTITION BY grp) AS rk FROM adv_win ORDER BY id ASC",
    ordered=true,
  )
  for i in 0..<8 {
    assert_eq(r10_wa_int(r_rank_part.rows[i][2]), 1)
  }
}

///|
test "Round 10: window predicate barrier, set-op branches, SELECT *, multiple specs and dedup" {
  let (db0, db7) = r10_wa_setup()

  // Predicate above window must NOT be pushed below the window (id <= 2 still sees A sum 15).
  let r_barrier = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, s FROM (SELECT id, grp, SUM(v) OVER (PARTITION BY grp) AS s FROM adv_win) t WHERE id <= 2 ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r_barrier.rows.length(), 2)
  assert_eq(r10_wa_int(r_barrier.rows[0][1]), 15)
  assert_eq(r10_wa_int(r_barrier.rows[1][1]), 15)

  // Predicate on window output.
  let r_win_pred = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, s FROM (SELECT id, grp, SUM(v) OVER (PARTITION BY grp) AS s FROM adv_win) t WHERE s > 100 ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r_win_pred.rows.length(), 2)
  assert_eq(r10_wa_int(r_win_pred.rows[0][0]), 5)
  assert_eq(r10_wa_int(r_win_pred.rows[0][1]), 300)
  assert_eq(r10_wa_int(r_win_pred.rows[1][0]), 6)
  assert_eq(r10_wa_int(r_win_pred.rows[1][1]), 300)

  // Window inside UNION ALL branches.
  let r_setop = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, SUM(v) OVER () AS s FROM adv_win WHERE id <= 2 UNION ALL SELECT id, SUM(v) OVER () AS s FROM adv_win WHERE id >= 7 ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r_setop.rows.length(), 4)
  assert_eq(r10_wa_int(r_setop.rows[0][0]), 1)
  assert_eq(r10_wa_int(r_setop.rows[0][1]), 12)
  assert_eq(r10_wa_int(r_setop.rows[1][0]), 2)
  assert_eq(r10_wa_int(r_setop.rows[1][1]), 12)
  assert_eq(r10_wa_int(r_setop.rows[2][0]), 7)
  assert_eq(r10_wa_int(r_setop.rows[2][1]), 3)
  assert_eq(r10_wa_int(r_setop.rows[3][0]), 8)
  assert_eq(r10_wa_int(r_setop.rows[3][1]), 3)

  // SELECT * + window.
  let r_star = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT *, SUM(v) OVER (PARTITION BY grp) AS s FROM adv_win ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r_star.rows.length(), 8)
  assert_eq(r_star.rows[0].length(), 6)
  assert_eq(r10_wa_int(r_star.rows[0][0]), 1)
  assert_eq(r_star.rows[0][1].format(), "A")
  assert_eq(r10_wa_int(r_star.rows[0][5]), 15)
  assert_eq(r10_wa_int(r_star.rows[4][0]), 5)
  assert_eq(r10_wa_int(r_star.rows[4][5]), 300)
  assert_eq(r10_wa_int(r_star.rows[6][0]), 7)
  r10_wa_assert_null(r_star.rows[6][1])
  assert_eq(r10_wa_int(r_star.rows[6][5]), 3)

  // Multiple window specs.
  let r_multi_spec = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, SUM(v) OVER (PARTITION BY grp) AS s, COUNT(*) OVER (ORDER BY id ASC) AS c FROM adv_win ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r_multi_spec.rows.length(), 8)
  for i in 0..<8 {
    assert_eq(r10_wa_int(r_multi_spec.rows[i][2]), i + 1)
  }
  let plan_multi = db0.explain(
    "SELECT id, SUM(v) OVER (PARTITION BY grp) AS s, COUNT(*) OVER (ORDER BY id ASC) AS c FROM adv_win",
    level=O0_Baseline,
  )
  assert_true(plan_multi.contains("Window(specs=2)"))
  assert_true(plan_multi.contains("WindowExec(specs=2)"))

  // Deduplication of identical window expressions in SELECT and ORDER BY.
  let r_dedup = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, SUM(v) OVER (PARTITION BY grp) AS s FROM adv_win ORDER BY SUM(v) OVER (PARTITION BY grp) DESC, id ASC",
    ordered=true,
  )
  let exp_dedup = [5, 6, 1, 2, 3, 4, 7, 8]
  for i in 0..<8 {
    assert_eq(r10_wa_int(r_dedup.rows[i][0]), exp_dedup[i])
  }
  let plan_dedup = db0.explain(
    "SELECT id, SUM(v) OVER (PARTITION BY grp) AS s FROM adv_win ORDER BY SUM(v) OVER (PARTITION BY grp) DESC, id ASC",
    level=O0_Baseline,
  )
  assert_true(plan_dedup.contains("Window(specs=1)"))

  // EXISTS / NOT EXISTS subqueries containing windows.
  let r_exists = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id FROM adv_win a WHERE EXISTS (SELECT SUM(b.v) OVER () FROM adv_win b) ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r_exists.rows.length(), 8)
  let r_not_exists = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id FROM adv_win a WHERE NOT EXISTS (SELECT SUM(b.v) OVER () FROM adv_empty b) ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r_not_exists.rows.length(), 8)

  // HAVING filters groups before window computation.
  let r_having = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT grp, SUM(v) AS sv, RANK() OVER (ORDER BY SUM(v) DESC) AS rk FROM adv_win GROUP BY grp HAVING COUNT(*) >= 3 ORDER BY rk ASC, COALESCE(grp, 'zzz') ASC",
    ordered=true,
  )
  assert_eq(r_having.rows.length(), 1)
  assert_eq(r_having.rows[0][0].format(), "A")
  assert_eq(r10_wa_int(r_having.rows[0][1]), 15)
  assert_eq(r10_wa_int(r_having.rows[0][2]), 1)

  // Window only in ORDER BY of a GROUP BY query.
  let r_gb_order = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT grp, SUM(v) AS sv FROM adv_win GROUP BY grp ORDER BY RANK() OVER (ORDER BY SUM(v) DESC) ASC, COALESCE(grp, 'zzz') ASC",
    ordered=true,
  )
  assert_eq(r_gb_order.rows.length(), 3)
  assert_eq(r_gb_order.rows[0][0].format(), "B")
  assert_eq(r10_wa_int(r_gb_order.rows[0][1]), 300)
  assert_eq(r_gb_order.rows[1][0].format(), "A")
  assert_eq(r10_wa_int(r_gb_order.rows[1][1]), 15)
  r10_wa_assert_null(r_gb_order.rows[2][0])
  assert_eq(r10_wa_int(r_gb_order.rows[2][1]), 3)

  // Cumulative window over aggregate with ORDER BY aggregate.
  let r_gb_cum = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT grp, SUM(v) AS sv, SUM(SUM(v)) OVER (ORDER BY SUM(v) ASC) AS cum FROM adv_win GROUP BY grp ORDER BY COALESCE(grp, 'zzz') ASC",
    ordered=true,
  )
  assert_eq(r_gb_cum.rows.length(), 3)
  assert_eq(r10_wa_int(r_gb_cum.rows[0][2]), 18)
  assert_eq(r10_wa_int(r_gb_cum.rows[1][2]), 318)
  assert_eq(r10_wa_int(r_gb_cum.rows[2][2]), 3)

  // COUNT(v) cumulative ignores NULL; SUM(f) float; expression argument v * 2.
  let r_cnt_v = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, COUNT(v) OVER (PARTITION BY grp ORDER BY k ASC) AS c FROM adv_win ORDER BY id ASC",
    ordered=true,
  )
  let exp_cnt_v = [2, 2, 3, 3, 1, 2, 1, 2]
  for i in 0..<8 {
    assert_eq(r10_wa_int(r_cnt_v.rows[i][1]), exp_cnt_v[i])
  }
  let r_sum_f = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, SUM(f) OVER (PARTITION BY grp) AS sf FROM adv_win ORDER BY id ASC",
    ordered=true,
  )
  for i in 0..<4 {
    r10_wa_assert_float(r_sum_f.rows[i][1], 8.0)
  }
  for i in 4..<6 {
    r10_wa_assert_float(r_sum_f.rows[i][1], 10.0)
  }
  for i in 6..<8 {
    r10_wa_assert_float(r_sum_f.rows[i][1], -0.5)
  }
  let r_expr2 = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, SUM(v * 2) OVER (PARTITION BY grp) AS s FROM adv_win ORDER BY id ASC",
    ordered=true,
  )
  for i in 0..<4 {
    assert_eq(r10_wa_int(r_expr2.rows[i][1]), 30)
  }
  for i in 4..<6 {
    assert_eq(r10_wa_int(r_expr2.rows[i][1]), 600)
  }
  for i in 6..<8 {
    assert_eq(r10_wa_int(r_expr2.rows[i][1]), 6)
  }

  // Empty input with GROUP BY + window yields 0 rows.
  let r_empty_gb = r10_wa_assert_all_levels(
    db0,
    db7,
    "SELECT id, COUNT(*) OVER () AS c FROM adv_empty GROUP BY id",
    ordered=true,
  )
  assert_eq(r_empty_gb.rows.length(), 0)
}
