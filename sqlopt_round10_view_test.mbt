///|
/// Round 10 (`R10-W1-03`): `CREATE VIEW` with optional column lists, nested
/// views, deferred binding / live re-evaluation, error messages, and bit-exact
/// `O0 === O1 === ... === O8` equivalence.

///|
fn r10_vw_setup_db() -> @sqlopt.Database raise {
  let db = @sqlopt.Database::new()
  let _ = db.exec_script(
    (
      #|CREATE TABLE t (id INT NOT NULL, x INT, grp TEXT);
      #|INSERT INTO t VALUES (1, 10, 'A'), (2, 20, 'B'), (3, 30, 'A'), (4, NULL, NULL);
      #|ANALYZE;
    ),
  )
  db
}

///|
fn r10_vw_org_db() -> @sqlopt.Database raise {
  let db = @sqlopt.Database::new()
  let _ = db.exec_script(
    (
      #|CREATE TABLE dept (did INT NOT NULL, dname TEXT);
      #|CREATE TABLE emp (eid INT NOT NULL, did INT, name TEXT, sal INT);
      #|INSERT INTO dept VALUES (1, 'ENG'), (2, 'SALES'), (3, 'HR');
      #|INSERT INTO emp VALUES (101, 1, 'Alice', 100), (102, 1, 'Bob', 80), (103, 2, 'Cara', 90), (104, 2, 'Dan', 70), (105, NULL, 'Eve', 60);
      #|ANALYZE;
    ),
  )
  db
}

///|
fn r10_vw_assert_all_levels(
  db : @sqlopt.Database,
  sql_text : String,
  ordered~ : Bool,
) -> @types.QueryResult raise {
  let r0 = db.query_with_level(sql_text, O0_Baseline)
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
    let r = db.query_with_level(sql_text, lv)
    assert_true(@types.results_equiv(r0, r, ordered~))
    assert_eq(r.columns.length(), r0.columns.length())
  }
  r0
}

///|
fn r10_vw_query_error(db : @sqlopt.Database, sql_text : String) -> String {
  try {
    let _ = db.query(sql_text)
    ""
  } catch {
    e => e.message()
  }
}

///|
fn r10_vw_script_error(db : @sqlopt.Database, script : String) -> String {
  try {
    let _ = db.exec_script(script)
    ""
  } catch {
    e => e.message()
  }
}

///|
fn r10_vw_parse_error(sql_text : String) -> String {
  try {
    let _ = @sql.parse_sql(sql_text)
    ""
  } catch {
    e => e.message()
  }
}

