///|
/// Regression tests covering all Critical & High bugs identified in the 20-agent audit.

///|
test "Audit M1: 6-state NullAbs prevents unsound LEFT JOIN -> INNER under NOT and NOT BETWEEN" {
  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db7 = @sqlopt.Database::new(level=O7_HolisticFusion)
  let setup =
    #|CREATE TABLE l (id INT NOT NULL, a INT NOT NULL);
    #|CREATE TABLE r (lid INT NOT NULL, b INT);
    #|INSERT INTO l VALUES (1, 1), (2, 2), (3, 1);
    #|INSERT INTO r VALUES (1, 1), (3, 5);
    #|ANALYZE;
  let _ = db0.exec_script(setup)
  let _ = db7.exec_script(setup)

  let q1 = "SELECT l.id, r.b FROM l LEFT JOIN r ON l.id = r.lid WHERE NOT (r.b IS NOT NULL AND l.a = 2) ORDER BY l.id ASC"
  let q2 = "SELECT l.id, r.b FROM l LEFT JOIN r ON l.id = r.lid WHERE NOT (r.b BETWEEN 1 AND 2) ORDER BY l.id ASC"
  let q3 = "SELECT l.id, r.b FROM l LEFT JOIN r ON l.id = r.lid WHERE NOT (r.b IS NOT NULL AND r.b = 1) ORDER BY l.id ASC"

  for q in [q1, q2, q3] {
    let r0 = db0.query(q)
    let r7 = db7.query(q)
    assert_true(@types.results_equiv(r0, r7, ordered=true))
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
        @types.results_equiv(r0, db0.query_with_level(q, lv), ordered=true),
      )
    }
  }
}

///|
test "Audit M1: O7 multi-step LEFT JOIN DirFilter COUNT(right_col) returns exact non-zero count" {
  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db7 = @sqlopt.Database::new(level=O7_HolisticFusion)
  let setup =
    #|CREATE TABLE a (aid INT NOT NULL, tag TEXT NOT NULL);
    #|CREATE TABLE b (bid INT NOT NULL, aid INT NOT NULL, bflag INT NOT NULL);
    #|CREATE TABLE c (cid INT NOT NULL, aid INT NOT NULL, cval INT NOT NULL);
    #|INSERT INTO a VALUES (1, 'X'), (2, 'Y'), (3, 'X');
    #|INSERT INTO b VALUES (10, 1, 1), (11, 1, 1), (12, 2, 1);
    #|INSERT INTO c VALUES (100, 1, 5), (101, 2, 6), (102, 3, 7);
    #|ANALYZE;
  let _ = db0.exec_script(setup)
  let _ = db7.exec_script(setup)

  let q =
    #|SELECT a.tag, COUNT(*) AS cnt_all, COUNT(b.bid) AS cnt_b
    #|FROM a
    #|JOIN c ON a.aid = c.aid
    #|LEFT JOIN b ON a.aid = b.aid AND b.bflag = 1
    #|GROUP BY a.tag
    #|ORDER BY a.tag ASC
  let r0 = db0.query(q)
  let r7 = db7.query(q)
  assert_true(@types.results_equiv(r0, r7, ordered=true))
  assert_eq(r7.rows.length(), 2)
  assert_true(@types.value_equiv(r7.rows[0][2], Int(2)))
  assert_true(@types.value_equiv(r7.rows[1][2], Int(1)))
}

///|
test "Audit M1: O7 GHash2 distinguishes negative Int32 and NULL group keys without collision" {
  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db7 = @sqlopt.Database::new(level=O7_HolisticFusion)
  let setup =
    #|CREATE TABLE g2 (k1 INT, k2 INT, v INT NOT NULL);
    #|INSERT INTO g2 VALUES
    #|  (-1, -1, 10),
    #|  (NULL, -1, 20),
    #|  (-1, NULL, 30),
    #|  (NULL, NULL, 40),
    #|  (1073741823, 1, 50),
    #|  (-1073741825, 1, 60),
    #|  (1073741823, NULL, 70),
    #|  (-1073741825, NULL, 80);
    #|ANALYZE;
  let _ = db0.exec_script(setup)
  let _ = db7.exec_script(setup)

  let q = "SELECT k1, k2, SUM(v) AS sv FROM g2 GROUP BY k1, k2 ORDER BY k1 ASC, k2 ASC"
  let r0 = db0.query(q)
  let r7 = db7.query(q)
  assert_eq(r7.rows.length(), 8)
  assert_true(@types.results_equiv(r0, r7, ordered=true))
}

