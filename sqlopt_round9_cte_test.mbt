///|
/// Round 9 (`C17` — Non-Recursive CTE `WITH` Support):
/// 1. Parser/AST: single & chained `WITH name AS (SELECT ...)`, nested `WITH`,
///    `EXPLAIN WITH ...`, and CTE inside `FROM` / `IN` / `EXISTS` subqueries.
/// 2. Binder: CTE references inline as derived tables with fresh `ColId`/`rel_id`
///    per reference (self-joins of the same CTE), CTE shadowing base tables,
///    forward references (SQLite semantics), and circular-reference rejection.
/// 3. Bit-exact `O0_Baseline === ... === O7_HolisticFusion` equivalence across
///    filters, joins, aggregates, `HAVING`, `ORDER BY`, `LIMIT`/`OFFSET`, `DISTINCT`,
///    outer joins, NULLs, and 3VL predicates.
/// 4. `EXPLAIN` / `EXPLAIN ANALYZE` support for `WITH` queries.

///|
fn r9_as_int(v : @types.Value) -> Int32 {
  match v {
    Int(i) => i
    _ => abort("Expected Int value")
  }
}

///|
fn r9_assert_equiv_all(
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
    ] {
    assert_true(
      @types.results_equiv(r0, db7.query_with_level(sql_text, lv), ordered~),
    )
  }
  r7
}

///|
fn r9_setup_dbs() -> (@sqlopt.Database, @sqlopt.Database) raise {
  let db0 = @sqlopt.Database::new(level=O0_Baseline)
  let db7 = @sqlopt.Database::new(level=O7_HolisticFusion)
  let script =
    #|CREATE TABLE dept (d_id INT NOT NULL, d_name TEXT NOT NULL, budget FLOAT);
    #|CREATE TABLE emp (e_id INT NOT NULL, d_id INT, name TEXT NOT NULL, salary INT, active BOOL, tier TEXT);
    #|INSERT INTO dept VALUES (1, 'ENG', 500.5), (2, 'SALES', 0.0), (3, 'GHOST', NULL), (4, 'IDLE', -25.0);
    #|INSERT INTO emp VALUES
    #|  (101, 1, 'Alice', 120, TRUE, 'SR'),
    #|  (102, 1, 'Bob', 80, TRUE, 'JR'),
    #|  (103, 1, 'Cara', NULL, FALSE, NULL),
    #|  (104, 2, 'Dan', 200, TRUE, 'SR'),
    #|  (105, 4, 'Eve', 90, FALSE, 'MID'),
    #|  (106, NULL, 'Orphan', 150, NULL, NULL);
    #|ANALYZE;
  let _ = db0.exec_script(script)
  let _ = db7.exec_script(script)
  (db0, db7)
}

///|
test "Round 9 C17: parser accepts WITH, chained CTEs, nested WITH, EXPLAIN WITH" {
  let sel = @sql.parse_select_sql(
    "WITH a AS (SELECT x FROM t), b AS (SELECT x FROM a) SELECT * FROM b",
  )
  assert_eq(sel.ctes.length(), 2)
  assert_eq(sel.ctes[0].name, "a")
  assert_eq(sel.ctes[1].name, "b")
  assert_eq(sel.ctes[1].query.from.length(), 1)

  let nested = @sql.parse_select_sql(
    "WITH outer_cte AS (WITH inner_cte AS (SELECT 1 AS x) SELECT x FROM inner_cte) SELECT * FROM outer_cte",
  )
  assert_eq(nested.ctes.length(), 1)
  assert_eq(nested.ctes[0].query.ctes.length(), 1)
  assert_eq(nested.ctes[0].query.ctes[0].name, "inner_cte")

  let stmt = @sql.parse_sql("EXPLAIN WITH c AS (SELECT 1 AS x) SELECT * FROM c")
  assert_true(stmt is @sql.Stmt::Explain(analyze=false, _))
  match stmt {
    @sql.Stmt::Explain(analyze=false, explain_sel) =>
      assert_eq(explain_sel.ctes.length(), 1)
    _ => fail("Expected Explain statement")
  }

  let stmt_script = @sql.parse_script(
    "WITH c AS (SELECT 1 AS x) SELECT * FROM c; EXPLAIN ANALYZE WITH d AS (SELECT 2 AS y) SELECT * FROM d;",
  )
  assert_eq(stmt_script.length(), 2)
  assert_true(stmt_script[0] is @sql.Stmt::Select(_))
  assert_true(stmt_script[1] is @sql.Stmt::Explain(analyze=true, _))
}

