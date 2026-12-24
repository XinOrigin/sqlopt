///|
/// Round 10 (`R10-W2-01` / `R10-1` — IN-list hash set):
/// - Literal IN-lists with >= 8 items compile to hash-set probes in filter/join
///   predicate contexts (`O5`/`O6` `FastColPred::InSet`, `O7`/`O8` `BPInSet`).
/// - Small lists (< 8), non-literal lists, projections, and TNull/heterogeneous
///   columns keep linear `PInList` evaluation.
/// - Exact ANSI 3-valued semantics for NULL/NaN/incompatible literals, duplicate
///   dedup, cross-type numeric equality, and `O0..O8` result equivalence.

///|
fn r10_inlist_all_levels(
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
fn r10_inlist_query_err(
  db : @sqlopt.Database,
  sql_text : String,
  level : @plan.OptLevel,
) -> String {
  try {
    let _ = db.query_with_level(sql_text, level)
    ""
  } catch {
    e => e.message()
  }
}

///|
fn r10_inlist_setup() -> @sqlopt.Database raise {
  let db = @sqlopt.Database::new(level=O0_Baseline)
  let script =
    #|CREATE TABLE adv_emp (e_id INT NOT NULL, d_id INT);
    #|INSERT INTO adv_emp VALUES
    #|  (101, 1), (102, 2), (103, 1), (104, 2), (105, 4), (106, NULL);
    #|CREATE TABLE adv_nums (n_id INT NOT NULL, f FLOAT);
    #|INSERT INTO adv_nums VALUES
    #|  (1, -3.5), (2, 1.5), (3, NULL), (4, 0.0), (5, 2.5),
    #|  (6, -1.0), (7, 3.0), (8, NULL), (9, 20.0), (10, 7.5);
    #|CREATE TABLE adv_strings (s_id INT NOT NULL, code TEXT);
    #|INSERT INTO adv_strings VALUES
    #|  (1, ''), (2, 'A'), (3, 'B'), (4, 'b'), (5, 'a'),
    #|  (6, '10'), (7, '2'), (8, NULL);
    #|CREATE TABLE adv_bool (id INT NOT NULL, flag BOOL);
    #|INSERT INTO adv_bool VALUES
    #|  (1, true), (2, false), (3, NULL), (4, true), (5, false);
    #|CREATE TABLE adv_cross (id INT NOT NULL, fi FLOAT);
    #|INSERT INTO adv_cross VALUES
    #|  (1, 1.0), (2, 2.0), (3, 3.5), (4, NULL), (5, 5.0);
    #|CREATE TABLE adv_tri (id INT NOT NULL, x INT);
    #|INSERT INTO adv_tri VALUES (1, 1), (2, 2), (3, NULL);
    #|CREATE TABLE adv_nan (x FLOAT);
    #|CREATE TABLE adv_empty_in (x INT);
    #|INSERT INTO adv_empty_in VALUES (1), (2), (NULL);
    #|ANALYZE;
  let _ = db.exec_script(script)
  let nan_tbl = match db.catalog.get_table("adv_nan") {
    Some(t) => t
    None => abort("missing adv_nan")
  }
  let nan_rows : Array[@types.Value] = [
    Float(1.0),
    Float(2.0),
    Float(0.0 / 0.0),
    Null,
    Float(3.0),
    Float(9.0),
  ]
  for v in nan_rows {
    nan_tbl.insert_row([v])
  }
  db
}

///|
test "Round 10: IN-list threshold boundary 7 vs 8 and basic IN/NOT IN" {
  let db = r10_inlist_setup()
  let q7 = "SELECT n_id FROM adv_nums WHERE n_id IN (1, 2, 3, 4, 5, 6, 7) ORDER BY n_id ASC"
  let r7 = r10_inlist_all_levels(db, q7, ordered=true)
  assert_eq(r7.rows.length(), 7)
  let q8 = "SELECT n_id FROM adv_nums WHERE n_id IN (1, 2, 3, 4, 5, 6, 7, 8) ORDER BY n_id ASC"
  let r8 = r10_inlist_all_levels(db, q8, ordered=true)
  assert_eq(r8.rows.length(), 8)
  let q7n = "SELECT n_id FROM adv_nums WHERE n_id NOT IN (1, 2, 3, 4, 5, 6, 7) ORDER BY n_id ASC"
  let r7n = r10_inlist_all_levels(db, q7n, ordered=true)
  assert_eq(r7n.rows.length(), 3)
  let q8n = "SELECT n_id FROM adv_nums WHERE n_id NOT IN (1, 2, 3, 4, 5, 6, 7, 8) ORDER BY n_id ASC"
  let r8n = r10_inlist_all_levels(db, q8n, ordered=true)
  assert_eq(r8n.rows.length(), 2)
  assert_true(@types.value_equiv(r8n.rows[0][0], Int(9)))
  assert_true(@types.value_equiv(r8n.rows[1][0], Int(10)))
}

///|
test "Round 10: IN-list NULL 3VL filter and projection" {
  let db = r10_inlist_setup()
  let q_case =
    #|SELECT e_id,
    #|  CASE
    #|    WHEN d_id IN (1, 2, 3, 5, 6, 7, 8, NULL) THEN 'T'
    #|    WHEN NOT (d_id IN (1, 2, 3, 5, 6, 7, 8, NULL)) THEN 'F'
    #|    ELSE 'U'
    #|  END AS tri
    #|FROM adv_emp ORDER BY e_id ASC
  let rc = r10_inlist_all_levels(db, q_case, ordered=true)
  assert_eq(rc.rows.length(), 6)
  for i in 0..<4 {
    assert_true(@types.value_equiv(rc.rows[i][1], Str("T")))
  }
  assert_true(@types.value_equiv(rc.rows[4][1], Str("U")))
  assert_true(@types.value_equiv(rc.rows[5][1], Str("U")))
  let q_notin = "SELECT e_id FROM adv_emp WHERE d_id NOT IN (1, 2, 3, 5, 6, 7, 8, NULL) ORDER BY e_id ASC"
  let rn = r10_inlist_all_levels(db, q_notin, ordered=true)
  assert_eq(rn.rows.length(), 0)
  let q_proj = "SELECT id, x IN (1, NULL) AS a, x NOT IN (1, NULL) AS b FROM adv_tri ORDER BY id ASC"
  let rp = r10_inlist_all_levels(db, q_proj, ordered=true)
  assert_eq(rp.rows.length(), 3)
  assert_true(@types.value_equiv(rp.rows[0][1], Bool(true)))
  assert_true(@types.value_equiv(rp.rows[0][2], Bool(false)))
  assert_true(rp.rows[1][1] is Null)
  assert_true(rp.rows[1][2] is Null)
  assert_true(rp.rows[2][1] is Null)
  assert_true(rp.rows[2][2] is Null)
}

///|
test "Round 10: large IN-list 128 elements with duplicates and negatives" {
  let db = r10_inlist_setup()
  let sb = StringBuilder()
  sb.write_string("SELECT n_id FROM adv_nums WHERE n_id IN (")
  for i in 1..<129 {
    if i > 1 {
      sb.write_string(", ")
    }
    sb.write_string(i.to_string())
  }
  sb.write_string(", -1, 1, 2) ORDER BY n_id ASC")
  let r = r10_inlist_all_levels(db, sb.to_string(), ordered=true)
  assert_eq(r.rows.length(), 10)
  for i in 0..<10 {
    assert_true(@types.value_equiv(r.rows[i][0], Int(i + 1)))
  }
}

///|
test "Round 10: TEXT IN-list case sensitivity, duplicates, empty string" {
  let db = r10_inlist_setup()
  let q = "SELECT s_id, code FROM adv_strings WHERE code IN ('A', 'a', '10', '2', 'A', '') ORDER BY s_id ASC"
  let r = r10_inlist_all_levels(db, q, ordered=true)
  assert_eq(r.rows.length(), 5)
  let expected = [1, 2, 5, 6, 7]
  for i in 0..<5 {
    assert_true(@types.value_equiv(r.rows[i][0], Int(expected[i])))
  }
  let q8 = "SELECT s_id FROM adv_strings WHERE code IN ('A', 'a', '10', '2', 'A', '', 'ZZZ', 'YYY') ORDER BY s_id ASC"
  let r8 = r10_inlist_all_levels(db, q8, ordered=true)
  assert_eq(r8.rows.length(), 5)
  let q8n = "SELECT s_id FROM adv_strings WHERE code NOT IN ('A', 'a', '10', '2', 'A', '', 'ZZZ', 'YYY') ORDER BY s_id ASC"
  let r8n = r10_inlist_all_levels(db, q8n, ordered=true)
  assert_eq(r8n.rows.length(), 2)
  assert_true(@types.value_equiv(r8n.rows[0][0], Int(3)))
  assert_true(@types.value_equiv(r8n.rows[1][0], Int(4)))
}

///|
test "Round 10: FLOAT IN-list equality and duplicates" {
  let db = r10_inlist_setup()
  let q = "SELECT n_id, f FROM adv_nums WHERE f IN (-3.5, 0.0, 20.0, 0.0) ORDER BY n_id ASC"
  let r = r10_inlist_all_levels(db, q, ordered=true)
  assert_eq(r.rows.length(), 3)
  let expected = [1, 4, 9]
  for i in 0..<3 {
    assert_true(@types.value_equiv(r.rows[i][0], Int(expected[i])))
  }
  let q8 = "SELECT n_id FROM adv_nums WHERE f IN (-3.5, 0.0, 20.0, 0.0, 1.5, 2.5, 3.0, 7.5) ORDER BY n_id ASC"
  let r8 = r10_inlist_all_levels(db, q8, ordered=true)
  assert_eq(r8.rows.length(), 7)
  let q8n = "SELECT n_id FROM adv_nums WHERE f NOT IN (-3.5, 0.0, 20.0, 0.0, 1.5, 2.5, 3.0, 7.5) ORDER BY n_id ASC"
  let r8n = r10_inlist_all_levels(db, q8n, ordered=true)
  assert_eq(r8n.rows.length(), 1)
  assert_true(@types.value_equiv(r8n.rows[0][0], Int(6)))
}

///|
test "Round 10: cross-type numeric IN-list and value_hash consistency" {
  let db = r10_inlist_setup()
  assert_eq(@types.value_hash(Int(5)), @types.value_hash(Float(5.0)))
  let q_int = "SELECT n_id FROM adv_nums WHERE n_id IN (1.0, 2.5, 3, 4.5, 5.5, 6, 7.0, 8.5) ORDER BY n_id ASC"
  let ri = r10_inlist_all_levels(db, q_int, ordered=true)
  assert_eq(ri.rows.length(), 4)
  let expected = [1, 3, 6, 7]
  for i in 0..<4 {
    assert_true(@types.value_equiv(ri.rows[i][0], Int(expected[i])))
  }
  let q_flt = "SELECT id FROM adv_cross WHERE fi IN (1, 2, 3, 4, 5, 6, 7, 8) ORDER BY id ASC"
  let rf = r10_inlist_all_levels(db, q_flt, ordered=true)
  assert_eq(rf.rows.length(), 3)
  assert_true(@types.value_equiv(rf.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(rf.rows[1][0], Int(2)))
  assert_true(@types.value_equiv(rf.rows[2][0], Int(5)))
  let q_flt2 = "SELECT id FROM adv_cross WHERE fi IN (1.0, 2.5, 3.5, 4.0, 5.0, 6.0, 7.0, 8.0) ORDER BY id ASC"
  let rf2 = r10_inlist_all_levels(db, q_flt2, ordered=true)
  assert_eq(rf2.rows.length(), 3)
  assert_true(@types.value_equiv(rf2.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(rf2.rows[1][0], Int(3)))
  assert_true(@types.value_equiv(rf2.rows[2][0], Int(5)))
  let q_int_n = "SELECT n_id FROM adv_nums WHERE n_id NOT IN (1.0, 2.5, 3, 4.5, 5.5, 6, 7.0, 8.5) ORDER BY n_id ASC"
  let rin = r10_inlist_all_levels(db, q_int_n, ordered=true)
  assert_eq(rin.rows.length(), 6)
  let expected_n = [2, 4, 5, 8, 9, 10]
  for i in 0..<6 {
    assert_true(@types.value_equiv(rin.rows[i][0], Int(expected_n[i])))
  }
}

///|
test "Round 10: incompatible literal types yield UNKNOWN (never FALSE)" {
  let db = r10_inlist_setup()
  let q_int = "SELECT n_id FROM adv_nums WHERE n_id IN ('a', 'b', 'c', 'd', 'e', 'f', 'g', 'h') ORDER BY n_id ASC"
  let r = r10_inlist_all_levels(db, q_int, ordered=true)
  assert_eq(r.rows.length(), 0)
  let q_int_n = "SELECT n_id FROM adv_nums WHERE n_id NOT IN ('a', 'b', 'c', 'd', 'e', 'f', 'g', 'h') ORDER BY n_id ASC"
  let rn = r10_inlist_all_levels(db, q_int_n, ordered=true)
  assert_eq(rn.rows.length(), 0)
  let q_proj = "SELECT n_id, n_id IN ('a', 'b', 'c', 'd', 'e', 'f', 'g', 'h') AS p FROM adv_nums ORDER BY n_id ASC"
  let rp = r10_inlist_all_levels(db, q_proj, ordered=true)
  assert_eq(rp.rows.length(), 10)
  for row in rp.rows {
    assert_true(row[1] is Null)
  }
  let q_str = "SELECT s_id FROM adv_strings WHERE code IN (1, 2, 3, 4, 5, 6, 7, 8) ORDER BY s_id ASC"
  let rs = r10_inlist_all_levels(db, q_str, ordered=true)
  assert_eq(rs.rows.length(), 0)
  let q_str_n = "SELECT s_id FROM adv_strings WHERE code NOT IN (1, 2, 3, 4, 5, 6, 7, 8) ORDER BY s_id ASC"
  let rsn = r10_inlist_all_levels(db, q_str_n, ordered=true)
  assert_eq(rsn.rows.length(), 0)
  let q_bool = "SELECT id FROM adv_bool WHERE flag IN (1, 2, 3, 4, 5, 6, 7, 8) ORDER BY id ASC"
  let rb = r10_inlist_all_levels(db, q_bool, ordered=true)
  assert_eq(rb.rows.length(), 0)
}

///|
test "Round 10: duplicate literals, single-element folding, and empty IN-list" {
  let db = r10_inlist_setup()
  let q_dup = "SELECT n_id FROM adv_nums WHERE n_id IN (1, 1, 1, 1, 1, 1, 1, 1) ORDER BY n_id ASC"
  let rd = r10_inlist_all_levels(db, q_dup, ordered=true)
  assert_eq(rd.rows.length(), 1)
  assert_true(@types.value_equiv(rd.rows[0][0], Int(1)))
  let q_one = "SELECT n_id FROM adv_nums WHERE n_id IN (1) ORDER BY n_id ASC"
  let r1 = r10_inlist_all_levels(db, q_one, ordered=true)
  assert_eq(r1.rows.length(), 1)
  let q_one_n = "SELECT n_id FROM adv_nums WHERE n_id NOT IN (1) ORDER BY n_id ASC"
  let r1n = r10_inlist_all_levels(db, q_one_n, ordered=true)
  assert_eq(r1n.rows.length(), 9)
  let zc = @plan.PlanCost::zero()
  let scan_row = @plan.PhysicalPlan::PSeqScan(
    table_name="adv_empty_in",
    table_alias="adv_empty_in",
    col_indices=[0],
    pushed_preds=[PInList(expr=PSlot(0), negated=false, list=[])],
    scan_range=None,
    use_columnar=false,
    cost=zc,
  )
  let r_empty = @exec.execute_physical(scan_row, ["x"], db.catalog)
  assert_eq(r_empty.rows.length(), 0)
  let scan_col = @plan.PhysicalPlan::PSeqScan(
    table_name="adv_empty_in",
    table_alias="adv_empty_in",
    col_indices=[0],
    pushed_preds=[PInList(expr=PSlot(0), negated=false, list=[])],
    scan_range=None,
    use_columnar=true,
    cost=zc,
  )
  let r_empty_col = @exec.execute_physical(scan_col, ["x"], db.catalog)
  assert_eq(r_empty_col.rows.length(), 0)
  let scan_not = @plan.PhysicalPlan::PSeqScan(
    table_name="adv_empty_in",
    table_alias="adv_empty_in",
    col_indices=[0],
    pushed_preds=[PInList(expr=PSlot(0), negated=true, list=[])],
    scan_range=None,
    use_columnar=true,
    cost=zc,
  )
  let r_empty_not = @exec.execute_physical(scan_not, ["x"], db.catalog)
  assert_eq(r_empty_not.rows.length(), 2)
  let agg_plan = @plan.PhysicalPlan::PHashAggregate(
    input=scan_col,
    group_exprs=[],
    aggs=[{ func: @sql.AggFunc::CountStar, distinct: false, arg: None, }],
    cost=zc,
  )
  let prog = @plan.compile_holistic_program(agg_plan)
  assert_true(prog is Some(_))
  let tier7 = @plan.PhysicalPlan::PVectorTier(
    tier=7,
    input=agg_plan,
    cost=zc,
    prog~,
  )
  let tier8 = @plan.PhysicalPlan::PVectorTier(
    tier=8,
    input=agg_plan,
    cost=zc,
    prog~,
  )
  let r7 = @exec.execute_physical(tier7, ["cnt"], db.catalog)
  let r8 = @exec.execute_physical(tier8, ["cnt"], db.catalog)
  assert_true(@types.results_equiv(r7, r8, ordered=false))
  assert_true(@types.value_equiv(r7.rows[0][0], Int(0)))
}

///|
test "Round 10: non-literal IN-list falls back to linear evaluation" {
  let db = r10_inlist_setup()
  let q_expr = "SELECT n_id FROM adv_nums WHERE n_id IN (1, 2, 3, 4, 5, 6, 7, n_id + 1) ORDER BY n_id ASC"
  let r = r10_inlist_all_levels(db, q_expr, ordered=true)
  assert_eq(r.rows.length(), 7)
  let q_div0 = "SELECT n_id FROM adv_nums WHERE n_id IN (1, 2, 3, 4, 5, 6, 7, 1 / 0) ORDER BY n_id ASC"
  for
    lv in [
      @plan.OptLevel::O0_Baseline,
      O5_Vectorized,
      O7_HolisticFusion,
      O8_CompiledPipeline,
    ] {
    let msg = r10_inlist_query_err(db, q_div0, lv)
    assert_true(msg.contains("Division by zero"))
  }
  let q_div0_agg = "SELECT COUNT(*) FROM adv_nums WHERE n_id IN (1, 2, 3, 4, 5, 6, 7, 1 / 0)"
  for
    lv in [@plan.OptLevel::O0_Baseline, O7_HolisticFusion, O8_CompiledPipeline] {
    let msg = r10_inlist_query_err(db, q_div0_agg, lv)
    assert_true(msg.contains("Division by zero"))
  }
}

///|
test "Round 10: projection IN-list keeps exact False/Null values" {
  let db = r10_inlist_setup()
  let q_in = "SELECT id, x IN (1, NULL, 3, 4, 5, 6, 7, 8) AS p FROM adv_tri ORDER BY id ASC"
  let r = r10_inlist_all_levels(db, q_in, ordered=true)
  assert_eq(r.rows.length(), 3)
  assert_true(@types.value_equiv(r.rows[0][1], Bool(true)))
  assert_true(r.rows[1][1] is Null)
  assert_true(r.rows[2][1] is Null)
  let q_not = "SELECT id, x NOT IN (1, NULL, 3, 4, 5, 6, 7, 8) AS p FROM adv_tri ORDER BY id ASC"
  let rn = r10_inlist_all_levels(db, q_not, ordered=true)
  assert_eq(rn.rows.length(), 3)
  assert_true(@types.value_equiv(rn.rows[0][1], Bool(false)))
  assert_true(rn.rows[1][1] is Null)
  assert_true(rn.rows[2][1] is Null)
}

///|
test "Round 10: NOT (x IN ...) and NOT (x NOT IN ...) double negation" {
  let db = r10_inlist_setup()
  let q1 = "SELECT n_id FROM adv_nums WHERE NOT (n_id IN (1, 2, 3, 4, 5, 6, 7, 8)) ORDER BY n_id ASC"
  let r1 = r10_inlist_all_levels(db, q1, ordered=true)
  assert_eq(r1.rows.length(), 2)
  assert_true(@types.value_equiv(r1.rows[0][0], Int(9)))
  assert_true(@types.value_equiv(r1.rows[1][0], Int(10)))
  let q2 = "SELECT n_id FROM adv_nums WHERE NOT (n_id NOT IN (1, 2, 3, 4, 5, 6, 7, 8)) ORDER BY n_id ASC"
  let r2 = r10_inlist_all_levels(db, q2, ordered=true)
  assert_eq(r2.rows.length(), 8)
}

///|
test "Round 10: NaN literal and NaN column value semantics" {
  let db = r10_inlist_setup()
  let zc = @plan.PlanCost::zero()
  let nan = 0.0 / 0.0
  let list_nan : Array[@plan.PExpr] = [
    PLit(Float(1.0)),
    PLit(Float(2.0)),
    PLit(Float(3.0)),
    PLit(Float(4.0)),
    PLit(Float(5.0)),
    PLit(Float(6.0)),
    PLit(Float(7.0)),
    PLit(Float(nan)),
  ]
  let scan_row = @plan.PhysicalPlan::PSeqScan(
    table_name="adv_nan",
    table_alias="adv_nan",
    col_indices=[0],
    pushed_preds=[PInList(expr=PSlot(0), negated=false, list=list_nan)],
    scan_range=None,
    use_columnar=false,
    cost=zc,
  )
  let scan_col = @plan.PhysicalPlan::PSeqScan(
    table_name="adv_nan",
    table_alias="adv_nan",
    col_indices=[0],
    pushed_preds=[PInList(expr=PSlot(0), negated=false, list=list_nan)],
    scan_range=None,
    use_columnar=true,
    cost=zc,
  )
  let r_row = @exec.execute_physical(scan_row, ["x"], db.catalog)
  let r_col = @exec.execute_physical(scan_col, ["x"], db.catalog)
  assert_true(@types.results_equiv(r_row, r_col, ordered=false))
  assert_eq(r_col.rows.length(), 3)
  let scan_not = @plan.PhysicalPlan::PSeqScan(
    table_name="adv_nan",
    table_alias="adv_nan",
    col_indices=[0],
    pushed_preds=[PInList(expr=PSlot(0), negated=true, list=list_nan)],
    scan_range=None,
    use_columnar=true,
    cost=zc,
  )
  let r_not = @exec.execute_physical(scan_not, ["x"], db.catalog)
  assert_eq(r_not.rows.length(), 0)
  let list_norm : Array[@plan.PExpr] = [
    PLit(Float(1.0)),
    PLit(Float(2.0)),
    PLit(Float(3.0)),
    PLit(Float(4.0)),
    PLit(Float(5.0)),
    PLit(Float(6.0)),
    PLit(Float(7.0)),
    PLit(Float(8.0)),
  ]
  let scan_norm = @plan.PhysicalPlan::PSeqScan(
    table_name="adv_nan",
    table_alias="adv_nan",
    col_indices=[0],
    pushed_preds=[PInList(expr=PSlot(0), negated=false, list=list_norm)],
    scan_range=None,
    use_columnar=true,
    cost=zc,
  )
  let r_norm = @exec.execute_physical(scan_norm, ["x"], db.catalog)
  assert_eq(r_norm.rows.length(), 3)
  let scan_norm_not = @plan.PhysicalPlan::PSeqScan(
    table_name="adv_nan",
    table_alias="adv_nan",
    col_indices=[0],
    pushed_preds=[PInList(expr=PSlot(0), negated=true, list=list_norm)],
    scan_range=None,
    use_columnar=true,
    cost=zc,
  )
  let r_norm_not = @exec.execute_physical(scan_norm_not, ["x"], db.catalog)
  assert_eq(r_norm_not.rows.length(), 1)
  assert_true(@types.value_equiv(r_norm_not.rows[0][0], Float(9.0)))
  let list_both : Array[@plan.PExpr] = [
    PLit(Float(1.0)),
    PLit(Float(2.0)),
    PLit(Float(3.0)),
    PLit(Float(4.0)),
    PLit(Float(5.0)),
    PLit(Float(6.0)),
    PLit(Null),
    PLit(Float(nan)),
  ]
  let scan_both = @plan.PhysicalPlan::PSeqScan(
    table_name="adv_nan",
    table_alias="adv_nan",
    col_indices=[0],
    pushed_preds=[PInList(expr=PSlot(0), negated=false, list=list_both)],
    scan_range=None,
    use_columnar=true,
    cost=zc,
  )
  let r_both = @exec.execute_physical(scan_both, ["x"], db.catalog)
  assert_eq(r_both.rows.length(), 3)
  let scan_both_not = @plan.PhysicalPlan::PSeqScan(
    table_name="adv_nan",
    table_alias="adv_nan",
    col_indices=[0],
    pushed_preds=[PInList(expr=PSlot(0), negated=true, list=list_both)],
    scan_range=None,
    use_columnar=true,
    cost=zc,
  )
  let r_both_not = @exec.execute_physical(scan_both_not, ["x"], db.catalog)
  assert_eq(r_both_not.rows.length(), 0)
  let agg_plan = @plan.PhysicalPlan::PHashAggregate(
    input=scan_col,
    group_exprs=[],
    aggs=[{ func: @sql.AggFunc::CountStar, distinct: false, arg: None, }],
    cost=zc,
  )
  let prog = @plan.compile_holistic_program(agg_plan)
  assert_true(prog is Some(_))
  let tier7 = @plan.PhysicalPlan::PVectorTier(
    tier=7,
    input=agg_plan,
    cost=zc,
    prog~,
  )
  let tier8 = @plan.PhysicalPlan::PVectorTier(
    tier=8,
    input=agg_plan,
    cost=zc,
    prog~,
  )
  let r7 = @exec.execute_physical(tier7, ["cnt"], db.catalog)
  let r8 = @exec.execute_physical(tier8, ["cnt"], db.catalog)
  assert_true(@types.results_equiv(r7, r8, ordered=false))
  assert_true(@types.value_equiv(r7.rows[0][0], Int(3)))
}

///|
test "Round 10: O7/O8 deterministic work equality and EXPLAIN labels" {
  let db = r10_inlist_setup()
  let q_simple = "SELECT n_id FROM adv_nums WHERE n_id IN (1, 2, 3, 4, 5, 6, 7, 8) ORDER BY n_id ASC"
  let r7 = db.query_with_level(q_simple, @plan.OptLevel::O7_HolisticFusion)
  let r8 = db.query_with_level(q_simple, @plan.OptLevel::O8_CompiledPipeline)
  assert_true(@types.results_equiv(r7, r8, ordered=true))
  assert_eq(r7.stats.total_work(), r8.stats.total_work())
  assert_eq(r7.stats.logical_work(), r8.stats.logical_work())
  assert_eq(r7.stats.hash_builds, 0)
  assert_eq(r7.stats.hash_probes, 0)
  let q_agg = "SELECT COUNT(*) FROM adv_nums WHERE n_id IN (1, 2, 3, 4, 5, 6, 7, 8)"
  let a7 = db.query_with_level(q_agg, @plan.OptLevel::O7_HolisticFusion)
  let a8 = db.query_with_level(q_agg, @plan.OptLevel::O8_CompiledPipeline)
  assert_true(@types.results_equiv(a7, a8, ordered=false))
  assert_eq(a7.stats.total_work(), a8.stats.total_work())
  assert_eq(a7.stats.logical_work(), a8.stats.logical_work())
  assert_true(@types.value_equiv(a7.rows[0][0], Int(8)))
  let exp0 = db.explain(q_simple, level=@plan.OptLevel::O0_Baseline)
  assert_true(exp0.contains("SeqScan("))
  let exp7 = db.explain(q_simple, level=@plan.OptLevel::O7_HolisticFusion)
  assert_true(exp7.contains("Scan("))
  assert_true(!exp7.contains("InSet"))
  assert_true(!exp7.contains("HashSet"))
  let exp_agg = db.explain(q_agg, level=@plan.OptLevel::O7_HolisticFusion)
  assert_true(exp_agg.contains("Scan("))
  assert_true(!exp_agg.contains("InSet"))
  assert_true(!exp_agg.contains("HashSet"))
}

///|
test "Round 10: BOOL IN-list hash path" {
  let db = r10_inlist_setup()
  let q_all = "SELECT id FROM adv_bool WHERE flag IN (true, false, true, false, true, false, true, false) ORDER BY id ASC"
  let r = r10_inlist_all_levels(db, q_all, ordered=true)
  assert_eq(r.rows.length(), 4)
  let q_true = "SELECT id FROM adv_bool WHERE flag IN (true, true, true, true, true, true, true, true) ORDER BY id ASC"
  let rt = r10_inlist_all_levels(db, q_true, ordered=true)
  assert_eq(rt.rows.length(), 2)
  assert_true(@types.value_equiv(rt.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(rt.rows[1][0], Int(4)))
  let q_not_true = "SELECT id FROM adv_bool WHERE flag NOT IN (true, true, true, true, true, true, true, true) ORDER BY id ASC"
  let rnt = r10_inlist_all_levels(db, q_not_true, ordered=true)
  assert_eq(rnt.rows.length(), 2)
  assert_true(@types.value_equiv(rnt.rows[0][0], Int(2)))
  assert_true(@types.value_equiv(rnt.rows[1][0], Int(5)))
}

///|
test "Round 10: IN-list IR compiles to PInSet at threshold and PFallback below" {
  let db = r10_inlist_setup()
  let prog_for = fn(sql_text : String) -> @plan.HolisticProgram? raise {
    let sel = @sql.parse_select_sql(sql_text)
    let bound = @plan.bind_select(db.catalog, sel)
    let opt = @optimizer.optimize_bound(
      bound,
      db.catalog,
      db.stats,
      @plan.OptLevel::O7_HolisticFusion,
    )
    let inner = match opt.physical {
      PVectorTier(input~, ..) => input
      _ => opt.physical
    }
    @plan.compile_holistic_program(inner)
  }
  let p8 = prog_for(
    "SELECT COUNT(*) FROM adv_nums WHERE n_id IN (1, 2, 3, 4, 5, 6, 7, 8)",
  )
  match p8 {
    Some(p) => {
      assert_eq(p.leaves.length(), 1)
      assert_eq(p.leaves[0].preds.length(), 1)
      assert_true(p.leaves[0].preds[0] is PInSet(..))
      assert_true(!p.leaves[0].has_fallback_pred)
    }
    None => fail("expected holistic program for 8-item IN-list")
  }
  let p7 = prog_for(
    "SELECT COUNT(*) FROM adv_nums WHERE n_id IN (1, 2, 3, 4, 5, 6, 7)",
  )
  match p7 {
    Some(p) => {
      assert_eq(p.leaves.length(), 1)
      assert_true(p.leaves[0].preds[0] is PFallback(..))
      assert_true(p.leaves[0].has_fallback_pred)
    }
    None => fail("expected holistic program for 7-item IN-list")
  }
  let p_expr = prog_for(
    "SELECT COUNT(*) FROM adv_nums WHERE n_id IN (1, 2, 3, 4, 5, 6, 7, n_id + 1)",
  )
  match p_expr {
    Some(p) => {
      assert_true(p.leaves[0].preds[0] is PFallback(..))
      assert_true(p.leaves[0].has_fallback_pred)
    }
    None => fail("expected holistic program for non-literal IN-list")
  }
}

///|
test "Round 10: multi-predicate, join, and non-slot expression IN-list paths" {
  let db = r10_inlist_setup()
  let q_multi = "SELECT n_id FROM adv_nums WHERE n_id IN (1, 2, 3, 4, 5, 6, 7, 8) AND f > 0.0 ORDER BY n_id ASC"
  let rm = r10_inlist_all_levels(db, q_multi, ordered=true)
  assert_eq(rm.rows.length(), 3)
  assert_true(@types.value_equiv(rm.rows[0][0], Int(2)))
  assert_true(@types.value_equiv(rm.rows[1][0], Int(5)))
  assert_true(@types.value_equiv(rm.rows[2][0], Int(7)))
  let q_multi2 = "SELECT n_id FROM adv_nums WHERE n_id IN (1, 2, 3, 4, 5, 6, 7, 8) AND n_id < 5 ORDER BY n_id ASC"
  let rm2 = r10_inlist_all_levels(db, q_multi2, ordered=true)
  assert_eq(rm2.rows.length(), 4)
  let q_join = "SELECT a.n_id FROM adv_nums a JOIN adv_nums b ON a.n_id = b.n_id WHERE b.n_id IN (1, 2, 3, 4, 5, 6, 7, 8) ORDER BY a.n_id ASC"
  let rj = r10_inlist_all_levels(db, q_join, ordered=true)
  assert_eq(rj.rows.length(), 8)
  let q_expr = "SELECT a.n_id FROM adv_nums a JOIN adv_nums b ON a.n_id = b.n_id WHERE a.n_id + b.n_id IN (2, 3, 4, 5, 6, 7, 8, 9) ORDER BY a.n_id ASC"
  let re = r10_inlist_all_levels(db, q_expr, ordered=true)
  assert_eq(re.rows.length(), 4)
  assert_true(@types.value_equiv(re.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(re.rows[3][0], Int(4)))
}

///|
test "Round 10: TNull/heterogeneous column falls back to linear IN-list" {
  let db = r10_inlist_setup()
  let _ = db.catalog.create_table("adv_hetero", [
    { name: "id", col_type: @types.DataType::TInt, nullable: false, },
    { name: "v", col_type: @types.DataType::TNull, nullable: true, },
  ])
  let htbl = match db.catalog.get_table("adv_hetero") {
    Some(t) => t
    None => abort("missing adv_hetero")
  }
  let hrows : Array[Array[@types.Value]] = [
    [Int(1), Int(1)],
    [Int(2), Str("a")],
    [Int(3), Null],
    [Int(4), Int(2)],
    [Int(5), Bool(true)],
  ]
  for row in hrows {
    htbl.insert_row(row)
  }
  let q = "SELECT id FROM adv_hetero WHERE v IN (1, 2, 3, 4, 5, 6, 7, 8) ORDER BY id ASC"
  let r = r10_inlist_all_levels(db, q, ordered=true)
  assert_eq(r.rows.length(), 2)
  assert_true(@types.value_equiv(r.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(r.rows[1][0], Int(4)))
  let qn = "SELECT id FROM adv_hetero WHERE v NOT IN (1, 2, 3, 4, 5, 6, 7, 8) ORDER BY id ASC"
  let rn = r10_inlist_all_levels(db, qn, ordered=true)
  assert_eq(rn.rows.length(), 0)
}
