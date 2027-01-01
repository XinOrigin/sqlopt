///|
/// Round 10 (`R10-W1-05` — Window Functions `ROW_NUMBER` / `RANK` + Window Framework):
/// 1. Parser/AST: `OVER (PARTITION BY ... ORDER BY ...)`, `ROW_NUMBER()` / `RANK()`,
///    `SUM` / `AVG` / `COUNT` / `COUNT(*)` OVER, canonical `Expr::format`, and exact
///    malformed-form diagnostics.
/// 2. Binder: placement restrictions (WHERE / JOIN ON / GROUP BY / HAVING), rejection
///    of window + GROUP BY/aggregates and nested windows, window deduplication, and
///    `LWindow` placement below `LSort` / `LProject` / `LDistinct` / `LLimit`.
/// 3. Execution: partition/order/ties/stable tie-break semantics, NULL partition and
///    NULL ordering (`ASC NULLS LAST` / `DESC NULLS FIRST`), empty input, default
///    RANGE frame peers for aggregates, and `EXPLAIN` labels.
/// 4. Bit-exact `O0_Baseline === O1 === ... === O8_CompiledPipeline` equivalence.

///|
fn r10w_as_int(v : @types.Value) -> Int32 {
  match v {
    Int(i) => i
    _ => abort("Expected Int value")
  }
}

///|
fn r10w_as_float(v : @types.Value) -> Double {
  match v {
    Float(f) => f
    Int(i) => i.to_double()
    _ => abort("Expected numeric value")
  }
}

///|
fn r10w_setup() -> @sqlopt.Database raise {
  let db = @sqlopt.Database::new(level=O0_Baseline)
  let script =
    #|CREATE TABLE adv_win (id INT NOT NULL, grp TEXT, k INT, v INT, f FLOAT);
    #|INSERT INTO adv_win VALUES
    #|  (1, 'A', 10, 5, 1.5),
    #|  (2, 'A', 10, 7, 2.5),
    #|  (3, 'A', 20, 3, 4.0),
    #|  (4, 'A', 30, NULL, NULL),
    #|  (5, 'B', 10, 100, 10.0),
    #|  (6, 'B', 20, 200, 20.0),
    #|  (7, NULL, 10, 1, 0.5),
    #|  (8, NULL, 20, 2, 1.5);
    #|CREATE TABLE adv_win_null (id INT NOT NULL, grp TEXT, k INT);
    #|INSERT INTO adv_win_null VALUES
    #|  (1, 'A', 10),
    #|  (2, 'A', NULL),
    #|  (3, 'A', 20),
    #|  (4, 'A', NULL),
    #|  (5, 'B', 10);
    #|CREATE TABLE adv_empty (id INT NOT NULL, v INT, label TEXT);
    #|CREATE TABLE adv_grp (grp TEXT, label TEXT);
    #|INSERT INTO adv_grp VALUES ('A', 'Alpha'), ('B', 'Beta'), (NULL, 'NullGrp');
    #|ANALYZE;
  let _ = db.exec_script(script)
  db
}

///|
fn r10w_assert_equiv_all(
  db : @sqlopt.Database,
  sql_text : String,
  ordered~ : Bool,
) -> @types.QueryResult raise {
  let r0 = db.query_with_level(sql_text, @plan.OptLevel::O0_Baseline)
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
    let rl = db.query_with_level(sql_text, lv)
    assert_true(@types.results_equiv(r0, rl, ordered~))
  }
  r0
}

///|
fn r10w_parse_err(sql_text : String) -> String {
  try {
    let _ = @sql.parse_select_sql(sql_text)
    ""
  } catch {
    e => e.message()
  }
}

///|
fn r10w_query_err(db : @sqlopt.Database, sql_text : String) -> String {
  try {
    let _ = db.query_with_level(sql_text, @plan.OptLevel::O0_Baseline)
    ""
  } catch {
    e => e.message()
  }
}

///|
fn r10w_first_proj_expr(sql_text : String) -> @sql.Expr raise {
  let sel = @sql.parse_select_sql(sql_text)
  match sel.projections[0] {
    @sql.ExprItem(expr~, ..) => expr
    _ => fail("Expected ExprItem projection")
  }
}

