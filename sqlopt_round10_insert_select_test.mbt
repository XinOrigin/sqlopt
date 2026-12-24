///|
/// Round 10 (`R10-W1-04`): `INSERT INTO t [(col, ...)] SELECT ...` with column
/// mapping, NULL defaults, self-reference materialization, zero-row inserts,
/// aggregate/CTE/set-op sources, atomic constraint failures, exact error
/// messages, stats invalidation/refresh, and bit-exact `O0..O8` equivalence.

///|
fn r10_is_levels() -> Array[@plan.OptLevel] {
  [
    @plan.OptLevel::O1_Rewrite,
    O2_Physical,
    O3_DPhypCBO,
    O4_Cascades,
    O5_Vectorized,
    O6_LateMat,
    O7_HolisticFusion,
    O8_CompiledPipeline,
  ]
}

///|
fn r10_is_assert_all_levels(
  db : @sqlopt.Database,
  sql_text : String,
  ordered~ : Bool,
) -> @types.QueryResult raise {
  let r0 = db.query_with_level(sql_text, O0_Baseline)
  for lv in r10_is_levels() {
    assert_true(
      @types.results_equiv(r0, db.query_with_level(sql_text, lv), ordered~),
    )
  }
  r0
}

///|
fn r10_is_err(db : @sqlopt.Database, script : String) -> String {
  try {
    let _ = db.exec_script(script)
    ""
  } catch {
    e => e.message()
  }
}

///|
fn r10_is_parse_err(sql_text : String) -> String {
  try {
    let _ = @sql.parse_sql(sql_text)
    ""
  } catch {
    e => e.message()
  }
}

///|
fn r10_is_row_str(row : Array[@types.Value]) -> String {
  let parts : Array[String] = Array(capacity=row.length())
  for v in row {
    parts.push(v.format())
  }
  parts.join(",")
}

///|
fn r10_is_rows_str(res : @types.QueryResult) -> String {
  let parts : Array[String] = Array(capacity=res.rows.length())
  for row in res.rows {
    parts.push(r10_is_row_str(row))
  }
  parts.join(";")
}

///|
fn r10_is_count(db : @sqlopt.Database, table : String) -> String raise {
  let res = r10_is_assert_all_levels(
    db,
    "SELECT COUNT(*) FROM " + table,
    ordered=true,
  )
  res.rows[0][0].format()
}