///|
test "Round 9 C17: basic, chained, self-joined and aggregated CTEs are bit-exact O0..O7" {
  let (db0, db7) = r9_setup_dbs()

  // 1. Single CTE + join to base table
  let q_basic =
    #|WITH high_earners AS (
    #|  SELECT e_id, d_id, salary FROM emp WHERE salary >= 100
    #|)
    #|SELECT h.e_id, h.salary, d.d_name
    #|FROM high_earners h
    #|JOIN dept d ON h.d_id = d.d_id
    #|ORDER BY h.e_id ASC
  let r_basic = r9_assert_equiv_all(db0, db7, q_basic, ordered=true)
  assert_eq(r_basic.rows.length(), 2)
  assert_eq(r9_as_int(r_basic.rows[0][0]), 101)
  assert_eq(r9_as_int(r_basic.rows[1][0]), 104)

  // 2. Chained CTE (cte2 references cte1) + GROUP BY + HAVING
  let q_chain =
    #|WITH dept_totals AS (
    #|  SELECT d_id, COUNT(*) AS cnt, SUM(salary) AS total
    #|  FROM emp
    #|  WHERE d_id IS NOT NULL
    #|  GROUP BY d_id
    #|),
    #|big_depts AS (
    #|  SELECT d_id, cnt, total FROM dept_totals WHERE cnt >= 2
    #|)
    #|SELECT b.d_id, b.cnt, b.total
    #|FROM big_depts b
    #|ORDER BY b.d_id ASC
  let r_chain = r9_assert_equiv_all(db0, db7, q_chain, ordered=true)
  assert_eq(r_chain.rows.length(), 1)
  assert_eq(r9_as_int(r_chain.rows[0][0]), 1)
  assert_eq(r9_as_int(r_chain.rows[0][1]), 3)
  assert_eq(r9_as_int(r_chain.rows[0][2]), 200)

  // 3. Same CTE referenced twice (self-join with aliases -> fresh ColIds per ref)
  let q_self =
    #|WITH emp_pairs AS (
    #|  SELECT e_id, d_id FROM emp WHERE d_id IS NOT NULL
    #|)
    #|SELECT a.e_id AS e1, b.e_id AS e2
    #|FROM emp_pairs a
    #|JOIN emp_pairs b ON a.d_id = b.d_id AND a.e_id < b.e_id
    #|ORDER BY a.e_id ASC, b.e_id ASC
  let r_self = r9_assert_equiv_all(db0, db7, q_self, ordered=true)
  assert_eq(r_self.rows.length(), 3)

  // 4. CTE with ORDER BY + LIMIT + outer aggregate
  let q_top =
    #|WITH top_sal AS (
    #|  SELECT e_id, salary FROM emp WHERE salary IS NOT NULL ORDER BY salary DESC LIMIT 3
    #|)
    #|SELECT COUNT(*) AS n, SUM(salary) AS s FROM top_sal
  let r_top = r9_assert_equiv_all(db0, db7, q_top, ordered=false)
  assert_eq(r_top.rows.length(), 1)
  assert_eq(r9_as_int(r_top.rows[0][0]), 3)
  assert_eq(r9_as_int(r_top.rows[0][1]), 470)

  // 5. CTE with DISTINCT + outer WHERE / 3VL
  let q_distinct =
    #|WITH active_emp AS (
    #|  SELECT DISTINCT d_id, active FROM emp WHERE active = TRUE
    #|)
    #|SELECT a.d_id, COUNT(*) AS c
    #|FROM active_emp a
    #|WHERE a.d_id IS NOT NULL
    #|GROUP BY a.d_id
    #|ORDER BY a.d_id ASC
  let _ = r9_assert_equiv_all(db0, db7, q_distinct, ordered=true)

  // 6. CTE with LEFT JOIN + NULL handling + COALESCE
  let q_left =
    #|WITH dept_emp AS (
    #|  SELECT d.d_id, d.d_name, e.e_id, e.salary
    #|  FROM dept d
    #|  LEFT JOIN emp e ON d.d_id = e.d_id
    #|)
    #|SELECT d_id, d_name, COUNT(*) AS rows_all, COUNT(e_id) AS matched, COALESCE(SUM(salary), 0) AS sal
    #|FROM dept_emp
    #|GROUP BY d_id, d_name
    #|ORDER BY d_id ASC
  let _ = r9_assert_equiv_all(db0, db7, q_left, ordered=true)
}