///|
test "Round 10: parser accepts ROW_NUMBER/RANK/SUM/AVG/COUNT OVER and rejects malformed forms" {
  let rn = r10w_first_proj_expr(
    "SELECT ROW_NUMBER() OVER (PARTITION BY grp ORDER BY v ASC) AS rn FROM t",
  )
  assert_eq(rn.format(), "ROW_NUMBER() OVER (PARTITION BY grp ORDER BY v ASC)")
  match rn {
    @sql.Window(func~, arg~, partition_by~, order_by~, frame~) => {
      assert_true(frame is None)
      assert_true(func == @sql.WindowFunc::RowNumber)
      assert_true(arg is None)
      assert_eq(partition_by.length(), 1)
      assert_eq(order_by.length(), 1)
      assert_true(order_by[0].asc)
    }
    _ => fail("Expected Window expression")
  }

  let rk = r10w_first_proj_expr("SELECT RANK() OVER () AS rk FROM t")
  assert_eq(rk.format(), "RANK() OVER ()")
  match rk {
    @sql.Window(func~, ..) => assert_true(func == @sql.WindowFunc::Rank)
    _ => fail("Expected Window expression")
  }

  let sum_w = r10w_first_proj_expr(
    "SELECT SUM(v) OVER (ORDER BY v DESC) AS s FROM t",
  )
  assert_eq(sum_w.format(), "SUM(v) OVER (ORDER BY v DESC)")
  match sum_w {
    @sql.Window(func~, arg~, order_by~, ..) => {
      assert_true(func == @sql.WindowFunc::Sum)
      assert_true(arg is Some(_))
      assert_eq(order_by.length(), 1)
      assert_true(!order_by[0].asc)
    }
    _ => fail("Expected Window expression")
  }

  let avg_w = r10w_first_proj_expr(
    "SELECT AVG(v) OVER (PARTITION BY grp) AS a FROM t",
  )
  assert_eq(avg_w.format(), "AVG(v) OVER (PARTITION BY grp)")
  match avg_w {
    @sql.Window(func~, ..) => assert_true(func == @sql.WindowFunc::Avg)
    _ => fail("Expected Window expression")
  }

  let cnt_star = r10w_first_proj_expr("SELECT COUNT(*) OVER () AS c FROM t")
  assert_eq(cnt_star.format(), "COUNT(*) OVER ()")
  match cnt_star {
    @sql.Window(func~, arg~, ..) => {
      assert_true(func == @sql.WindowFunc::CountStar)
      assert_true(arg is None)
    }
    _ => fail("Expected Window expression")
  }

  let cnt_col = r10w_first_proj_expr(
    "SELECT COUNT(v) OVER (PARTITION BY grp ORDER BY v) AS c FROM t",
  )
  assert_eq(cnt_col.format(), "COUNT(v) OVER (PARTITION BY grp ORDER BY v ASC)")
  match cnt_col {
    @sql.Window(func~, ..) => assert_true(func == @sql.WindowFunc::Count)
    _ => fail("Expected Window expression")
  }

  // `over` / `partition` / `rank` / `row_number` remain usable as column names.
  let cols = @sql.parse_select_sql(
    "SELECT over, partition, rank, row_number FROM t",
  )
  assert_eq(cols.projections.length(), 4)

  // Exact malformed-form diagnostics.
  assert_eq(
    r10w_parse_err("SELECT ROW_NUMBER() FROM t"),
    "ParseError: ROW_NUMBER/RANK require an OVER clause",
  )
  assert_eq(
    r10w_parse_err("SELECT RANK() FROM t"),
    "ParseError: ROW_NUMBER/RANK require an OVER clause",
  )
  assert_eq(
    r10w_parse_err("SELECT ROW_NUMBER(x) OVER () FROM t"),
    "ParseError: ROW_NUMBER/RANK take no arguments",
  )
  assert_eq(
    r10w_parse_err("SELECT RANK(x) OVER () FROM t"),
    "ParseError: ROW_NUMBER/RANK take no arguments",
  )
  assert_eq(
    r10w_parse_err("SELECT SUM(DISTINCT v) OVER () FROM t"),
    "ParseError: DISTINCT is not supported for window functions",
  )
  assert_eq(
    r10w_parse_err("SELECT MIN(v) OVER () FROM t"),
    "ParseError: Unsupported window function: MIN",
  )
  assert_eq(
    r10w_parse_err("SELECT MAX(v) OVER () FROM t"),
    "ParseError: Unsupported window function: MAX",
  )
  assert_eq(
    r10w_parse_err("SELECT ROW_NUMBER() OVER (PARTITION x) FROM t"),
    "ParseError: Expected keyword BY after PARTITION",
  )
  assert_eq(
    r10w_parse_err("SELECT ROW_NUMBER() OVER (foo) FROM t"),
    "ParseError: Expected keyword PARTITION or ORDER in OVER clause",
  )
  assert_eq(
    r10w_parse_err("SELECT ROW_NUMBER() OVER (PARTITION BY x foo) FROM t"),
    "ParseError: Expected keyword PARTITION or ORDER in OVER clause",
  )
  assert_eq(
    r10w_parse_err("SELECT ROW_NUMBER() OVER (PARTITION BY x"),
    "ParseError: Expected ')'",
  )
  assert_eq(
    r10w_parse_err("SELECT ROW_NUMBER() OVER (ORDER BY x"),
    "ParseError: Expected ')'",
  )
  assert_eq(
    r10w_parse_err("SELECT ROW_NUMBER() OVER FROM t"),
    "ParseError: Expected '('",
  )
}