///|
test "Round 10: parser accepts CREATE VIEW with optional column list and rejects malformed forms" {
  let stmt = @sql.parse_sql("CREATE VIEW v AS SELECT 1 AS x")
  match stmt {
    @sql.Stmt::CreateView(name~, columns~, query=_, query_sql~) => {
      assert_eq(name, "v")
      assert_eq(columns.length(), 0)
      assert_eq(query_sql, "SELECT 1 AS x")
    }
    _ => fail("Expected CreateView")
  }

  let stmt2 = @sql.parse_sql("CREATE VIEW v2 (A, B) AS SELECT 1, 2;")
  match stmt2 {
    @sql.Stmt::CreateView(name~, columns~, query=_, query_sql~) => {
      assert_eq(name, "v2")
      assert_eq(columns.length(), 2)
      assert_eq(columns[0], "a")
      assert_eq(columns[1], "b")
      assert_eq(query_sql, "SELECT 1, 2")
    }
    _ => fail("Expected CreateView")
  }

  let script = "CREATE VIEW v3 AS SELECT 1 AS x; SELECT * FROM v3;"
  let stmts = @sql.parse_script(script)
  assert_eq(stmts.length(), 2)
  match stmts[0] {
    @sql.Stmt::CreateView(name~, columns~, query=_, query_sql~) => {
      assert_eq(name, "v3")
      assert_eq(columns.length(), 0)
      assert_eq(query_sql, "SELECT 1 AS x")
    }
    _ => fail("Expected CreateView")
  }
  assert_true(stmts[1] is @sql.Stmt::Select(_))

  let toks = @sql.tokenize("CREATE VIEW v AS SELECT 1")
  match toks[1] {
    @sql.Token::Kw(k) => assert_eq(k, "VIEW")
    _ => fail("Expected VIEW keyword token")
  }

  let sel_view = @sql.parse_select_sql("SELECT view FROM t")
  assert_eq(sel_view.projections.length(), 1)
  let sel_qual = @sql.parse_select_sql("SELECT view.x FROM view")
  assert_eq(sel_qual.projections.length(), 1)

  assert_eq(
    r10_vw_parse_error("CREATE INDEX i ON t (x)"),
    "ParseError: Expected keyword TABLE or VIEW",
  )
  assert_eq(
    r10_vw_parse_error("CREATE VIEW v SELECT 1"),
    "ParseError: Expected keyword AS in CREATE VIEW",
  )
  assert_eq(
    r10_vw_parse_error("CREATE VIEW v () AS SELECT 1"),
    "ParseError: Expected identifier",
  )
  assert_eq(
    r10_vw_parse_error("CREATE VIEW v (a,) AS SELECT 1"),
    "ParseError: Expected identifier",
  )
  assert_eq(
    r10_vw_parse_error("CREATE VIEW v (a b) AS SELECT 1"),
    "ParseError: Expected ')'",
  )

  let sel_err = try {
    let _ = @sql.parse_select_sql("CREATE VIEW v AS SELECT 1")
    ""
  } catch {
    e => e.message()
  }
  assert_eq(sel_err, "ParseError: Expected a SELECT statement")
}