///|
test "Round 10: parser accepts INSERT ... SELECT and column lists, rejects malformed forms" {
  let stmt = @sql.parse_sql("INSERT INTO dst SELECT id, x, v FROM src")
  match stmt {
    @sql.Stmt::InsertSelect(table~, columns~, query~) => {
      assert_eq(table, "dst")
      assert_eq(columns.length(), 0)
      assert_eq(query.projections.length(), 3)
      assert_eq(query.from.length(), 1)
    }
    _ => fail("Expected InsertSelect")
  }

  let stmt_cols = @sql.parse_sql(
    "INSERT INTO dst (id, x) SELECT id, y FROM src WHERE y > 0",
  )
  match stmt_cols {
    @sql.Stmt::InsertSelect(table~, columns~, query~) => {
      assert_eq(table, "dst")
      assert_eq(columns.length(), 2)
      assert_eq(columns[0], "id")
      assert_eq(columns[1], "x")
      assert_true(query.where_clause is Some(_))
    }
    _ => fail("Expected InsertSelect with column list")
  }

  let stmt_with = @sql.parse_sql(
    "INSERT INTO dst (id) WITH c AS (SELECT 1 AS id) SELECT id FROM c",
  )
  match stmt_with {
    @sql.Stmt::InsertSelect(columns~, query~, ..) => {
      assert_eq(columns.length(), 1)
      assert_eq(query.ctes.length(), 1)
    }
    _ => fail("Expected InsertSelect with WITH")
  }

  let stmt_vals = @sql.parse_sql(
    "INSERT INTO dst (id, x) VALUES (1, 2), (3, 4)",
  )
  match stmt_vals {
    @sql.Stmt::InsertValues(table~, columns~, rows~) => {
      assert_eq(table, "dst")
      assert_eq(columns.length(), 2)
      assert_eq(columns[0], "id")
      assert_eq(columns[1], "x")
      assert_eq(rows.length(), 2)
      assert_eq(rows[0].length(), 2)
    }
    _ => fail("Expected InsertValues with column list")
  }

  let stmt_vals2 = @sql.parse_sql("INSERT INTO dst VALUES (1, 2, 3)")
  match stmt_vals2 {
    @sql.Stmt::InsertValues(columns~, rows~, ..) => {
      assert_eq(columns.length(), 0)
      assert_eq(rows.length(), 1)
    }
    _ => fail("Expected InsertValues without column list")
  }

  assert_eq(
    r10_is_parse_err("INSERT dst SELECT 1"),
    "ParseError: Expected keyword INTO",
  )
  assert_eq(
    r10_is_parse_err("INSERT INTO dst (SELECT 1)"),
    "ParseError: Expected identifier",
  )
  assert_eq(
    r10_is_parse_err("INSERT INTO dst () VALUES (1)"),
    "ParseError: Expected identifier",
  )
  assert_eq(
    r10_is_parse_err("INSERT INTO dst (id,) SELECT 1"),
    "ParseError: Expected identifier",
  )
  assert_eq(
    r10_is_parse_err("INSERT INTO dst (id) (SELECT 1)"),
    "ParseError: Expected keyword VALUES or SELECT",
  )
  assert_eq(
    r10_is_parse_err("INSERT INTO dst (id)"),
    "ParseError: Expected keyword VALUES or SELECT",
  )
  assert_eq(
    r10_is_parse_err("INSERT INTO dst (id) UPDATE x SET y = 1"),
    "ParseError: Expected keyword VALUES or SELECT",
  )
  assert_eq(
    r10_is_parse_err("EXPLAIN INSERT INTO dst SELECT 1"),
    "ParseError: Expected keyword SELECT",
  )
  let sel_err = try {
    let _ = @sql.parse_select_sql("INSERT INTO dst SELECT 1")
    ""
  } catch {
    e => e.message()
  }
  assert_eq(sel_err, "ParseError: Expected a SELECT statement")
}