///|
test "Round 10: ROW_NUMBER and RANK partition/order/ties/empty partition semantics" {
  let db = r10w_setup()

  // A118: ROW_NUMBER partition + full order.
  let q118 =
    #|SELECT id, grp, ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k ASC, id ASC) AS rn
    #|FROM adv_win ORDER BY id ASC
  let r118 = r10w_assert_equiv_all(db, q118, ordered=true)
  assert_eq(r118.rows.length(), 8)
  let rn118 = [1, 2, 3, 4, 1, 2, 1, 2]
  for i in 0..<8 {
    assert_eq(r10w_as_int(r118.rows[i][2]), rn118[i])
  }

  // A119: RANK ties share rank and next rank jumps.
  let q119 =
    #|SELECT id, grp, k, RANK() OVER (PARTITION BY grp ORDER BY k ASC) AS rk
    #|FROM adv_win ORDER BY id ASC
  let r119 = r10w_assert_equiv_all(db, q119, ordered=true)
  assert_eq(r119.rows.length(), 8)
  let rk119 = [1, 1, 3, 4, 1, 2, 1, 2]
  for i in 0..<8 {
    assert_eq(r10w_as_int(r119.rows[i][3]), rk119[i])
  }

  // A127: ROW_NUMBER DESC + unique tie-breaker.
  let q127 =
    #|SELECT id, grp, ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k DESC, id ASC) AS rn
    #|FROM adv_win ORDER BY id ASC
  let r127 = r10w_assert_equiv_all(db, q127, ordered=true)
  let rn127 = [3, 4, 2, 1, 2, 1, 2, 1]
  for i in 0..<8 {
    assert_eq(r10w_as_int(r127.rows[i][2]), rn127[i])
  }

  // ROW_NUMBER() OVER () with no partition/order is 1..n in input order.
  let q_rn_all =
    #|SELECT id, ROW_NUMBER() OVER () AS rn FROM adv_win ORDER BY id ASC
  let r_rn_all = r10w_assert_equiv_all(db, q_rn_all, ordered=true)
  for i in 0..<8 {
    assert_eq(r10w_as_int(r_rn_all.rows[i][1]), i + 1)
  }

  // RANK() OVER () and RANK() OVER (PARTITION BY grp) are all 1.
  let q_rk_all = "SELECT id, RANK() OVER () AS rk FROM adv_win ORDER BY id ASC"
  let r_rk_all = r10w_assert_equiv_all(db, q_rk_all, ordered=true)
  for i in 0..<8 {
    assert_eq(r10w_as_int(r_rk_all.rows[i][1]), 1)
  }
  let q_rk_part =
    #|SELECT id, RANK() OVER (PARTITION BY grp) AS rk FROM adv_win ORDER BY id ASC
  let r_rk_part = r10w_assert_equiv_all(db, q_rk_part, ordered=true)
  for i in 0..<8 {
    assert_eq(r10w_as_int(r_rk_part.rows[i][1]), 1)
  }

  // Stable tie-break on duplicate keys without an explicit id tie-breaker.
  let q_stable =
    #|SELECT id, ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k DESC) AS rn
    #|FROM adv_win ORDER BY id ASC
  let r_stable = r10w_assert_equiv_all(db, q_stable, ordered=true)
  let rn_stable = [3, 4, 2, 1, 2, 1, 2, 1]
  for i in 0..<8 {
    assert_eq(r10w_as_int(r_stable.rows[i][1]), rn_stable[i])
  }

  // Window without FROM produces exactly one row.
  let q_no_from = "SELECT ROW_NUMBER() OVER () AS rn, RANK() OVER () AS rk"
  let r_no_from = r10w_assert_equiv_all(db, q_no_from, ordered=false)
  assert_eq(r_no_from.rows.length(), 1)
  assert_eq(r10w_as_int(r_no_from.rows[0][0]), 1)
  assert_eq(r10w_as_int(r_no_from.rows[0][1]), 1)
}

///|
test "Round 10: SUM/AVG/COUNT OVER default frame (whole partition vs RANGE peers)" {
  let db = r10w_setup()

  // A121: SUM default RANGE frame includes peers.
  let q121 =
    #|SELECT id, grp, k, SUM(v) OVER (PARTITION BY grp ORDER BY k ASC) AS s
    #|FROM adv_win ORDER BY id ASC
  let r121 = r10w_assert_equiv_all(db, q121, ordered=true)
  let s121 = [12, 12, 15, 15, 100, 300, 1, 3]
  for i in 0..<8 {
    assert_eq(r10w_as_int(r121.rows[i][3]), s121[i])
  }

  // A122: SUM whole partition when ORDER BY is absent.
  let q122 =
    #|SELECT id, grp, SUM(v) OVER (PARTITION BY grp) AS s
    #|FROM adv_win ORDER BY id ASC
  let r122 = r10w_assert_equiv_all(db, q122, ordered=true)
  let s122 = [15, 15, 15, 15, 300, 300, 3, 3]
  for i in 0..<8 {
    assert_eq(r10w_as_int(r122.rows[i][2]), s122[i])
  }

  // A123: SUM OVER () over the entire result set.
  let q123 = "SELECT id, SUM(v) OVER () AS total FROM adv_win ORDER BY id ASC"
  let r123 = r10w_assert_equiv_all(db, q123, ordered=true)
  for i in 0..<8 {
    assert_eq(r10w_as_int(r123.rows[i][1]), 318)
  }

  // A124: AVG cumulative with NULLs ignored.
  let q124 =
    #|SELECT id, grp, AVG(v) OVER (PARTITION BY grp ORDER BY k ASC) AS a
    #|FROM adv_win ORDER BY id ASC
  let r124 = r10w_assert_equiv_all(db, q124, ordered=true)
  let a124 = [6.0, 6.0, 5.0, 5.0, 100.0, 150.0, 1.0, 1.5]
  for i in 0..<8 {
    let got = r10w_as_float(r124.rows[i][2])
    assert_true((got - a124[i]).abs() <= 1.0e-9)
  }

  // A125: COUNT(*) counts NULL rows; COUNT(v) ignores NULLs.
  let q125 =
    #|SELECT id, grp,
    #|  COUNT(*) OVER (PARTITION BY grp) AS c_all,
    #|  COUNT(v) OVER (PARTITION BY grp) AS c_v
    #|FROM adv_win ORDER BY id ASC
  let r125 = r10w_assert_equiv_all(db, q125, ordered=true)
  let c_all = [4, 4, 4, 4, 2, 2, 2, 2]
  let c_v = [3, 3, 3, 3, 2, 2, 2, 2]
  for i in 0..<8 {
    assert_eq(r10w_as_int(r125.rows[i][2]), c_all[i])
    assert_eq(r10w_as_int(r125.rows[i][3]), c_v[i])
  }

  // A126: COUNT(*) cumulative RANGE peers.
  let q126 =
    #|SELECT id, grp, COUNT(*) OVER (PARTITION BY grp ORDER BY k ASC) AS c
    #|FROM adv_win ORDER BY id ASC
  let r126 = r10w_assert_equiv_all(db, q126, ordered=true)
  let c126 = [2, 2, 3, 4, 1, 2, 1, 2]
  for i in 0..<8 {
    assert_eq(r10w_as_int(r126.rows[i][2]), c126[i])
  }

  // A130: WHERE filters rows before window computation.
  let q130 =
    #|SELECT id, grp, SUM(v) OVER (PARTITION BY grp ORDER BY k ASC) AS s
    #|FROM adv_win WHERE id <= 3 ORDER BY id ASC
  let r130 = r10w_assert_equiv_all(db, q130, ordered=true)
  assert_eq(r130.rows.length(), 3)
  assert_eq(r10w_as_int(r130.rows[0][2]), 12)
  assert_eq(r10w_as_int(r130.rows[1][2]), 12)
  assert_eq(r10w_as_int(r130.rows[2][2]), 15)

  // A135: expression argument + float AVG.
  let q135 =
    #|SELECT id, grp,
    #|  SUM(v + 1) OVER (PARTITION BY grp) AS s,
    #|  AVG(f) OVER (PARTITION BY grp) AS af
    #|FROM adv_win ORDER BY id ASC
  let r135 = r10w_assert_equiv_all(db, q135, ordered=true)
  let s135 = [18, 18, 18, 18, 302, 302, 5, 5]
  let af135 = [8.0 / 3.0, 8.0 / 3.0, 8.0 / 3.0, 8.0 / 3.0, 15.0, 15.0, 1.0, 1.0]
  for i in 0..<8 {
    assert_eq(r10w_as_int(r135.rows[i][2]), s135[i])
    let got = r10w_as_float(r135.rows[i][3])
    assert_true((got - af135[i]).abs() <= 1.0e-9)
  }

  // DESC cumulative frame: peers at k=20 and k=10 still share frame values.
  let q_desc =
    #|SELECT id, SUM(v) OVER (ORDER BY k DESC) AS s FROM adv_win ORDER BY id ASC
  let r_desc = r10w_assert_equiv_all(db, q_desc, ordered=true)
  let s_desc = [318, 318, 205, 0, 318, 205, 318, 205]
  for i in 0..<8 {
    match r_desc.rows[i][1] {
      Null => assert_eq(s_desc[i], 0)
      Int(v) => assert_eq(v, s_desc[i])
      _ => fail("Expected Int or Null SUM result")
    }
  }
}