///|
test "Audit M1: SQL lexer exact decimal float, scientific notation, INT32_MIN, quoted ident, script semi & depth" {
  let db = @sqlopt.Database::new()
  let setup =
    #|CREATE TABLE nums (id INT NOT NULL, disc FLOAT NOT NULL, "text" TEXT NOT NULL, "a""b" INT NOT NULL);
    #|INSERT INTO nums VALUES (1, 0.06, 'six', -2147483648), (2, 0.07, 'seven', 10), (3, 1e5, 'big', 20);
    #|ANALYZE;
  let _ = db.exec_script(setup)

  // Exact float equality (previously failed under scale *= 0.1)
  let r_06 = db.query("SELECT id FROM nums WHERE disc = 0.06")
  assert_eq(r_06.rows.length(), 1)
  assert_true(@types.value_equiv(r_06.rows[0][0], Int(1)))

  let r_07 = db.query("SELECT id FROM nums WHERE disc = 0.07")
  assert_eq(r_07.rows.length(), 1)
  assert_true(@types.value_equiv(r_07.rows[0][0], Int(2)))

  // Scientific notation
  let r_sci = db.query("SELECT id FROM nums WHERE disc = 1e5")
  assert_eq(r_sci.rows.length(), 1)
  assert_true(@types.value_equiv(r_sci.rows[0][0], Int(3)))

  // INT32_MIN and escaped double-quoted ident + SELECT text
  let r_min = db.query(
    "SELECT text, \"a\"\"b\" FROM nums WHERE \"a\"\"b\" = -2147483648",
  )
  assert_eq(r_min.rows.length(), 1)
  assert_true(@types.value_equiv(r_min.rows[0][0], Str("six")))

  // Bare 2147483648 must fail
  let bare_overflow = try {
    let _ = @sql.parse_select_sql("SELECT 2147483648")
    false
  } catch {
    _ => true
  }
  assert_true(bare_overflow)

  // Missing semicolon between statements in parse_script must fail
  let missing_semi = try {
    let _ = @sql.parse_script("SELECT 1 SELECT 2")
    false
  } catch {
    _ => true
  }
  assert_true(missing_semi)

  // Deep nesting must fail with ParseError instead of stack overflow
  let deep = StringBuilder()
  for _ in 0..<150 {
    deep.write_char('(')
  }
  deep.write_char('1')
  for _ in 0..<150 {
    deep.write_char(')')
  }
  let deep_err = try {
    let _ = @sql.parse_select_sql("SELECT " + deep.to_string())
    false
  } catch {
    _ => true
  }
  assert_true(deep_err)

  // INT32_MIN / -1 must raise ExecError instead of trapping
  let div_min = try {
    let _ = db.query("SELECT (-2147483648) / (-1)")
    false
  } catch {
    _ => true
  }
  assert_true(div_min)
}

///|
test "Audit M1: NaN ANSI 3VL comparison and FloatZoneMap safety" {
  let nan = 0.0 / 0.0
  assert_true(@types.sql_compare(Float(nan), Float(nan)) is None)
  assert_true(@types.sql_compare(Float(nan), Int(5)) is None)
  assert_true(@types.sql_eq(Float(nan), Float(nan)) == Unknown)
  assert_true(@types.value_order_cmp(Float(nan), Float(1.0), true) > 0)
  assert_true(@types.value_order_cmp(Float(nan), Float(nan), true) == 0)

  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db6 = @sqlopt.Database::new(level=O6_LateMat)
  let db7 = @sqlopt.Database::new(level=O7_HolisticFusion)
  for db in [db0, db6, db7] {
    let t = db.catalog.create_table("fnan", [
      { name: "id", col_type: TInt, nullable: false, },
      { name: "x", col_type: TFloat, nullable: true, },
    ])
    for i in 0..<70 {
      let v : @types.Value = if i == 10 {
        Float(nan)
      } else {
        Float(i.to_double())
      }
      t.insert_row([Int(i), v])
    }
    db.analyze_all()
  }
  let q = "SELECT COUNT(*) FROM fnan WHERE x > 100.0"
  let q2 = "SELECT COUNT(*) FROM fnan WHERE x < 50.0"
  for qq in [q, q2] {
    assert_true(
      @types.results_equiv(db0.query(qq), db6.query(qq), ordered=true),
    )
    assert_true(
      @types.results_equiv(db0.query(qq), db7.query(qq), ordered=true),
    )
  }
}