///|
test "Round 9 C17: CTE shadowing, forward refs, nested subqueries, wildcard & errors" {
  let (db0, db7) = r9_setup_dbs()

  // 1. CTE shadows base table name
  let q_shadow =
    #|WITH dept AS (SELECT 42 AS v)
    #|SELECT d.v FROM dept d
  let r_shadow = r9_assert_equiv_all(db0, db7, q_shadow, ordered=false)
  assert_eq(r_shadow.rows.length(), 1)
  assert_eq(r9_as_int(r_shadow.rows[0][0]), 42)

  // 2. Forward reference between CTEs (SQLite non-recursive semantics)
  let q_forward =
    #|WITH a AS (SELECT e_id FROM b), b AS (SELECT e_id FROM emp WHERE e_id = 101)
    #|SELECT e_id FROM a
  let r_forward = r9_assert_equiv_all(db0, db7, q_forward, ordered=false)
  assert_eq(r_forward.rows.length(), 1)
  assert_eq(r9_as_int(r_forward.rows[0][0]), 101)

  // 3. CTE referenced inside FROM subquery, IN subquery and EXISTS subquery
  let q_sub_from =
    #|WITH c AS (SELECT e_id, d_id FROM emp WHERE salary >= 100)
    #|SELECT x.e_id FROM (SELECT e_id FROM c WHERE d_id IS NOT NULL) AS x ORDER BY x.e_id ASC
  let _ = r9_assert_equiv_all(db0, db7, q_sub_from, ordered=true)

  let q_sub_in =
    #|SELECT e_id FROM emp
    #|WHERE d_id IN (WITH d AS (SELECT d_id FROM dept WHERE budget > 0) SELECT d_id FROM d)
    #|ORDER BY e_id ASC
  let _ = r9_assert_equiv_all(db0, db7, q_sub_in, ordered=true)

  let q_sub_exists =
    #|WITH c AS (SELECT d_id FROM dept WHERE budget > 0)
    #|SELECT e.e_id FROM emp e
    #|WHERE EXISTS (SELECT 1 FROM c WHERE c.d_id = e.d_id)
    #|ORDER BY e.e_id ASC
  let _ = r9_assert_equiv_all(db0, db7, q_sub_exists, ordered=true)

  // 4. Wildcard projections from CTE
  let q_wild =
    #|WITH c AS (SELECT e_id, name, tier FROM emp WHERE active = TRUE)
    #|SELECT * FROM c ORDER BY e_id ASC
  let _ = r9_assert_equiv_all(db0, db7, q_wild, ordered=true)

  // 5. Unused CTE is not evaluated (matches SQLite lazy CTE validation)
  let q_unused = "WITH unused AS (SELECT * FROM missing_table) SELECT 1 AS one"
  let r_unused = r9_assert_equiv_all(db0, db7, q_unused, ordered=false)
  assert_eq(r_unused.rows.length(), 1)
  assert_eq(r9_as_int(r_unused.rows[0][0]), 1)

  // 6. Unknown CTE reference raises BindError
  let err_unknown = try {
    let _ = db7.query("WITH c AS (SELECT 1 AS x) SELECT * FROM nope")
    ""
  } catch {
    e => e.message()
  }
  assert_true(err_unknown.contains("Unknown table"))

  // 7. Circular CTE reference raises BindError
  let err_circ = try {
    let _ = db7.query(
      "WITH a AS (SELECT * FROM b), b AS (SELECT * FROM a) SELECT * FROM a",
    )
    ""
  } catch {
    e => e.message()
  }
  assert_true(err_circ.contains("Circular CTE reference"))

  let err_self = try {
    let _ = db7.query("WITH a AS (SELECT * FROM a) SELECT * FROM a")
    ""
  } catch {
    e => e.message()
  }
  assert_true(err_self.contains("Circular CTE reference"))
}

///|
test "Round 9 C17: EXPLAIN and EXPLAIN ANALYZE support WITH queries" {
  let (db0, db7) = r9_setup_dbs()
  let q =
    #|WITH high_earners AS (
    #|  SELECT e_id, d_id, salary FROM emp WHERE salary >= 100
    #|)
    #|SELECT h.e_id, d.d_name
    #|FROM high_earners h
    #|JOIN dept d ON h.d_id = d.d_id
    #|ORDER BY h.e_id ASC
  let plan = db7.explain(q, analyze=true)
  assert_true(plan.contains("Optimization Level: O7_HolisticFusion"))
  assert_true(plan.contains("--- Logical Plan ---"))
  assert_true(plan.contains("--- Physical Plan ---"))
  assert_true(plan.contains("--- Execution Stats ---"))
  assert_true(plan.contains("output_rows=2"))

  let res = db7.exec_script("EXPLAIN " + q)
  match res {
    Some(r) => {
      assert_eq(r.columns.length(), 1)
      assert_eq(r.columns[0], "plan")
      assert_eq(r.rows.length(), 1)
      match r.rows[0][0] {
        Str(text) => {
          assert_true(text.contains("Scan(") || text.contains("ColScan("))
          assert_true(text.contains("Project"))
        }
        _ => fail("Expected plan text")
      }
    }
    None => fail("Expected EXPLAIN result")
  }

  // EXPLAIN ANALYZE via script must execute and match query output rows
  let res_analyze = db7.exec_script("EXPLAIN ANALYZE " + q)
  match res_analyze {
    Some(r) =>
      match r.rows[0][0] {
        Str(text) => assert_true(text.contains("output_rows=2"))
        _ => fail("Expected plan text")
      }
    None => fail("Expected EXPLAIN ANALYZE result")
  }

  // EXPLAIN at O0_Baseline also works
  let plan0 = db0.explain(q, level=O0_Baseline)
  assert_true(plan0.contains("Optimization Level: O0_Baseline"))
}