///|
test "Round 10: window functions with NULLs, empty tables, duplicate keys and DESC ordering" {
  let db = r10w_setup()

  // A120: global RANK with nullable group key (ASC NULLS LAST).
  let q120 =
    #|SELECT id, grp, RANK() OVER (ORDER BY grp ASC) AS rk
    #|FROM adv_win ORDER BY id ASC
  let r120 = r10w_assert_equiv_all(db, q120, ordered=true)
  let rk120 = [1, 1, 1, 1, 5, 5, 7, 7]
  for i in 0..<8 {
    assert_eq(r10w_as_int(r120.rows[i][2]), rk120[i])
  }

  // A128: nullable window ORDER BY ASC (NULLS LAST).
  let q128 =
    #|SELECT id, grp, k, ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k ASC, id ASC) AS rn
    #|FROM adv_win_null ORDER BY id ASC
  let r128 = r10w_assert_equiv_all(db, q128, ordered=true)
  assert_eq(r128.rows.length(), 5)
  let rn128 = [1, 3, 2, 4, 1]
  for i in 0..<5 {
    assert_eq(r10w_as_int(r128.rows[i][3]), rn128[i])
  }

  // A129: nullable window ORDER BY DESC (NULLS FIRST) + RANK.
  let q129 =
    #|SELECT id, grp, k, RANK() OVER (PARTITION BY grp ORDER BY k DESC) AS rk
    #|FROM adv_win_null ORDER BY id ASC
  let r129 = r10w_assert_equiv_all(db, q129, ordered=true)
  let rk129 = [4, 1, 3, 1, 1]
  for i in 0..<5 {
    assert_eq(r10w_as_int(r129.rows[i][3]), rk129[i])
  }

  // A134: empty input produces 0 rows (not a single aggregate row).
  let q134 =
    #|SELECT id, ROW_NUMBER() OVER (ORDER BY id) AS rn
    #|FROM adv_empty ORDER BY id ASC
  let r134 = r10w_assert_equiv_all(db, q134, ordered=true)
  assert_eq(r134.rows.length(), 0)
  assert_eq(r134.columns.length(), 2)
  assert_eq(r134.columns[0], "id")
  assert_eq(r134.columns[1], "rn")

  let q_empty_sum = "SELECT SUM(v) OVER () AS s FROM adv_empty"
  let r_empty_sum = r10w_assert_equiv_all(db, q_empty_sum, ordered=false)
  assert_eq(r_empty_sum.rows.length(), 0)

  let q_empty_cnt = "SELECT COUNT(*) OVER () AS c FROM adv_empty"
  let r_empty_cnt = r10w_assert_equiv_all(db, q_empty_cnt, ordered=false)
  assert_eq(r_empty_cnt.rows.length(), 0)

  // Duplicate keys: ROW_NUMBER stable, RANK ties, cumulative SUM shares peers.
  let q_dup =
    #|SELECT id, grp, k,
    #|  ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k ASC) AS rn,
    #|  RANK() OVER (PARTITION BY grp ORDER BY k ASC) AS rk,
    #|  SUM(v) OVER (PARTITION BY grp ORDER BY k ASC) AS s
    #|FROM adv_win ORDER BY id ASC
  let r_dup = r10w_assert_equiv_all(db, q_dup, ordered=true)
  let rn_dup = [1, 2, 3, 4, 1, 2, 1, 2]
  let rk_dup = [1, 1, 3, 4, 1, 2, 1, 2]
  let s_dup = [12, 12, 15, 15, 100, 300, 1, 3]
  for i in 0..<8 {
    assert_eq(r10w_as_int(r_dup.rows[i][3]), rn_dup[i])
    assert_eq(r10w_as_int(r_dup.rows[i][4]), rk_dup[i])
    assert_eq(r10w_as_int(r_dup.rows[i][5]), s_dup[i])
  }

  // DESC ordering with NULLs: NULLS FIRST, stable tie-break within NULL peers.
  let q_desc_null =
    #|SELECT id, grp, k, ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k DESC) AS rn
    #|FROM adv_win_null ORDER BY id ASC
  let r_desc_null = r10w_assert_equiv_all(db, q_desc_null, ordered=true)
  let rn_desc_null = [4, 1, 3, 2, 1]
  for i in 0..<5 {
    assert_eq(r10w_as_int(r_desc_null.rows[i][3]), rn_desc_null[i])
  }

  // Multi-key ORDER BY grp ASC, k DESC (NULL grp last).
  let q_multi =
    #|SELECT id, ROW_NUMBER() OVER (ORDER BY grp ASC, k DESC) AS rn
    #|FROM adv_win ORDER BY id ASC
  let r_multi = r10w_assert_equiv_all(db, q_multi, ordered=true)
  let rn_multi = [3, 4, 2, 1, 6, 5, 8, 7]
  for i in 0..<8 {
    assert_eq(r10w_as_int(r_multi.rows[i][1]), rn_multi[i])
  }
}