///|
test "Audit M1: CSR INT32_MAX wraparound, HAVING alias, insert_row type check, EXPLAIN ANALYZE stats" {
  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db6 = @sqlopt.Database::new(level=O6_LateMat)
  let db7 = @sqlopt.Database::new(level=O7_HolisticFusion)
  let setup =
    #|CREATE TABLE edge (k INT NOT NULL, g INT NOT NULL, v INT NOT NULL);
    #|INSERT INTO edge VALUES (2147483645, 1, 10), (2147483646, 1, 20), (2147483647, 2, 30);
    #|ANALYZE;
  let _ = db0.exec_script(setup)
  let _ = db6.exec_script(setup)
  let _ = db7.exec_script(setup)

  let q_wrap = "SELECT COUNT(*) FROM edge WHERE k > 2147483647"
  assert_true(@types.value_equiv(db0.query(q_wrap).rows[0][0], Int(0)))
  assert_true(@types.value_equiv(db6.query(q_wrap).rows[0][0], Int(0)))
  assert_true(@types.value_equiv(db7.query(q_wrap).rows[0][0], Int(0)))

  // HAVING referencing SELECT alias
  let q_hav = "SELECT g, SUM(v) AS total FROM edge GROUP BY g HAVING total >= 30 ORDER BY g ASC"
  assert_true(
    @types.results_equiv(db0.query(q_hav), db7.query(q_hav), ordered=true),
  )
  assert_eq(db7.query(q_hav).rows.length(), 2)

  // Table::insert_row type mismatch check
  let bad_ins = try {
    let _ = db7.exec_script("INSERT INTO edge VALUES ('oops', 1, 2);")
    false
  } catch {
    _ => true
  }
  assert_true(bad_ins)

  // EXPLAIN ANALYZE in exec_script must return real stats
  let exp_res = db7.exec_script("EXPLAIN ANALYZE SELECT COUNT(*) FROM edge;")
  match exp_res {
    Some(r) => assert_true(r.stats.total_work() > 0)
    None => fail("Expected EXPLAIN ANALYZE result")
  }
}

///|
test "Audit M1: derived-table EXISTS/IN, 3-level grandparent OuterCol, out-of-order INSERT & PStreamAggregate dup keys" {
  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db5 = @sqlopt.Database::new(level=O5_Vectorized)
  let db6 = @sqlopt.Database::new(level=O6_LateMat)
  let db7 = @sqlopt.Database::new(level=O7_HolisticFusion)
  let setup =
    #|CREATE TABLE t1 (id INT NOT NULL, x INT NOT NULL);
    #|CREATE TABLE t2 (id INT NOT NULL, y INT NOT NULL);
    #|CREATE TABLE t3 (id INT NOT NULL, z INT NOT NULL);
    #|INSERT INTO t1 VALUES (1, 10), (1, 15), (2, 20), (3, 30);
    #|INSERT INTO t2 VALUES (1, 10), (2, 99), (3, 30);
    #|INSERT INTO t3 VALUES (1, 10), (3, 30);
    #|ANALYZE;
  let _ = db0.exec_script(setup)
  let _ = db5.exec_script(setup)
  let _ = db6.exec_script(setup)
  let _ = db7.exec_script(setup)

  // Derived table inside EXISTS
  let q_der = "SELECT t1.id FROM t1 WHERE EXISTS (SELECT 1 FROM (SELECT id, y AS yy FROM t2) d WHERE d.id = t1.id AND d.yy = t1.x) ORDER BY t1.id ASC"
  for db in [db5, db6, db7] {
    assert_true(
      @types.results_equiv(db0.query(q_der), db.query(q_der), ordered=true),
    )
  }

  // 3-level correlated grandparent OuterCol
  let q_gp = "SELECT t1.id FROM t1 WHERE EXISTS (SELECT 1 FROM t2 WHERE t2.id = t1.id AND EXISTS (SELECT 1 FROM t3 WHERE t3.z = t1.x)) ORDER BY t1.id ASC"
  for db in [db5, db6, db7] {
    assert_true(
      @types.results_equiv(db0.query(q_gp), db.query(q_gp), ordered=true),
    )
  }

  // Duplicate-key LEFT JOIN + GROUP BY + LIMIT (exercises PStreamAggregate cap_e guard)
  let q_dup = "SELECT t1.id, COUNT(t2.y) AS cy FROM t1 LEFT JOIN t2 ON t1.id = t2.id GROUP BY t1.id ORDER BY t1.id ASC LIMIT 2"
  for db in [db5, db6, db7] {
    assert_true(
      @types.results_equiv(db0.query(q_dup), db.query(q_dup), ordered=true),
    )
  }

  // Out-of-order INSERT invalidating sorted_asc after prior query
  let _ = db0.exec_script("INSERT INTO t1 VALUES (0, 5);")
  let _ = db6.exec_script("INSERT INTO t1 VALUES (0, 5);")
  let _ = db7.exec_script("INSERT INTO t1 VALUES (0, 5);")
  let q_rng = "SELECT id, x FROM t1 WHERE id <= 1 ORDER BY id ASC, x ASC"
  assert_true(
    @types.results_equiv(db0.query(q_rng), db6.query(q_rng), ordered=true),
  )
  assert_true(
    @types.results_equiv(db0.query(q_rng), db7.query(q_rng), ordered=true),
  )

  // Constant false predicate in multi-way join (DPhyp deg==0)
  let q_false = "SELECT COUNT(*) FROM t1 JOIN t2 ON t1.id = t2.id WHERE 1 = 0"
  assert_true(@types.value_equiv(db0.query(q_false).rows[0][0], Int(0)))
  assert_true(@types.value_equiv(db7.query(q_false).rows[0][0], Int(0)))
}