///|
test "Round 10: INSERT ... SELECT basic, column list, NULL defaults and self-reference materialization" {
  let db = @sqlopt.Database::new()
  let _ = db.exec_script(
    (
      #|CREATE TABLE src (id INT NOT NULL, x INT, v TEXT);
      #|INSERT INTO src VALUES (1, 10, 'a'), (2, 20, 'b'), (3, 30, 'c');
      #|CREATE TABLE dst (id INT NOT NULL, x INT, v TEXT);
      #|INSERT INTO dst SELECT id, x, v FROM src;
    ),
  )
  let r_basic = r10_is_assert_all_levels(
    db,
    "SELECT * FROM dst ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r_basic.columns.length(), 3)
  assert_eq(r_basic.columns[0], "id")
  assert_eq(r_basic.columns[1], "x")
  assert_eq(r_basic.columns[2], "v")
  assert_eq(r10_is_rows_str(r_basic), "1,10,a;2,20,b;3,30,c")

  // INSERT ... SELECT does not update `last`; a following SELECT does.
  let _ = db.exec_script("CREATE TABLE dst_none (id INT NOT NULL);")
  let res_none = db.exec_script("INSERT INTO dst_none SELECT id FROM src;")
  assert_true(res_none is None)
  let res_sel = db.exec_script(
    "INSERT INTO dst_none SELECT id FROM src; SELECT COUNT(*) FROM dst_none;",
  )
  match res_sel {
    Some(r) => assert_eq(r.rows[0][0].format(), "6")
    None => fail("Expected final SELECT result")
  }

  // Column list with omitted nullable column defaulting to NULL.
  let _ = db.exec_script(
    (
      #|CREATE TABLE dst_cols (id INT NOT NULL, x INT, v TEXT);
      #|INSERT INTO dst_cols (id, x) SELECT id, x + 100 FROM src;
    ),
  )
  let r_cols = r10_is_assert_all_levels(
    db,
    "SELECT * FROM dst_cols ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r10_is_rows_str(r_cols), "1,110,NULL;2,120,NULL;3,130,NULL")

  // Column list reordered relative to target schema.
  let _ = db.exec_script(
    (
      #|CREATE TABLE dst_reorder (id INT NOT NULL, x INT, v TEXT);
      #|INSERT INTO dst_reorder (v, id) SELECT v, id FROM src;
    ),
  )
  let r_reorder = r10_is_assert_all_levels(
    db,
    "SELECT * FROM dst_reorder ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r10_is_rows_str(r_reorder), "1,NULL,a;2,NULL,b;3,NULL,c")

  // Omitted NOT NULL column violates constraint.
  let _ = db.exec_script(
    "CREATE TABLE dst_nn (id INT NOT NULL, v INT NOT NULL);",
  )
  assert_eq(
    r10_is_err(db, "INSERT INTO dst_nn (id) SELECT id FROM src"),
    "ExecError: NULL value violates NOT NULL on column 'dst_nn.v'",
  )
  assert_eq(r10_is_count(db, "dst_nn"), "0")

  // Self-reference materialization: source snapshot is fully materialized.
  let _ = db.exec_script(
    (
      #|CREATE TABLE self_t (id INT NOT NULL, v INT);
      #|INSERT INTO self_t VALUES (1, 10), (2, 20);
      #|INSERT INTO self_t SELECT * FROM self_t;
    ),
  )
  let r_self = r10_is_assert_all_levels(
    db,
    "SELECT id, v FROM self_t ORDER BY id ASC, v ASC",
    ordered=true,
  )
  assert_eq(r10_is_rows_str(r_self), "1,10;1,10;2,20;2,20")

  let _ = db.exec_script(
    "INSERT INTO self_t SELECT id + 10, v * 2 FROM self_t;",
  )
  let r_self2 = r10_is_assert_all_levels(
    db,
    "SELECT id, v FROM self_t ORDER BY id ASC, v ASC",
    ordered=true,
  )
  assert_eq(
    r10_is_rows_str(r_self2),
    "1,10;1,10;2,20;2,20;11,20;11,20;12,40;12,40",
  )

  // A117: self-insert with expressions + zero-row insert.
  let db_a117 = @sqlopt.Database::new()
  let _ = db_a117.exec_script(
    (
      #|CREATE TABLE adv_ins_3 (id INT NOT NULL, v INT);
      #|INSERT INTO adv_ins_3 VALUES (1,10),(2,20);
      #|INSERT INTO adv_ins_3 SELECT id + 10, v * 2 FROM adv_ins_3;
      #|INSERT INTO adv_ins_3 SELECT id, v FROM adv_ins_3 WHERE 1 = 0;
    ),
  )
  let r_a117 = r10_is_assert_all_levels(
    db_a117,
    "SELECT id, v FROM adv_ins_3 ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r10_is_rows_str(r_a117), "1,10;2,20;11,20;12,40")
}

///|
test "Round 10: INSERT ... SELECT with joins, aggregates, CTE, set ops and ORDER BY/LIMIT" {
  let db = @sqlopt.Database::new()
  let _ = db.exec_script(
    (
      #|CREATE TABLE emp (eid INT NOT NULL, did INT, sal INT);
      #|CREATE TABLE dept (did INT NOT NULL, dname TEXT);
      #|INSERT INTO emp VALUES (1, 10, 100), (2, 10, 200), (3, 20, 300), (4, NULL, 400);
      #|INSERT INTO dept VALUES (10, 'ENG'), (20, 'SALES');
    ),
  )

  let _ = db.exec_script(
    (
      #|CREATE TABLE dst_join (eid INT NOT NULL, dname TEXT, sal INT);
      #|INSERT INTO dst_join
      #|SELECT e.eid, d.dname, e.sal
      #|FROM emp e JOIN dept d ON e.did = d.did
      #|ORDER BY e.eid ASC;
    ),
  )
  let r_join = r10_is_assert_all_levels(
    db,
    "SELECT eid, dname, sal FROM dst_join ORDER BY eid ASC",
    ordered=true,
  )
  assert_eq(r10_is_rows_str(r_join), "1,ENG,100;2,ENG,200;3,SALES,300")

  let _ = db.exec_script(
    (
      #|CREATE TABLE dst_agg (did INT, total INT, n INT);
      #|INSERT INTO dst_agg
      #|SELECT did, SUM(sal), COUNT(*)
      #|FROM emp
      #|GROUP BY did
      #|HAVING COUNT(*) >= 1
      #|ORDER BY did ASC;
    ),
  )
  let r_agg = r10_is_assert_all_levels(
    db,
    "SELECT did, total, n FROM dst_agg ORDER BY did ASC",
    ordered=true,
  )
  assert_eq(r10_is_rows_str(r_agg), "10,300,2;20,300,1;NULL,400,1")

  let _ = db.exec_script(
    (
      #|CREATE TABLE dst_cte (id INT NOT NULL, v INT);
      #|INSERT INTO dst_cte
      #|WITH base AS (SELECT eid, sal FROM emp WHERE sal >= 200)
      #|SELECT eid, sal FROM base ORDER BY eid ASC;
    ),
  )
  let r_cte = r10_is_assert_all_levels(
    db,
    "SELECT id, v FROM dst_cte ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r10_is_rows_str(r_cte), "2,200;3,300;4,400")

  let _ = db.exec_script(
    (
      #|CREATE TABLE dst_union (id INT NOT NULL);
      #|INSERT INTO dst_union
      #|SELECT eid FROM emp WHERE eid <= 2
      #|UNION ALL
      #|SELECT eid FROM emp WHERE eid >= 2
      #|ORDER BY eid ASC;
    ),
  )
  let r_union = r10_is_assert_all_levels(
    db,
    "SELECT id FROM dst_union ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r10_is_rows_str(r_union), "1;2;2;3;4")

  let _ = db.exec_script(
    (
      #|CREATE TABLE dst_union_d (id INT NOT NULL);
      #|INSERT INTO dst_union_d
      #|SELECT eid FROM emp WHERE eid <= 2
      #|UNION
      #|SELECT eid FROM emp WHERE eid >= 2
      #|ORDER BY eid ASC;
    ),
  )
  let r_union_d = r10_is_assert_all_levels(
    db,
    "SELECT id FROM dst_union_d ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r10_is_rows_str(r_union_d), "1;2;3;4")

  let _ = db.exec_script(
    (
      #|CREATE TABLE dst_top (did INT, sal INT);
      #|INSERT INTO dst_top
      #|SELECT DISTINCT did, sal FROM emp
      #|ORDER BY sal DESC LIMIT 2 OFFSET 1;
    ),
  )
  let r_top = r10_is_assert_all_levels(
    db,
    "SELECT did, sal FROM dst_top ORDER BY sal DESC",
    ordered=true,
  )
  assert_eq(r10_is_rows_str(r_top), "20,300;10,200")
}

///|
test "Round 10: INSERT ... SELECT arity mismatch, unknown column, duplicate column and NOT NULL/type errors" {
  let db = @sqlopt.Database::new()
  let _ = db.exec_script(
    (
      #|CREATE TABLE dst (id INT NOT NULL, x INT, v TEXT);
      #|CREATE TABLE src (id INT NOT NULL, x INT, v TEXT);
      #|INSERT INTO src VALUES (1, 10, 'a'), (2, 20, 'b');
    ),
  )

  assert_eq(
    r10_is_err(db, "INSERT INTO dst SELECT id FROM src"),
    "BindError: table dst has 3 columns but 1 values were supplied",
  )
  assert_eq(
    r10_is_err(db, "INSERT INTO dst SELECT id, x FROM src"),
    "BindError: table dst has 3 columns but 2 values were supplied",
  )
  assert_eq(
    r10_is_err(db, "INSERT INTO dst (id, x) SELECT id FROM src"),
    "BindError: 1 values for 2 columns",
  )
  assert_eq(
    r10_is_err(db, "INSERT INTO dst (id, x) SELECT id, x, v FROM src"),
    "BindError: 3 values for 2 columns",
  )
  assert_eq(
    r10_is_err(db, "INSERT INTO dst (id, z) SELECT id, x FROM src"),
    "BindError: table dst has no column named z",
  )
  assert_eq(
    r10_is_err(db, "INSERT INTO dst (id, id) SELECT id, x FROM src"),
    "BindError: duplicate column name in INSERT: id",
  )
  assert_eq(
    r10_is_err(db, "INSERT INTO dst (id, x) SELECT id, v FROM src"),
    "ExecError: Type mismatch on column 'dst.x'",
  )
  assert_eq(
    r10_is_err(db, "INSERT INTO dst (x) SELECT x FROM src"),
    "ExecError: NULL value violates NOT NULL on column 'dst.id'",
  )
  assert_eq(
    r10_is_err(db, "INSERT INTO dst SELECT *"),
    "BindError: SELECT * requires a FROM clause",
  )
  assert_eq(
    r10_is_err(db, "INSERT INTO dst (id, x) SELECT *"),
    "BindError: SELECT * requires a FROM clause",
  )
  assert_eq(
    r10_is_err(db, "INSERT INTO dst SELECT * FROM missing"),
    "BindError: Unknown table: missing",
  )

  // Zero-row source: no error, no rows; arity/column checks still run.
  let _ = db.exec_script(
    "INSERT INTO dst (id, x) SELECT id, x FROM src WHERE 1 = 0;",
  )
  assert_eq(r10_is_count(db, "dst"), "0")
  assert_eq(
    r10_is_err(db, "INSERT INTO dst (id, x) SELECT id FROM src WHERE 1 = 0"),
    "BindError: 1 values for 2 columns",
  )
  assert_eq(
    r10_is_err(db, "INSERT INTO dst SELECT id FROM src WHERE 1 = 0"),
    "BindError: table dst has 3 columns but 1 values were supplied",
  )
  assert_eq(
    r10_is_err(db, "INSERT INTO dst (id, z) SELECT id, x FROM src WHERE 1 = 0"),
    "BindError: table dst has no column named z",
  )
  assert_eq(r10_is_count(db, "dst"), "0")

  // Valid insert after all rejected attempts.
  let _ = db.exec_script("INSERT INTO dst (id, x) SELECT id, x FROM src;")
  let r_ok = r10_is_assert_all_levels(
    db,
    "SELECT id, x, v FROM dst ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r10_is_rows_str(r_ok), "1,10,NULL;2,20,NULL")
}

///|
test "Round 10: INSERT ... SELECT atomicity on mid-batch constraint violation" {
  let db = @sqlopt.Database::new()
  let _ = db.exec_script(
    (
      #|CREATE TABLE dst (id INT NOT NULL, x INT, v TEXT);
      #|CREATE TABLE src (id INT, x INT, v TEXT);
      #|INSERT INTO src VALUES (1, 10, 'a'), (NULL, 20, 'b'), (3, 30, 'c');
    ),
  )

  assert_eq(
    r10_is_err(db, "INSERT INTO dst SELECT id, x, v FROM src"),
    "ExecError: NULL value violates NOT NULL on column 'dst.id'",
  )
  assert_eq(r10_is_count(db, "dst"), "0")

  let _ = db.exec_script(
    (
      #|CREATE TABLE dst2 (id INT NOT NULL, x INT);
      #|CREATE TABLE src2 (id INT NOT NULL, x INT);
      #|INSERT INTO src2 VALUES (1, 10), (2, 20), (3, 30);
    ),
  )
  assert_eq(
    r10_is_err(
      db, "INSERT INTO dst2 SELECT id, x FROM src2 WHERE id = 1 UNION ALL SELECT 2, 'bad'",
    ),
    "ExecError: Type mismatch on column 'dst2.x'",
  )
  assert_eq(r10_is_count(db, "dst2"), "0")

  // INSERT ... VALUES is atomic too (both arity and constraint failures).
  assert_eq(
    r10_is_err(db, "INSERT INTO dst VALUES (1, 10, 'ok'), (NULL, 20, 'bad')"),
    "ExecError: NULL value violates NOT NULL on column 'dst.id'",
  )
  assert_eq(r10_is_count(db, "dst"), "0")
  assert_eq(
    r10_is_err(db, "INSERT INTO dst (id, x) VALUES (1, 10), (NULL, 20)"),
    "ExecError: NULL value violates NOT NULL on column 'dst.id'",
  )
  assert_eq(r10_is_count(db, "dst"), "0")

  // A failed batch after a successful insert leaves prior rows intact.
  let _ = db.exec_script(
    "INSERT INTO dst VALUES (1, 10, 'ok'), (2, 20, 'ok2');",
  )
  assert_eq(r10_is_count(db, "dst"), "2")
  assert_eq(
    r10_is_err(db, "INSERT INTO dst SELECT id + 10, x, v FROM src"),
    "ExecError: NULL value violates NOT NULL on column 'dst.id'",
  )
  assert_eq(r10_is_count(db, "dst"), "2")
  let r_after = r10_is_assert_all_levels(
    db,
    "SELECT id, x, v FROM dst ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r10_is_rows_str(r_after), "1,10,ok;2,20,ok2")
}

///|
test "Round 10: INSERT ... SELECT into view rejection and unknown table error" {
  let db = @sqlopt.Database::new()
  let _ = db.exec_script(
    (
      #|CREATE TABLE base (id INT NOT NULL);
      #|INSERT INTO base VALUES (1), (2);
    ),
  )
  let _ = db.catalog.create_view("v", [], "SELECT id FROM base")
  assert_eq(
    r10_is_err(db, "INSERT INTO v SELECT id FROM base"),
    "BindError: cannot modify v because it is a view",
  )
  assert_eq(
    r10_is_err(db, "INSERT INTO v VALUES (1)"),
    "BindError: cannot modify v because it is a view",
  )
  assert_eq(
    r10_is_err(db, "INSERT INTO V SELECT 1"),
    "BindError: cannot modify v because it is a view",
  )
  assert_eq(
    r10_is_err(db, "INSERT INTO missing SELECT 1"),
    "BindError: Unknown table in INSERT: missing",
  )
  assert_eq(
    r10_is_err(db, "INSERT INTO missing VALUES (1)"),
    "BindError: Unknown table in INSERT: missing",
  )
  assert_eq(
    r10_is_err(db, "INSERT INTO missing (id) SELECT 1"),
    "BindError: Unknown table in INSERT: missing",
  )
  assert_eq(r10_is_count(db, "base"), "2")
}

///|
test "Round 10: INSERT INTO t (cols) VALUES ... column mapping and defaults" {
  let db = @sqlopt.Database::new()
  let _ = db.exec_script(
    (
      #|CREATE TABLE dst (id INT NOT NULL, x INT, v TEXT);
      #|INSERT INTO dst (id, x) VALUES (1, 2), (3, 4);
    ),
  )
  let r1 = r10_is_assert_all_levels(
    db,
    "SELECT id, x, v FROM dst ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r10_is_rows_str(r1), "1,2,NULL;3,4,NULL")

  let _ = db.exec_script(
    (
      #|INSERT INTO dst (v, id) VALUES ('a', 5), ('b', 6);
      #|INSERT INTO dst (id) VALUES (7);
      #|INSERT INTO dst (id, x) VALUES (8, 2 + 3);
    ),
  )
  let r2 = r10_is_assert_all_levels(
    db,
    "SELECT id, x, v FROM dst ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(
    r10_is_rows_str(r2),
    "1,2,NULL;3,4,NULL;5,NULL,a;6,NULL,b;7,NULL,NULL;8,5,NULL",
  )

  assert_eq(
    r10_is_err(db, "INSERT INTO dst (id, x) VALUES (1)"),
    "BindError: 1 values for 2 columns",
  )
  assert_eq(
    r10_is_err(db, "INSERT INTO dst (id, x) VALUES (1, 2, 3)"),
    "BindError: 3 values for 2 columns",
  )
  assert_eq(
    r10_is_err(db, "INSERT INTO dst VALUES (1, 2)"),
    "ExecError: Row arity mismatch on table 'dst': expected 3, got 2",
  )
  assert_eq(
    r10_is_err(db, "INSERT INTO dst (id, z) VALUES (1, 2)"),
    "BindError: table dst has no column named z",
  )
  assert_eq(
    r10_is_err(db, "INSERT INTO dst (id, id) VALUES (1, 2)"),
    "BindError: duplicate column name in INSERT: id",
  )
  assert_eq(
    r10_is_err(db, "INSERT INTO dst (id, x) VALUES (1, 'bad')"),
    "ExecError: Type mismatch on column 'dst.x'",
  )
  assert_eq(
    r10_is_err(db, "INSERT INTO dst (id, x) VALUES (9, 1), (NULL, 2)"),
    "ExecError: NULL value violates NOT NULL on column 'dst.id'",
  )
  assert_eq(r10_is_count(db, "dst"), "6")

  let _ = db.exec_script(
    "CREATE TABLE dst_nn (id INT NOT NULL, v INT NOT NULL);",
  )
  assert_eq(
    r10_is_err(db, "INSERT INTO dst_nn (id) VALUES (1)"),
    "ExecError: NULL value violates NOT NULL on column 'dst_nn.v'",
  )
  assert_eq(r10_is_count(db, "dst_nn"), "0")
}

///|
test "Round 10: INSERT ... SELECT followed by live catalog queries across O0..O8" {
  let db = @sqlopt.Database::new()
  let _ = db.exec_script(
    (
      #|CREATE TABLE src (id INT NOT NULL, grp TEXT, v INT);
      #|INSERT INTO src VALUES (1, 'A', 10), (2, 'A', 20), (3, 'B', 30), (4, NULL, 40);
      #|CREATE TABLE dst (id INT NOT NULL, grp TEXT, v INT);
      #|INSERT INTO dst SELECT id, grp, v FROM src WHERE v >= 20;
      #|ANALYZE;
    ),
  )
  assert_true(db.stats.tables.get("dst") is Some(_))

  let _ = db.exec_script(
    (
      #|CREATE TABLE agg (grp TEXT, total INT, n INT);
      #|INSERT INTO agg SELECT grp, SUM(v), COUNT(*) FROM src GROUP BY grp;
      #|ANALYZE agg;
    ),
  )
  let r_agg = r10_is_assert_all_levels(
    db,
    "SELECT grp, total, n FROM agg ORDER BY COALESCE(grp, 'zzz') ASC",
    ordered=true,
  )
  assert_eq(r10_is_rows_str(r_agg), "A,30,2;B,30,1;NULL,40,1")

  // Insert invalidates target stats; ANALYZE rebuilds them.
  let _ = db.exec_script(
    "INSERT INTO dst SELECT id + 10, grp, v * 2 FROM dst WHERE id <= 3;",
  )
  assert_true(db.stats.tables.get("dst") is None)
  let r_dst = r10_is_assert_all_levels(
    db,
    "SELECT id, grp, v FROM dst ORDER BY id ASC",
    ordered=true,
  )
  assert_eq(r10_is_rows_str(r_dst), "2,A,20;3,B,30;4,NULL,40;12,A,40;13,B,60")

  // Zero-row insert leaves table and existing stats untouched.
  let _ = db.exec_script("ANALYZE dst;")
  assert_true(db.stats.tables.get("dst") is Some(_))
  let _ = db.exec_script(
    "INSERT INTO dst SELECT id, grp, v FROM dst WHERE 1 = 0;",
  )
  assert_eq(r10_is_count(db, "dst"), "5")
  assert_true(db.stats.tables.get("dst") is Some(_))

  // Non-zero insert invalidates again; ANALYZE refreshes row_count.
  let _ = db.exec_script(
    "INSERT INTO dst SELECT id + 100, grp, v FROM dst WHERE id = 2;",
  )
  assert_true(db.stats.tables.get("dst") is None)
  let _ = db.exec_script("ANALYZE dst;")
  match db.stats.tables.get("dst") {
    Some(ts) => assert_eq(ts.row_count, 6)
    None => fail("Expected refreshed stats after ANALYZE")
  }

  let r_join = r10_is_assert_all_levels(
    db,
    "SELECT d.id, d.grp, s.v FROM dst d JOIN src s ON d.id = s.id ORDER BY d.id ASC",
    ordered=true,
  )
  assert_eq(r10_is_rows_str(r_join), "2,A,20;3,B,30;4,NULL,40")

  let r_live_agg = r10_is_assert_all_levels(
    db,
    "SELECT grp, COUNT(*) AS c, SUM(v) AS s FROM dst GROUP BY grp ORDER BY COALESCE(grp, 'zzz') ASC",
    ordered=true,
  )
  assert_eq(r10_is_rows_str(r_live_agg), "A,3,80;B,2,90;NULL,1,40")
}