///|
test "Round 10: window functions with WHERE, JOIN, CTE, derived tables, DISTINCT and LIMIT/OFFSET" {
  let db = r10w_setup()

  // WHERE before window.
  let q_where =
    #|SELECT id, ROW_NUMBER() OVER (ORDER BY id) AS rn
    #|FROM adv_win WHERE v IS NOT NULL ORDER BY id ASC
  let r_where = r10w_assert_equiv_all(db, q_where, ordered=true)
  assert_eq(r_where.rows.length(), 7)
  for i in 0..<7 {
    assert_eq(r10w_as_int(r_where.rows[i][1]), i + 1)
  }

  // JOIN + window.
  let q_join =
    #|SELECT w.id, g.label, ROW_NUMBER() OVER (PARTITION BY g.label ORDER BY w.id ASC) AS rn
    #|FROM adv_win w LEFT JOIN adv_grp g ON w.grp = g.grp
    #|ORDER BY w.id ASC
  let r_join = r10w_assert_equiv_all(db, q_join, ordered=true)
  assert_eq(r_join.rows.length(), 8)
  let rn_join = [1, 2, 3, 4, 1, 2, 1, 2]
  for i in 0..<8 {
    assert_eq(r10w_as_int(r_join.rows[i][2]), rn_join[i])
  }

  // CTE + window.
  let q_cte =
    #|WITH ranked AS (
    #|  SELECT id, grp, ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k DESC, id ASC) AS rn
    #|  FROM adv_win
    #|)
    #|SELECT id, grp, rn FROM ranked WHERE rn <= 2 ORDER BY id ASC
  let r_cte = r10w_assert_equiv_all(db, q_cte, ordered=true)
  assert_eq(r_cte.rows.length(), 6)
  let ids_cte = [3, 4, 5, 6, 7, 8]
  let rns_cte = [2, 1, 2, 1, 2, 1]
  for i in 0..<6 {
    assert_eq(r10w_as_int(r_cte.rows[i][0]), ids_cte[i])
    assert_eq(r10w_as_int(r_cte.rows[i][2]), rns_cte[i])
  }

  // A133: derived-table Top-N per group.
  let q133 =
    #|SELECT id, grp, k, rn FROM (
    #|  SELECT id, grp, k,
    #|    ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k DESC, id ASC) AS rn
    #|  FROM adv_win
    #|) t
    #|WHERE rn <= 2
    #|ORDER BY COALESCE(grp, 'zzz') ASC, rn ASC
  let r133 = r10w_assert_equiv_all(db, q133, ordered=true)
  assert_eq(r133.rows.length(), 6)
  let ids133 = [4, 3, 6, 5, 8, 7]
  let rns133 = [1, 2, 1, 2, 1, 2]
  for i in 0..<6 {
    assert_eq(r10w_as_int(r133.rows[i][0]), ids133[i])
    assert_eq(r10w_as_int(r133.rows[i][3]), rns133[i])
  }

  // DISTINCT after window computation.
  let q_distinct =
    #|SELECT DISTINCT grp, RANK() OVER (PARTITION BY grp ORDER BY k ASC) AS rk
    #|FROM adv_win ORDER BY grp ASC, rk ASC
  let r_distinct = r10w_assert_equiv_all(db, q_distinct, ordered=true)
  assert_eq(r_distinct.rows.length(), 7)

  // A131: window computed before outer ORDER BY / LIMIT / OFFSET.
  let q131 =
    #|SELECT id, ROW_NUMBER() OVER (ORDER BY id ASC) AS rn
    #|FROM adv_win ORDER BY id DESC LIMIT 3 OFFSET 1
  let r131 = r10w_assert_equiv_all(db, q131, ordered=true)
  assert_eq(r131.rows.length(), 3)
  let ids131 = [7, 6, 5]
  for i in 0..<3 {
    assert_eq(r10w_as_int(r131.rows[i][0]), ids131[i])
    assert_eq(r10w_as_int(r131.rows[i][1]), ids131[i])
  }

  // DISTINCT + LIMIT/OFFSET after window.
  let q_distinct_lim =
    #|SELECT DISTINCT grp, RANK() OVER (PARTITION BY grp ORDER BY k ASC) AS rk
    #|FROM adv_win ORDER BY grp ASC, rk ASC LIMIT 4 OFFSET 1
  let r_distinct_lim = r10w_assert_equiv_all(db, q_distinct_lim, ordered=true)
  assert_eq(r_distinct_lim.rows.length(), 4)
  assert_eq(r10w_as_int(r_distinct_lim.rows[0][1]), 3)
  assert_eq(r10w_as_int(r_distinct_lim.rows[1][1]), 4)
  assert_eq(r10w_as_int(r_distinct_lim.rows[2][1]), 1)
  assert_eq(r10w_as_int(r_distinct_lim.rows[3][1]), 2)

  // Set-operation branches containing windows.
  let q_setop =
    #|SELECT id, ROW_NUMBER() OVER (ORDER BY id) AS rn FROM adv_win WHERE id <= 2
    #|UNION ALL
    #|SELECT id, ROW_NUMBER() OVER (ORDER BY id) AS rn FROM adv_win WHERE id >= 7
    #|ORDER BY id ASC
  let r_setop = r10w_assert_equiv_all(db, q_setop, ordered=true)
  assert_eq(r_setop.rows.length(), 4)
  let ids_setop = [1, 2, 7, 8]
  let rns_setop = [1, 2, 1, 2]
  for i in 0..<4 {
    assert_eq(r10w_as_int(r_setop.rows[i][0]), ids_setop[i])
    assert_eq(r10w_as_int(r_setop.rows[i][1]), rns_setop[i])
  }

  // SELECT * + window.
  let q_star =
    #|SELECT *, ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k ASC, id ASC) AS rn
    #|FROM adv_win ORDER BY id ASC
  let r_star = r10w_assert_equiv_all(db, q_star, ordered=true)
  assert_eq(r_star.rows.length(), 8)
  assert_eq(r_star.columns.length(), 6)
  assert_eq(r_star.columns[5], "rn")
  let rn_star = [1, 2, 3, 4, 1, 2, 1, 2]
  for i in 0..<8 {
    assert_eq(r10w_as_int(r_star.rows[i][5]), rn_star[i])
  }

  // Outer filter above a derived table containing a window (pushdown barrier).
  let q_outer_filter =
    #|SELECT id, rn FROM (
    #|  SELECT id, ROW_NUMBER() OVER (ORDER BY id ASC) AS rn FROM adv_win
    #|) t WHERE id <= 3 ORDER BY id ASC
  let r_outer_filter = r10w_assert_equiv_all(db, q_outer_filter, ordered=true)
  assert_eq(r_outer_filter.rows.length(), 3)
  for i in 0..<3 {
    assert_eq(r10w_as_int(r_outer_filter.rows[i][0]), i + 1)
    assert_eq(r10w_as_int(r_outer_filter.rows[i][1]), i + 1)
  }

  // Window expression wrapped in arithmetic / COALESCE.
  let q_expr_wrap =
    #|SELECT id, ROW_NUMBER() OVER (ORDER BY id ASC) + 10 AS rn10,
    #|  COALESCE(RANK() OVER (ORDER BY k ASC), 0) AS rk
    #|FROM adv_win ORDER BY id ASC
  let r_expr_wrap = r10w_assert_equiv_all(db, q_expr_wrap, ordered=true)
  assert_eq(r_expr_wrap.rows.length(), 8)
  for i in 0..<8 {
    assert_eq(r10w_as_int(r_expr_wrap.rows[i][1]), i + 11)
  }
}