///|
fn assert_scan_ids(
  db : @sqlopt.Database,
  q : String,
  expected : Array[Int32],
) -> Unit raise {
  for
    level in [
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
    let rows = db.query_with_level(q, level).rows
    assert_eq(rows.length(), expected.length(), msg=level.name() + " " + q)
    for i, id in expected {
      assert_true(rows[i][0] is Int(v) && v == id, msg=level.name() + " " + q)
    }
  }
}

///|
test "same-size table replacement invalidates analyzed scan order" {
  let db = @sqlopt.Database::new()
  let _ = db.exec_script(
    "CREATE TABLE t(id INT NOT NULL); INSERT INTO t VALUES (1), (2), (3); ANALYZE t;",
  )
  let replacement = @types.Table::new("t", [
    { name: "id", col_type: TInt, nullable: false, },
  ])
  for id in [3, 1, 2] {
    replacement.insert_row([Int(id)])
  }
  db.catalog.register_table(replacement)
  let q = "SELECT id FROM t WHERE id >= 2 ORDER BY id"
  for level in [@plan.OptLevel::O4_Cascades, O7_HolisticFusion] {
    let plan = db.explain(q, level~)
    assert_true(
      plan.contains("SortExec") && plan.contains("pushed=1"),
      msg=plan,
    )
    assert_true(replacement.col_store is None)
  }
  assert_scan_ids(db, q, [2, 3])

  // Replanning against a materialized replacement must still keep the sort,
  // including scans with no predicates.
  let _ = replacement.ensure_col_store()
  assert_scan_ids(db, "SELECT id FROM t ORDER BY id", [1, 2, 3])
  assert_scan_ids(db, q, [2, 3])
}

///|
test "a sorted replacement cannot inherit the old range comparison type" {
  let db = @sqlopt.Database::new()
  let _ = db.exec_script(
    "CREATE TABLE t(id INT NOT NULL); INSERT INTO t VALUES (1), (2); ANALYZE t;",
  )
  let replacement = @types.Table::new("t", [
    { name: "id", col_type: TStr, nullable: false, },
  ])
  replacement.insert_row([Str("a")])
  replacement.insert_row([Str("b")])
  let _ = replacement.ensure_col_store()
  db.catalog.register_table(replacement)
  // Comparing text to a number yields UNKNOWN, even if the old minimum was 1.
  assert_scan_ids(db, "SELECT id FROM t WHERE id >= 2 ORDER BY id", [])
}

///|
test "range scans require usable statistics and current column order" {
  let db = @sqlopt.Database::new()
  let _ = db.exec_script(
    "CREATE TABLE t(id INT NOT NULL); INSERT INTO t VALUES (1), (2), (3);",
  )
  let q = "SELECT id FROM t WHERE id >= 2 ORDER BY id"
  let _ = db.catalog.tables["t"].ensure_col_store()
  let before = db.explain(q, level=O4_Cascades)
  assert_true(!before.contains("RangeScan") && before.contains("SortExec"))
  assert_scan_ids(db, q, [2, 3])

  let _ = db.exec_script("ANALYZE t;")
  let analyzed = db.explain(q, level=O4_Cascades)
  assert_true(analyzed.contains("RangeScan") && !analyzed.contains("SortExec"))
  let vectorized = db.explain(q, level=O7_HolisticFusion)
  assert_true(
    vectorized.contains("pushed=0") && !vectorized.contains("SortExec"),
    msg=vectorized,
  )
  assert_scan_ids(db, q, [2, 3])

  // A direct write invalidates the column store but leaves the old statistics.
  db.catalog.tables["t"].insert_row([Int(4)])
  assert_scan_ids(db, q, [2, 3, 4])
  assert_false(db.explain(q, level=O4_Cascades).contains("RangeScan"))

  // An out-of-order SQL insert after a fresh ANALYZE must be visible in order.
  let _ = db.exec_script("ANALYZE t; INSERT INTO t VALUES (2);")
  assert_scan_ids(db, q, [2, 2, 3, 4])
}
