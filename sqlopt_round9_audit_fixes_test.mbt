///|
/// Round 9 audit fixes: regression tests for the 20-agent audit findings
/// (LLimit order barrier, optimizer limit_hint overflow, ORDER BY ordinals,
/// WITH as identifier, parser depth guards, CTE duplicate/shadowing/expansion,
/// nested set-operation error).

///|
fn r9_audit_repeat(s : String, n : Int32) -> String {
  let sb = StringBuilder()
  for _ in 0..<n {
    sb.write_string(s)
  }
  sb.to_string()
}

///|
test "Round 9 audit: inner ORDER BY ... LIMIT is preserved under outer ORDER BY (O0..O7)" {
  let db = @sqlopt.Database::new()
  let _ = db.exec_script(
    "CREATE TABLE a (id INT); INSERT INTO a VALUES (1),(2),(3),(1);",
  )
  let sql_text = "WITH t AS (SELECT id FROM a ORDER BY id DESC LIMIT 2) SELECT * FROM t ORDER BY id"
  let r0 = db.query_with_level(sql_text, O0_Baseline)
  assert_eq(r0.rows.length(), 2)
  assert_true(@types.value_equiv(r0.rows[0][0], Int(2)))
  assert_true(@types.value_equiv(r0.rows[1][0], Int(3)))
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
    let r = db.query_with_level(sql_text, lv)
    assert_true(@types.results_equiv(r0, r, ordered=true))
  }
}

///|
test "Round 9 audit: grouped LIMIT INT32_MAX + OFFSET does not overflow limit_hint (O0..O7)" {
  let db = @sqlopt.Database::new()
  let _ = db.exec_script(
    "CREATE TABLE g (grp INT NOT NULL, v INT NOT NULL); INSERT INTO g VALUES (1,10),(1,20),(2,30),(3,40),(4,50),(5,60); ANALYZE;",
  )
  let sql_text = "SELECT grp, COUNT(*) AS c FROM g GROUP BY grp ORDER BY grp ASC LIMIT 2147483647 OFFSET 1"
  let r0 = db.query_with_level(sql_text, O0_Baseline)
  assert_eq(r0.rows.length(), 4)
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
    let r = db.query_with_level(sql_text, lv)
    assert_true(@types.results_equiv(r0, r, ordered=true))
  }
}

///|
test "Round 9 audit: ORDER BY integer ordinals resolve to output columns" {
  let db = @sqlopt.Database::new()
  let _ = db.exec_script(
    "CREATE TABLE a (id INT); INSERT INTO a VALUES (1),(2),(3),(1); CREATE TABLE b (x INT, c INT); INSERT INTO b VALUES (10,1),(10,1),(20,1),(20,1),(20,1),(30,1);",
  )
  let r1 = db.query("SELECT id FROM a ORDER BY 1 DESC")
  assert_eq(r1.rows.length(), 4)
  assert_true(@types.value_equiv(r1.rows[0][0], Int(3)))
  assert_true(@types.value_equiv(r1.rows[3][0], Int(1)))
  let r2 = db.query("SELECT x, COUNT(*) AS c FROM b GROUP BY x ORDER BY 2 DESC")
  assert_eq(r2.rows.length(), 3)
  assert_true(@types.value_equiv(r2.rows[0][0], Int(20)))
  assert_true(@types.value_equiv(r2.rows[0][1], Int(3)))
  let err = try {
    let _ = db.query("SELECT id FROM a ORDER BY 9")
    ""
  } catch {
    e => e.message()
  }
  assert_true(err.contains("out of range"))
}

///|
test "Round 9 audit: WITH remains usable as an identifier" {
  let db = @sqlopt.Database::new()
  let _ = db.exec_script("CREATE TABLE t (with INT); INSERT INTO t VALUES (7);")
  let r = db.query("SELECT with FROM t")
  assert_eq(r.rows.length(), 1)
  assert_true(@types.value_equiv(r.rows[0][0], Int(7)))
  let r2 = db.query("SELECT 1 AS with")
  assert_eq(r2.rows.length(), 1)
  let r3 = db.query("WITH with AS (SELECT 5 AS x) SELECT x FROM with")
  assert_true(@types.value_equiv(r3.rows[0][0], Int(5)))
}

///|
test "Round 9 audit: parser depth guards reject deep NOT/unary/paren/chain inputs" {
  let deep_not = "SELECT " + r9_audit_repeat("NOT ", 300) + "1"
  let err1 = try {
    let _ = @sql.parse_select_sql(deep_not)
    ""
  } catch {
    e => e.message()
  }
  assert_true(err1.contains("depth exceeded"))
  let deep_minus = "SELECT " + r9_audit_repeat("- ", 300) + "1"
  let err2 = try {
    let _ = @sql.parse_select_sql(deep_minus)
    ""
  } catch {
    e => e.message()
  }
  assert_true(err2.contains("depth exceeded"))
  let deep_paren = "SELECT * FROM " +
    r9_audit_repeat("(", 300) +
    "t" +
    r9_audit_repeat(")", 300)
  let err3 = try {
    let _ = @sql.parse_select_sql(deep_paren)
    ""
  } catch {
    e => e.message()
  }
  assert_true(err3.contains("depth exceeded"))
  let deep_chain = "SELECT " + r9_audit_repeat("1+", 300) + "1"
  let err4 = try {
    let _ = @sql.parse_select_sql(deep_chain)
    ""
  } catch {
    e => e.message()
  }
  assert_true(err4.contains("depth exceeded"))
}

///|
test "Round 9 audit: duplicate CTE names rejected, nested shadowing allowed, expansion bounded" {
  let db = @sqlopt.Database::new()
  let err_dup = try {
    let _ = db.query(
      "WITH a AS (SELECT 1 AS x), a AS (SELECT 2 AS x) SELECT * FROM a",
    )
    ""
  } catch {
    e => e.message()
  }
  assert_true(err_dup.contains("duplicate WITH table name"))
  let r = db.query(
    "WITH a AS (WITH a AS (SELECT 1 AS x) SELECT * FROM a) SELECT * FROM a",
  )
  assert_eq(r.rows.length(), 1)
  assert_true(@types.value_equiv(r.rows[0][0], Int(1)))
  let mut ctes = "WITH c0 AS (SELECT 1 AS x)"
  for i in 1..<24 {
    let prev = "c" + (i - 1).to_string()
    ctes = ctes +
      ", c" +
      i.to_string() +
      " AS (SELECT a.x FROM " +
      prev +
      " a JOIN " +
      prev +
      " b ON a.x = b.x)"
  }
  let sql_text = ctes + " SELECT x FROM c23"
  let err_exp = try {
    let _ = db.query(sql_text)
    ""
  } catch {
    e => e.message()
  }
  assert_true(err_exp.contains("CTE expansion limit exceeded"))
}

///|
test "Round 9 audit: nested set operations raise a clear top-level-only error" {
  let db = @sqlopt.Database::new()
  let err = try {
    let _ = db.query("SELECT * FROM (SELECT 1 AS x UNION SELECT 2) t")
    ""
  } catch {
    e => e.message()
  }
  assert_true(err.contains("only supported at the top level"))
}