///|
test "Round 10: window functions in ORDER BY alias/direct expression and EXPLAIN labels" {
  let db = r10w_setup()

  // ORDER BY window alias.
  let q_alias =
    #|SELECT id, ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k ASC, id ASC) AS rn
    #|FROM adv_win ORDER BY rn DESC, id ASC
  let r_alias = r10w_assert_equiv_all(db, q_alias, ordered=true)
  assert_eq(r_alias.rows.length(), 8)
  let ids_alias = [4, 3, 2, 6, 8, 1, 5, 7]
  let rns_alias = [4, 3, 2, 2, 2, 1, 1, 1]
  for i in 0..<8 {
    assert_eq(r10w_as_int(r_alias.rows[i][0]), ids_alias[i])
    assert_eq(r10w_as_int(r_alias.rows[i][1]), rns_alias[i])
  }

  // ORDER BY direct window expression.
  let q_direct =
    #|SELECT id FROM adv_win
    #|ORDER BY ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k DESC, id ASC) ASC, id ASC
  let r_direct = r10w_assert_equiv_all(db, q_direct, ordered=true)
  assert_eq(r_direct.rows.length(), 8)
  let ids_direct = [4, 6, 8, 3, 5, 7, 1, 2]
  for i in 0..<8 {
    assert_eq(r10w_as_int(r_direct.rows[i][0]), ids_direct[i])
  }

  // ORDER BY ordinal referencing a window output column.
  let q_ordinal =
    #|SELECT id, ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k DESC, id ASC) AS rn
    #|FROM adv_win ORDER BY 2 ASC, 1 ASC
  let r_ordinal = r10w_assert_equiv_all(db, q_ordinal, ordered=true)
  assert_eq(r_ordinal.rows.length(), 8)
  let ids_ordinal = [4, 6, 8, 3, 5, 7, 1, 2]
  let rns_ordinal = [1, 1, 1, 2, 2, 2, 3, 4]
  for i in 0..<8 {
    assert_eq(r10w_as_int(r_ordinal.rows[i][0]), ids_ordinal[i])
    assert_eq(r10w_as_int(r_ordinal.rows[i][1]), rns_ordinal[i])
  }

  // Identical window in SELECT and ORDER BY is deduplicated to a single spec.
  let q_dedup =
    #|SELECT id, ROW_NUMBER() OVER (ORDER BY id ASC) AS rn
    #|FROM adv_win ORDER BY ROW_NUMBER() OVER (ORDER BY id ASC) DESC
  let r_dedup = r10w_assert_equiv_all(db, q_dedup, ordered=true)
  assert_eq(r_dedup.rows.length(), 8)
  for i in 0..<8 {
    assert_eq(r10w_as_int(r_dedup.rows[i][0]), 8 - i)
    assert_eq(r10w_as_int(r_dedup.rows[i][1]), 8 - i)
  }

  // EXPLAIN labels (logical + physical) at O0 and O7.
  let q_explain =
    #|SELECT id, ROW_NUMBER() OVER (ORDER BY id ASC) AS rn
    #|FROM adv_win ORDER BY id ASC
  let plan0 = db.explain(q_explain, level=@plan.OptLevel::O0_Baseline)
  assert_true(plan0.contains("Window(specs=1)"))
  assert_true(plan0.contains("WindowExec(specs=1)"))
  let plan7 = db.explain(q_explain, level=@plan.OptLevel::O7_HolisticFusion)
  assert_true(plan7.contains("Window(specs=1)"))
  assert_true(plan7.contains("WindowExec(specs=1)"))
  let plan_analyze = db.explain(
    q_explain,
    level=@plan.OptLevel::O0_Baseline,
    analyze=true,
  )
  assert_true(plan_analyze.contains("WindowExec(specs=1)"))
  assert_true(plan_analyze.contains("Execution Stats"))

  // Two distinct window specs.
  let q_two =
    #|SELECT id, ROW_NUMBER() OVER (ORDER BY id ASC) AS rn,
    #|  RANK() OVER (ORDER BY k ASC) AS rk
    #|FROM adv_win ORDER BY id ASC
  let plan_two = db.explain(q_two, level=@plan.OptLevel::O0_Baseline)
  assert_true(plan_two.contains("Window(specs=2)"))
  assert_true(plan_two.contains("WindowExec(specs=2)"))
  let _ = r10w_assert_equiv_all(db, q_two, ordered=true)
}