///|
test "Round 10: CREATE VIEW basic projection, column aliases, wildcard and late binding" {
  let db = r10_vw_setup_db()
  let _ = db.exec_script(
    (
      #|CREATE VIEW v AS SELECT id, x FROM t;
      #|CREATE VIEW v2 (a, b) AS SELECT id, x FROM t;
      #|CREATE VIEW vw AS SELECT * FROM t;
    ),
  )

  let r = r10_vw_assert_all_levels(
    db,
    "SELECT * FROM v ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r.columns.length(), 2)
  assert_eq(r.columns[0], "id")
  assert_eq(r.columns[1], "x")
  assert_eq(r.rows.length(), 4)
  assert_true(@types.value_equiv(r.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(r.rows[0][1], Int(10)))
  assert_true(@types.value_equiv(r.rows[2][0], Int(3)))
  assert_true(@types.value_equiv(r.rows[2][1], Int(30)))
  assert_true(r.rows[3][1] is Null)

  let r2 = r10_vw_assert_all_levels(
    db,
    "SELECT v2.a, b FROM v2 ORDER BY a ASC",
    ordered=true,
  )
  assert_eq(r2.columns[0], "a")
  assert_eq(r2.columns[1], "b")
  assert_eq(r2.rows.length(), 4)
  assert_true(@types.value_equiv(r2.rows[1][0], Int(2)))
  assert_true(@types.value_equiv(r2.rows[1][1], Int(20)))

  let r2s = r10_vw_assert_all_levels(
    db,
    "SELECT * FROM v2 ORDER BY a ASC",
    ordered=true,
  )
  assert_eq(r2s.columns[0], "a")
  assert_eq(r2s.columns[1], "b")

  let rw = r10_vw_assert_all_levels(
    db,
    "SELECT * FROM vw ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(rw.columns.length(), 3)
  assert_eq(rw.columns[0], "id")
  assert_eq(rw.columns[1], "x")
  assert_eq(rw.columns[2], "grp")
  assert_eq(rw.rows.length(), 4)

  // Deferred binding: base table INSERT is visible through the view.
  let _ = db.exec_script("INSERT INTO t VALUES (5, 50, 'C');")
  let rlate = r10_vw_assert_all_levels(
    db,
    "SELECT id, x FROM v ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(rlate.rows.length(), 5)
  assert_true(@types.value_equiv(rlate.rows[4][0], Int(5)))
  assert_true(@types.value_equiv(rlate.rows[4][1], Int(50)))

  // CREATE VIEW alone returns None; a trailing SELECT returns its result.
  let only_view = db.exec_script("CREATE VIEW vnone AS SELECT id FROM t;")
  assert_true(only_view is None)
  let with_sel = db.exec_script(
    "CREATE VIEW vsel AS SELECT id FROM t; SELECT COUNT(*) AS c FROM vsel;",
  )
  match with_sel {
    Some(res) => {
      assert_eq(res.rows.length(), 1)
      assert_true(@types.value_equiv(res.rows[0][0], Int(5)))
    }
    None => fail("Expected trailing SELECT result")
  }

  // Missing base table is only reported at query time.
  let miss_create = db.exec_script(
    "CREATE VIEW vmiss AS SELECT * FROM missing;",
  )
  assert_true(miss_create is None)
  assert_eq(
    r10_vw_query_error(db, "SELECT * FROM vmiss"),
    "BindError: Unknown table: missing",
  )
}

///|
test "Round 10: view over joins, aggregates, HAVING, ORDER BY/LIMIT and CTE" {
  let db = r10_vw_org_db()
  let _ = db.exec_script(
    (
      #|CREATE VIEW v_join AS SELECT e.eid, e.name, d.dname FROM emp e JOIN dept d ON e.did = d.did;
      #|CREATE VIEW v_left AS SELECT e.eid, e.name, d.dname FROM emp e LEFT JOIN dept d ON e.did = d.did;
      #|CREATE VIEW v_using AS SELECT did, eid, name FROM emp JOIN dept USING (did);
      #|CREATE VIEW v_agg (dname, total, n) AS SELECT d.dname, SUM(e.sal), COUNT(*) FROM emp e JOIN dept d ON e.did = d.did GROUP BY d.dname HAVING COUNT(*) >= 1;
      #|CREATE VIEW v_top AS SELECT eid, sal FROM emp WHERE sal >= 80 ORDER BY sal DESC LIMIT 2;
      #|CREATE VIEW v_distinct AS SELECT DISTINCT did FROM emp;
      #|CREATE VIEW v_cte AS WITH high AS (SELECT eid, sal FROM emp WHERE sal >= 80) SELECT eid, sal FROM high ORDER BY eid ASC;
    ),
  )

  let rj = r10_vw_assert_all_levels(
    db,
    "SELECT eid, name, dname FROM v_join ORDER BY eid ASC",
    ordered=true,
  )
  assert_eq(rj.rows.length(), 4)
  assert_true(@types.value_equiv(rj.rows[0][0], Int(101)))
  assert_true(@types.value_equiv(rj.rows[0][2], Str("ENG")))
  assert_true(@types.value_equiv(rj.rows[3][0], Int(104)))
  assert_true(@types.value_equiv(rj.rows[3][2], Str("SALES")))

  let rl = r10_vw_assert_all_levels(
    db,
    "SELECT eid, dname FROM v_left ORDER BY eid ASC",
    ordered=true,
  )
  assert_eq(rl.rows.length(), 5)
  assert_true(rl.rows[4][1] is Null)

  let ru = r10_vw_assert_all_levels(
    db,
    "SELECT did, eid, name FROM v_using ORDER BY eid ASC",
    ordered=true,
  )
  assert_eq(ru.rows.length(), 4)
  assert_true(@types.value_equiv(ru.rows[0][0], Int(1)))

  let ra = r10_vw_assert_all_levels(
    db,
    "SELECT dname, total, n FROM v_agg ORDER BY dname ASC",
    ordered=true,
  )
  assert_eq(ra.columns[0], "dname")
  assert_eq(ra.columns[1], "total")
  assert_eq(ra.columns[2], "n")
  assert_eq(ra.rows.length(), 2)
  assert_true(@types.value_equiv(ra.rows[0][0], Str("ENG")))
  assert_true(@types.value_equiv(ra.rows[0][1], Int(180)))
  assert_true(@types.value_equiv(ra.rows[0][2], Int(2)))
  assert_true(@types.value_equiv(ra.rows[1][0], Str("SALES")))
  assert_true(@types.value_equiv(ra.rows[1][1], Int(160)))
  assert_true(@types.value_equiv(ra.rows[1][2], Int(2)))

  let rt = r10_vw_assert_all_levels(
    db,
    "SELECT eid, sal FROM v_top ORDER BY eid ASC",
    ordered=true,
  )
  assert_eq(rt.rows.length(), 2)
  assert_true(@types.value_equiv(rt.rows[0][0], Int(101)))
  assert_true(@types.value_equiv(rt.rows[1][0], Int(103)))

  let rd = r10_vw_assert_all_levels(
    db,
    "SELECT did FROM v_distinct ORDER BY did ASC",
    ordered=true,
  )
  assert_eq(rd.rows.length(), 3)
  assert_true(@types.value_equiv(rd.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(rd.rows[1][0], Int(2)))
  assert_true(rd.rows[2][0] is Null)

  let rc = r10_vw_assert_all_levels(
    db,
    "SELECT eid, sal FROM v_cte ORDER BY eid ASC",
    ordered=true,
  )
  assert_eq(rc.rows.length(), 3)
  assert_true(@types.value_equiv(rc.rows[0][0], Int(101)))
  assert_true(@types.value_equiv(rc.rows[2][0], Int(103)))
}

///|
test "Round 10: view referencing view, self-reference rejection and expansion limits" {
  let db = r10_vw_setup_db()
  let _ = db.exec_script(
    (
      #|CREATE VIEW v AS SELECT id, x FROM t;
      #|CREATE VIEW v3 AS SELECT * FROM v WHERE x >= 20;
      #|CREATE VIEW v4 (k, y) AS SELECT * FROM v3;
    ),
  )

  let r = r10_vw_assert_all_levels(
    db,
    "SELECT k, y FROM v4 ORDER BY k ASC",
    ordered=true,
  )
  assert_eq(r.columns[0], "k")
  assert_eq(r.columns[1], "y")
  assert_eq(r.rows.length(), 2)
  assert_true(@types.value_equiv(r.rows[0][0], Int(2)))
  assert_true(@types.value_equiv(r.rows[0][1], Int(20)))
  assert_true(@types.value_equiv(r.rows[1][0], Int(3)))
  assert_true(@types.value_equiv(r.rows[1][1], Int(30)))

  let _ = db.exec_script("CREATE VIEW vs AS SELECT * FROM vs;")
  assert_eq(
    r10_vw_query_error(db, "SELECT * FROM vs"),
    "BindError: Circular view reference: vs",
  )

  let _ = db.exec_script(
    "CREATE VIEW va AS SELECT * FROM vb; CREATE VIEW vb AS SELECT * FROM va;",
  )
  assert_eq(
    r10_vw_query_error(db, "SELECT * FROM va"),
    "BindError: Circular view reference: va",
  )

  // 64 nested expansions are allowed; the 65th is rejected.
  let sb = StringBuilder()
  sb.write_string("CREATE VIEW c0 AS SELECT id FROM t;")
  for i in 1..<64 {
    sb.write_string(
      "CREATE VIEW c" +
      i.to_string() +
      " AS SELECT * FROM c" +
      (i - 1).to_string() +
      ";",
    )
  }
  let _ = db.exec_script(sb.to_string())
  let r64 = r10_vw_assert_all_levels(
    db,
    "SELECT * FROM c63 ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r64.rows.length(), 4)
  let _ = db.exec_script("CREATE VIEW c64 AS SELECT * FROM c63;")
  assert_eq(
    r10_vw_query_error(db, "SELECT * FROM c64"),
    "BindError: View nesting too deep: c0",
  )

  // Exponential DAG expansion hits the 2000-expansion budget.
  let sb2 = StringBuilder()
  sb2.write_string("CREATE VIEW e0 AS SELECT id FROM t;")
  for i in 1..<11 {
    let prev = "e" + (i - 1).to_string()
    let cur = "e" + i.to_string()
    sb2.write_string(
      "CREATE VIEW " +
      cur +
      " AS SELECT a.id FROM " +
      prev +
      " a JOIN " +
      prev +
      " b ON a.id = b.id;",
    )
  }
  let _ = db.exec_script(sb2.to_string())
  let exp_err = r10_vw_query_error(db, "SELECT * FROM e10")
  assert_true(exp_err.contains("BindError: View expansion limit exceeded: "))
}

///|
test "Round 10: view column arity mismatch and unknown column errors at query time" {
  let db = r10_vw_setup_db()
  let _ = db.exec_script(
    (
      #|CREATE VIEW v4 (a) AS SELECT id, x FROM t;
      #|CREATE VIEW v5 (a, b, c) AS SELECT id, x FROM t;
      #|CREATE VIEW vbad AS SELECT nope FROM t;
      #|CREATE VIEW vstar AS SELECT *;
      #|CREATE VIEW vdup (a, a) AS SELECT 1, 2;
      #|CREATE VIEW vset AS SELECT id FROM t UNION SELECT id FROM t;
      #|CREATE VIEW vok (p, q) AS SELECT id AS z, x AS w FROM t;
    ),
  )

  assert_eq(
    r10_vw_query_error(db, "SELECT * FROM v4"),
    "BindError: expected 1 columns for 'v4' but got 2",
  )
  assert_eq(
    r10_vw_query_error(db, "SELECT * FROM v5"),
    "BindError: expected 3 columns for 'v5' but got 2",
  )
  assert_eq(
    r10_vw_query_error(db, "SELECT * FROM vbad"),
    "BindError: Unknown column: nope",
  )
  assert_eq(
    r10_vw_query_error(db, "SELECT * FROM vstar"),
    "BindError: SELECT * requires a FROM clause",
  )
  assert_eq(
    r10_vw_query_error(db, "SELECT * FROM vset"),
    "BindError: Compound SELECT (UNION/INTERSECT/EXCEPT) is only supported at the top level",
  )

  let rdup = r10_vw_assert_all_levels(db, "SELECT * FROM vdup", ordered=false)
  assert_eq(rdup.columns.length(), 2)
  assert_eq(rdup.columns[0], "a")
  assert_eq(rdup.columns[1], "a")
  assert_eq(rdup.rows.length(), 1)
  assert_true(@types.value_equiv(rdup.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(rdup.rows[0][1], Int(2)))
  assert_eq(
    r10_vw_query_error(db, "SELECT a FROM vdup"),
    "BindError: Ambiguous column reference: a",
  )
  assert_eq(
    r10_vw_query_error(db, "SELECT vdup.a FROM vdup"),
    "BindError: Ambiguous column reference: a",
  )

  let rok = r10_vw_assert_all_levels(
    db,
    "SELECT p, q FROM vok ORDER BY p ASC",
    ordered=true,
  )
  assert_eq(rok.columns[0], "p")
  assert_eq(rok.columns[1], "q")
  assert_eq(rok.rows.length(), 4)
}

///|
test "Round 10: CREATE VIEW name collisions with tables/views and INSERT/ANALYZE on views" {
  let db = r10_vw_setup_db()
  let _ = db.exec_script("CREATE VIEW v AS SELECT id FROM t;")

  assert_eq(
    r10_vw_script_error(db, "CREATE VIEW v AS SELECT x FROM t;"),
    "BindError: View already exists: v",
  )
  assert_eq(
    r10_vw_script_error(db, "CREATE VIEW V AS SELECT x FROM t;"),
    "BindError: View already exists: v",
  )
  assert_eq(
    r10_vw_script_error(db, "CREATE VIEW t AS SELECT 1;"),
    "BindError: Table already exists: t",
  )
  assert_eq(
    r10_vw_script_error(db, "CREATE VIEW T AS SELECT 1;"),
    "BindError: Table already exists: t",
  )
  assert_eq(
    r10_vw_script_error(db, "CREATE TABLE v (a INT);"),
    "BindError: View already exists: v",
  )
  assert_eq(
    r10_vw_script_error(db, "CREATE TABLE V (a INT);"),
    "BindError: View already exists: v",
  )
  assert_eq(
    r10_vw_script_error(db, "INSERT INTO v VALUES (1);"),
    "BindError: cannot modify v because it is a view",
  )
  assert_eq(
    r10_vw_script_error(db, "INSERT INTO missing VALUES (1);"),
    "BindError: Unknown table in INSERT: missing",
  )

  let _ = db.exec_script("ANALYZE v;")
  assert_eq(
    r10_vw_script_error(db, "ANALYZE missing;"),
    "BindError: Unknown table in ANALYZE: missing",
  )
  let _ = db.exec_script("ANALYZE;")
  assert_false(db.stats.tables.contains("v"))
  assert_true(db.stats.tables.contains("t"))

  let r = r10_vw_assert_all_levels(
    db,
    "SELECT id FROM v ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r.rows.length(), 4)
}

///|
test "Round 10: view queries bit-exact O0..O8 and EXPLAIN/exec_script support" {
  let db = r10_vw_org_db()
  let _ = db.exec_script(
    (
      #|CREATE VIEW v_join AS SELECT e.eid, e.name, d.dname FROM emp e JOIN dept d ON e.did = d.did;
      #|CREATE VIEW v_agg (dname, total, n) AS SELECT d.dname, SUM(e.sal), COUNT(*) FROM emp e JOIN dept d ON e.did = d.did GROUP BY d.dname;
      #|CREATE VIEW v_nested AS SELECT eid, name, dname FROM v_join WHERE dname = 'ENG';
      #|CREATE VIEW v_distinct AS SELECT DISTINCT did FROM emp;
    ),
  )

  let queries = [
    "SELECT * FROM v_join ORDER BY eid ASC", "SELECT dname, total, n FROM v_agg ORDER BY dname ASC",
    "SELECT * FROM v_nested ORDER BY eid ASC", "SELECT did FROM v_distinct ORDER BY did ASC",
    "SELECT v.eid, v.name FROM v_join v JOIN dept d ON v.dname = d.dname WHERE d.did <= 2 ORDER BY v.eid ASC",
    "SELECT eid FROM v_join WHERE eid IN (SELECT eid FROM v_nested) ORDER BY eid ASC",
    "SELECT eid FROM v_join a WHERE EXISTS (SELECT 1 FROM v_nested b WHERE b.eid = a.eid) ORDER BY eid ASC",
    "SELECT * FROM (SELECT eid, name FROM v_join WHERE dname = 'SALES') d ORDER BY eid ASC",
    "WITH c AS (SELECT eid, sal FROM emp WHERE sal >= 90) SELECT c.eid, c.sal FROM c JOIN v_join v ON c.eid = v.eid ORDER BY c.eid ASC",
    "SELECT eid FROM v_join WHERE dname = 'ENG' UNION ALL SELECT eid FROM v_join WHERE dname = 'SALES' ORDER BY eid ASC",
    "SELECT COUNT(*) AS c, SUM(total) AS s FROM v_agg",
  ]
  for q in queries {
    let ordered = !q.contains("COUNT(*) AS c, SUM(total)")
    let _ = r10_vw_assert_all_levels(db, q, ordered~)
  }

  let exp = db.explain("SELECT * FROM v_join ORDER BY eid ASC")
  assert_true(exp.contains("Project(arity="))
  assert_true(exp.contains("Scan(emp"))
  assert_true(exp.contains("Scan(dept"))
  assert_false(exp.contains("View"))

  let exp_an = db.explain("SELECT * FROM v_join ORDER BY eid ASC", analyze=true)
  assert_true(exp_an.contains("--- Execution Stats ---"))
  assert_true(exp_an.contains("output_rows=4"))

  let exp_script = db.exec_script("EXPLAIN SELECT * FROM v_join;")
  match exp_script {
    Some(res) => {
      assert_eq(res.columns[0], "plan")
      assert_eq(res.rows.length(), 1)
    }
    None => fail("Expected EXPLAIN result")
  }
  let exp_an_script = db.exec_script("EXPLAIN ANALYZE SELECT * FROM v_join;")
  match exp_an_script {
    Some(res) => assert_true(res.stats.total_work() > 0)
    None => fail("Expected EXPLAIN ANALYZE result")
  }
}

///|
test "Round 10: view used in set-op branches, derived tables, CTEs and subqueries" {
  let db = r10_vw_org_db()
  let _ = db.exec_script(
    (
      #|CREATE VIEW v_high AS SELECT eid, did, sal FROM emp WHERE sal >= 80;
      #|CREATE VIEW v_grp (did, total, n) AS SELECT did, SUM(sal), COUNT(*) FROM emp GROUP BY did;
      #|CREATE VIEW v_join AS SELECT e.eid, e.name, d.dname FROM emp e JOIN dept d ON e.did = d.did;
      #|CREATE VIEW v_nested AS SELECT eid, name, dname FROM v_join WHERE dname = 'ENG';
      #|CREATE TABLE live (id INT NOT NULL, v INT);
      #|INSERT INTO live VALUES (1, 10), (2, 20);
      #|CREATE VIEW live_sum AS SELECT COUNT(*) AS c, SUM(v) AS s FROM live;
      #|INSERT INTO live VALUES (3, 30);
    ),
  )

  let rh = r10_vw_assert_all_levels(
    db,
    "SELECT eid, did, sal FROM v_high ORDER BY eid ASC",
    ordered=true,
  )
  assert_eq(rh.rows.length(), 3)
  assert_true(@types.value_equiv(rh.rows[0][0], Int(101)))
  assert_true(@types.value_equiv(rh.rows[2][0], Int(103)))

  let rg = r10_vw_assert_all_levels(
    db,
    "SELECT did, total, n FROM v_grp ORDER BY COALESCE(did, 999) ASC",
    ordered=true,
  )
  assert_eq(rg.rows.length(), 3)
  assert_true(@types.value_equiv(rg.rows[0][0], Int(1)))
  assert_true(@types.value_equiv(rg.rows[0][1], Int(180)))
  assert_true(@types.value_equiv(rg.rows[0][2], Int(2)))
  assert_true(@types.value_equiv(rg.rows[1][0], Int(2)))
  assert_true(@types.value_equiv(rg.rows[1][1], Int(160)))
  assert_true(rg.rows[2][0] is Null)
  assert_true(@types.value_equiv(rg.rows[2][1], Int(60)))
  assert_true(@types.value_equiv(rg.rows[2][2], Int(1)))

  let rvj = r10_vw_assert_all_levels(
    db,
    "SELECT v.eid, v.name, v.dname FROM v_join v JOIN dept d ON v.dname = d.dname WHERE d.did <= 2 ORDER BY v.eid ASC",
    ordered=true,
  )
  assert_eq(rvj.rows.length(), 4)
  assert_true(@types.value_equiv(rvj.rows[0][0], Int(101)))
  assert_true(@types.value_equiv(rvj.rows[3][0], Int(104)))

  let rn = r10_vw_assert_all_levels(
    db,
    "SELECT eid, name, dname FROM v_nested ORDER BY eid ASC",
    ordered=true,
  )
  assert_eq(rn.rows.length(), 2)
  assert_true(@types.value_equiv(rn.rows[0][0], Int(101)))
  assert_true(@types.value_equiv(rn.rows[1][0], Int(102)))

  let rlive = r10_vw_assert_all_levels(
    db,
    "SELECT c, s FROM live_sum",
    ordered=false,
  )
  assert_eq(rlive.rows.length(), 1)
  assert_true(@types.value_equiv(rlive.rows[0][0], Int(3)))
  assert_true(@types.value_equiv(rlive.rows[0][1], Int(60)))

  let rset = r10_vw_assert_all_levels(
    db,
    "SELECT eid FROM v_high UNION ALL SELECT eid FROM v_nested ORDER BY eid ASC",
    ordered=true,
  )
  assert_eq(rset.rows.length(), 5)
  assert_true(@types.value_equiv(rset.rows[0][0], Int(101)))
  assert_true(@types.value_equiv(rset.rows[4][0], Int(103)))

  let rder = r10_vw_assert_all_levels(
    db,
    "SELECT * FROM (SELECT eid, name FROM v_join WHERE dname = 'SALES') d ORDER BY eid ASC",
    ordered=true,
  )
  assert_eq(rder.rows.length(), 2)
  assert_eq(rder.columns[0], "eid")
  assert_eq(rder.columns[1], "name")
  assert_true(@types.value_equiv(rder.rows[0][0], Int(103)))
  assert_true(@types.value_equiv(rder.rows[1][0], Int(104)))

  let rcte = r10_vw_assert_all_levels(
    db,
    "WITH c AS (SELECT eid FROM v_high WHERE sal >= 90) SELECT eid FROM c ORDER BY eid ASC",
    ordered=true,
  )
  assert_eq(rcte.rows.length(), 2)
  assert_true(@types.value_equiv(rcte.rows[0][0], Int(101)))
  assert_true(@types.value_equiv(rcte.rows[1][0], Int(103)))

  let rin = r10_vw_assert_all_levels(
    db,
    "SELECT eid FROM emp WHERE eid IN (SELECT eid FROM v_nested) ORDER BY eid ASC",
    ordered=true,
  )
  assert_eq(rin.rows.length(), 2)
  assert_true(@types.value_equiv(rin.rows[0][0], Int(101)))
  assert_true(@types.value_equiv(rin.rows[1][0], Int(102)))

  let rex = r10_vw_assert_all_levels(
    db,
    "SELECT eid FROM emp e WHERE EXISTS (SELECT 1 FROM v_high h WHERE h.eid = e.eid AND h.sal >= 90) ORDER BY eid ASC",
    ordered=true,
  )
  assert_eq(rex.rows.length(), 2)
  assert_true(@types.value_equiv(rex.rows[0][0], Int(101)))
  assert_true(@types.value_equiv(rex.rows[1][0], Int(103)))

  let ralias = r10_vw_assert_all_levels(
    db,
    "SELECT v.eid FROM v_high v ORDER BY v.eid ASC",
    ordered=true,
  )
  assert_eq(ralias.rows.length(), 3)
  assert_true(@types.value_equiv(ralias.rows[0][0], Int(101)))

  // View bodies cannot see outer-query CTEs (SQLite isolation).
  let _ = db.exec_script("CREATE VIEW v_cte_ref AS SELECT * FROM outer_cte;")
  assert_eq(
    r10_vw_query_error(
      db, "WITH outer_cte AS (SELECT 1 AS x) SELECT * FROM v_cte_ref",
    ),
    "BindError: Unknown table: outer_cte",
  )

  // A view body's own CTE is visible inside the view.
  let _ = db.exec_script(
    "CREATE VIEW v_inner_cte AS WITH c AS (SELECT 1 AS x) SELECT x FROM c;",
  )
  let rinner = r10_vw_assert_all_levels(
    db,
    "WITH c AS (SELECT 2 AS x) SELECT x FROM v_inner_cte",
    ordered=false,
  )
  assert_eq(rinner.rows.length(), 1)
  assert_true(@types.value_equiv(rinner.rows[0][0], Int(1)))
}