///|
test "Round 10: window function errors (WHERE/GROUP BY/aggregates/nested/DISTINCT/arity)" {
  let db = r10w_setup()
  let not_allowed = "BindError: Window functions are not allowed in WHERE, JOIN ON, GROUP BY, or HAVING"
  let nested = "BindError: Window functions cannot be nested"

  assert_eq(
    r10w_query_err(db, "SELECT id FROM adv_win WHERE ROW_NUMBER() OVER () = 1"),
    not_allowed,
  )
  assert_eq(
    r10w_query_err(
      db, "SELECT w.id FROM adv_win w JOIN adv_win w2 ON ROW_NUMBER() OVER () = 1",
    ),
    not_allowed,
  )
  assert_eq(
    r10w_query_err(db, "SELECT grp FROM adv_win GROUP BY ROW_NUMBER() OVER ()"),
    not_allowed,
  )
  assert_eq(
    r10w_query_err(
      db, "SELECT grp FROM adv_win GROUP BY grp HAVING ROW_NUMBER() OVER () > 1",
    ),
    not_allowed,
  )
  // A132: windows over GROUP BY aggregate results are supported.
  let gb_rn = db.query_with_level(
    "SELECT grp, ROW_NUMBER() OVER () AS rn FROM adv_win GROUP BY grp ORDER BY COALESCE(grp, 'zzz') ASC",
    @plan.OptLevel::O0_Baseline,
  )
  assert_eq(gb_rn.rows.length(), 3)
  assert_eq(r10w_as_int(gb_rn.rows[0][1]), 1)
  assert_eq(r10w_as_int(gb_rn.rows[2][1]), 3)
  let agg_rn = db.query_with_level(
    "SELECT SUM(v), ROW_NUMBER() OVER () AS rn FROM adv_win",
    @plan.OptLevel::O0_Baseline,
  )
  assert_eq(agg_rn.rows.length(), 1)
  assert_eq(r10w_as_int(agg_rn.rows[0][1]), 1)
  assert_eq(
    r10w_query_err(
      db, "SELECT ROW_NUMBER() OVER (ORDER BY ROW_NUMBER() OVER ()) FROM adv_win",
    ),
    nested,
  )
  assert_eq(
    r10w_query_err(
      db, "SELECT ROW_NUMBER() OVER (PARTITION BY RANK() OVER ()) FROM adv_win",
    ),
    nested,
  )
  let grand = db.query_with_level(
    "SELECT SUM(SUM(v)) OVER () AS grand FROM adv_win",
    @plan.OptLevel::O0_Baseline,
  )
  assert_eq(grand.rows.length(), 1)
  assert_eq(r10w_as_int(grand.rows[0][0]), 318)
  let ord_sum = db.query_with_level(
    "SELECT ROW_NUMBER() OVER (ORDER BY SUM(v)) AS rn FROM adv_win",
    @plan.OptLevel::O0_Baseline,
  )
  assert_eq(ord_sum.rows.length(), 1)
  assert_eq(r10w_as_int(ord_sum.rows[0][0]), 1)

  // Parser-level errors surfaced through the query API.
  assert_eq(
    r10w_query_err(db, "SELECT ROW_NUMBER() FROM adv_win"),
    "ParseError: ROW_NUMBER/RANK require an OVER clause",
  )
  assert_eq(
    r10w_query_err(db, "SELECT ROW_NUMBER(x) OVER () FROM adv_win"),
    "ParseError: ROW_NUMBER/RANK take no arguments",
  )
  assert_eq(
    r10w_query_err(db, "SELECT SUM(DISTINCT v) OVER () FROM adv_win"),
    "ParseError: DISTINCT is not supported for window functions",
  )
  assert_eq(
    r10w_query_err(db, "SELECT MIN(v) OVER () FROM adv_win"),
    "ParseError: Unsupported window function: MIN",
  )
}

///|
test "Round 10: window queries bit-exact O0..O8" {
  let db = r10w_setup()
  let queries : Array[(String, Bool)] = [
    (
      "SELECT id, grp, ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k ASC, id ASC) AS rn FROM adv_win ORDER BY id ASC",
      true,
    ),
    (
      "SELECT id, grp, k, RANK() OVER (PARTITION BY grp ORDER BY k ASC) AS rk FROM adv_win ORDER BY id ASC",
      true,
    ),
    (
      "SELECT id, grp, RANK() OVER (ORDER BY grp ASC) AS rk FROM adv_win ORDER BY id ASC",
      true,
    ),
    (
      "SELECT id, grp, k, SUM(v) OVER (PARTITION BY grp ORDER BY k ASC) AS s FROM adv_win ORDER BY id ASC",
      true,
    ),
    (
      "SELECT id, grp, SUM(v) OVER (PARTITION BY grp) AS s FROM adv_win ORDER BY id ASC",
      true,
    ),
    ("SELECT id, SUM(v) OVER () AS total FROM adv_win ORDER BY id ASC", true),
    (
      "SELECT id, grp, AVG(v) OVER (PARTITION BY grp ORDER BY k ASC) AS a FROM adv_win ORDER BY id ASC",
      true,
    ),
    (
      "SELECT id, grp, COUNT(*) OVER (PARTITION BY grp) AS c_all, COUNT(v) OVER (PARTITION BY grp) AS c_v FROM adv_win ORDER BY id ASC",
      true,
    ),
    (
      "SELECT id, grp, COUNT(*) OVER (PARTITION BY grp ORDER BY k ASC) AS c FROM adv_win ORDER BY id ASC",
      true,
    ),
    (
      "SELECT id, grp, ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k DESC, id ASC) AS rn FROM adv_win ORDER BY id ASC",
      true,
    ),
    (
      "SELECT id, grp, k, ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k ASC, id ASC) AS rn FROM adv_win_null ORDER BY id ASC",
      true,
    ),
    (
      "SELECT id, grp, k, RANK() OVER (PARTITION BY grp ORDER BY k DESC) AS rk FROM adv_win_null ORDER BY id ASC",
      true,
    ),
    (
      "SELECT id, grp, SUM(v) OVER (PARTITION BY grp ORDER BY k ASC) AS s FROM adv_win WHERE id <= 3 ORDER BY id ASC",
      true,
    ),
    (
      "SELECT id, ROW_NUMBER() OVER (ORDER BY id ASC) AS rn FROM adv_win ORDER BY id DESC LIMIT 3 OFFSET 1",
      true,
    ),
    (
      "SELECT id, grp, k, rn FROM (SELECT id, grp, k, ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k DESC, id ASC) AS rn FROM adv_win) t WHERE rn <= 2 ORDER BY COALESCE(grp, 'zzz') ASC, rn ASC",
      true,
    ),
    (
      "SELECT id, ROW_NUMBER() OVER (ORDER BY id) AS rn FROM adv_empty ORDER BY id ASC",
      true,
    ),
    (
      "SELECT id, grp, SUM(v + 1) OVER (PARTITION BY grp) AS s, AVG(f) OVER (PARTITION BY grp) AS af FROM adv_win ORDER BY id ASC",
      true,
    ),
    ("SELECT id, ROW_NUMBER() OVER () AS rn FROM adv_win ORDER BY id ASC", true),
    ("SELECT id, RANK() OVER () AS rk FROM adv_win ORDER BY id ASC", true),
    (
      "SELECT id, RANK() OVER (PARTITION BY grp) AS rk FROM adv_win ORDER BY id ASC",
      true,
    ),
    (
      "SELECT id, ROW_NUMBER() OVER (ORDER BY grp ASC, k DESC) AS rn FROM adv_win ORDER BY id ASC",
      true,
    ),
    (
      "SELECT DISTINCT grp, RANK() OVER (PARTITION BY grp ORDER BY k ASC) AS rk FROM adv_win ORDER BY grp ASC, rk ASC",
      true,
    ),
    (
      "WITH ranked AS (SELECT id, grp, ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k DESC, id ASC) AS rn FROM adv_win) SELECT id, grp, rn FROM ranked WHERE rn <= 2 ORDER BY id ASC",
      true,
    ),
    (
      "SELECT w.id, g.label, ROW_NUMBER() OVER (PARTITION BY g.label ORDER BY w.id ASC) AS rn FROM adv_win w LEFT JOIN adv_grp g ON w.grp = g.grp ORDER BY w.id ASC",
      true,
    ),
    (
      "SELECT id, ROW_NUMBER() OVER (ORDER BY id) AS rn FROM adv_win WHERE id <= 2 UNION ALL SELECT id, ROW_NUMBER() OVER (ORDER BY id) AS rn FROM adv_win WHERE id >= 7 ORDER BY id ASC",
      true,
    ),
    (
      "SELECT id, ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k ASC, id ASC) AS rn FROM adv_win ORDER BY rn DESC, id ASC",
      true,
    ),
    (
      "SELECT id FROM adv_win ORDER BY ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k DESC, id ASC) ASC, id ASC",
      true,
    ),
    (
      "SELECT id, ROW_NUMBER() OVER (PARTITION BY grp ORDER BY k DESC, id ASC) AS rn FROM adv_win ORDER BY 2 ASC, 1 ASC",
      true,
    ),
    (
      "SELECT id, ROW_NUMBER() OVER (ORDER BY id ASC) AS rn FROM adv_win ORDER BY ROW_NUMBER() OVER (ORDER BY id ASC) DESC",
      true,
    ),
    ("SELECT SUM(v) OVER () AS s FROM adv_empty", false),
    ("SELECT COUNT(*) OVER () AS c FROM adv_empty", false),
  ]
  for pair in queries {
    let (sql_text, ordered) = pair
    let _ = r10w_assert_equiv_all(db, sql_text, ordered~)
  }
}
