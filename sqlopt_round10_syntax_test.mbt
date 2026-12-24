///|
/// Round 10 (`R10-W1-08`): syntax closure for `WITH c(x) AS` column aliases,
/// `WITH RECURSIVE` linear recursion (A161-A164), `UNION/INTERSECT/EXCEPT
/// DISTINCT` standard aliases, `SELECT *` without `FROM`, and compound
/// `ORDER BY` leftmost-branch resolution. Every query is checked for bit-exact
/// `O0 === ... === O8` equivalence.

///|
fn r10_sx_as_int(v : @types.Value) -> Int32 {
  match v {
    Int(i) => i
    _ => abort("Expected Int value")
  }
}

///|
fn r10_sx_as_str(v : @types.Value) -> String {
  match v {
    Str(s) => s
    _ => abort("Expected Str value")
  }
}

///|
fn r10_sx_err(f : () -> Unit raise @types.SqlOptError) -> String {
  try {
    f()
    ""
  } catch {
    e => e.message()
  }
}

///|
fn r10_sx_assert_equiv_all(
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
fn r10_sx_setup() -> (@sqlopt.Database, @sqlopt.Database) raise {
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
    #|CREATE TABLE s1 (id INT, grp TEXT);
    #|CREATE TABLE s2 (id INT, grp TEXT);
    #|INSERT INTO s1 VALUES (1, 'A'), (2, 'B'), (2, 'B'), (3, NULL), (NULL, 'N');
    #|INSERT INTO s2 VALUES (2, 'B'), (3, NULL), (4, 'C'), (NULL, 'N'), (NULL, 'N');
    #|ANALYZE;
  let _ = db0.exec_script(script)
  let _ = db7.exec_script(script)
  (db0, db7)
}

///|
test "Round 10: WITH c(x) AS column aliases, arity mismatch and chained/nested CTE aliases" {
  let (db0, db7) = r10_sx_setup()

  // Parser: column alias list is stored lowercased on CteDef.
  let parsed = @sql.parse_select_sql(
    "WITH C(X, Y) AS (SELECT 1, 2) SELECT x, y FROM c",
  )
  assert_eq(parsed.ctes.length(), 1)
  assert_eq(parsed.ctes[0].name, "c")
  assert_eq(parsed.ctes[0].columns.length(), 2)
  assert_eq(parsed.ctes[0].columns[0], "x")
  assert_eq(parsed.ctes[0].columns[1], "y")

  // 1. Single column alias + SELECT *.
  let r_single = r10_sx_assert_equiv_all(
    db0,
    db7,
    "WITH c(x) AS (SELECT 1) SELECT * FROM c",
    ordered=true,
  )
  assert_eq(r_single.columns.length(), 1)
  assert_eq(r_single.columns[0], "x")
  assert_eq(r_single.rows.length(), 1)
  assert_eq(r10_sx_as_int(r_single.rows[0][0]), 1)

  // 2. Multi-column aliases, qualified and unqualified.
  let r_multi = r10_sx_assert_equiv_all(
    db0,
    db7,
    "WITH c(x, y) AS (SELECT 1, 2) SELECT c.x, c.y FROM c",
    ordered=true,
  )
  assert_eq(r_multi.columns.length(), 2)
  assert_eq(r10_sx_as_int(r_multi.rows[0][0]), 1)
  assert_eq(r10_sx_as_int(r_multi.rows[0][1]), 2)

  let r_unqual = r10_sx_assert_equiv_all(
    db0,
    db7,
    "WITH c(x, y) AS (SELECT 1, 2) SELECT x, y FROM c",
    ordered=true,
  )
  assert_eq(r_unqual.rows.length(), 1)
  assert_eq(r10_sx_as_int(r_unqual.rows[0][0]), 1)
  assert_eq(r10_sx_as_int(r_unqual.rows[0][1]), 2)

  // 3. Column alias overrides the inner projection name.
  let r_override = r10_sx_assert_equiv_all(
    db0,
    db7,
    "WITH c(x) AS (SELECT 1 AS a) SELECT c.x FROM c",
    ordered=true,
  )
  assert_eq(r_override.columns[0], "x")
  assert_eq(r10_sx_as_int(r_override.rows[0][0]), 1)

  let err_old_name = r10_sx_err(() => {
    let _ = db7.query("WITH c(x) AS (SELECT 1 AS a) SELECT a FROM c")
  })
  assert_eq(err_old_name, "BindError: Unknown column: a")

  // 4. Arity mismatch in both directions (exact SQLite-compatible wording).
  let err_too_few = r10_sx_err(() => {
    let _ = db7.query("WITH c(x) AS (SELECT 1, 2) SELECT * FROM c")
  })
  assert_eq(err_too_few, "BindError: table c has 2 values for 1 columns")

  let err_too_many = r10_sx_err(() => {
    let _ = db7.query("WITH c(x, y) AS (SELECT 1) SELECT * FROM c")
  })
  assert_eq(err_too_many, "BindError: table c has 1 values for 2 columns")

  // 5. Chained CTEs each apply their own column aliases.
  let r_chain = r10_sx_assert_equiv_all(
    db0,
    db7,
    "WITH c(x) AS (SELECT 1), d(y) AS (SELECT x FROM c) SELECT y FROM d",
    ordered=true,
  )
  assert_eq(r_chain.columns[0], "y")
  assert_eq(r10_sx_as_int(r_chain.rows[0][0]), 1)

  // 6. Nested WITH inside a CTE body.
  let r_nested = r10_sx_assert_equiv_all(
    db0,
    db7,
    "WITH c(x) AS (WITH d(y) AS (SELECT 1) SELECT y FROM d) SELECT x FROM c",
    ordered=true,
  )
  assert_eq(r_nested.columns[0], "x")
  assert_eq(r10_sx_as_int(r_nested.rows[0][0]), 1)

  // 7. Duplicate column aliases: allowed; SELECT * keeps both, unqualified is ambiguous.
  let r_dup = r10_sx_assert_equiv_all(
    db0,
    db7,
    "WITH c(x, x) AS (SELECT 1, 2) SELECT * FROM c",
    ordered=true,
  )
  assert_eq(r_dup.columns.length(), 2)
  assert_eq(r_dup.columns[0], "x")
  assert_eq(r_dup.columns[1], "x")
  assert_eq(r10_sx_as_int(r_dup.rows[0][0]), 1)
  assert_eq(r10_sx_as_int(r_dup.rows[0][1]), 2)

  let err_dup = r10_sx_err(() => {
    let _ = db7.query("WITH c(x, x) AS (SELECT 1, 2) SELECT x FROM c")
  })
  assert_eq(err_dup, "BindError: Ambiguous column reference: x")

  // 8. Empty column list and missing AS.
  let err_empty = r10_sx_err(() => {
    let _ = db7.query("WITH c() AS (SELECT 1) SELECT * FROM c")
  })
  assert_eq(err_empty, "ParseError: Expected identifier")

  let err_no_as = r10_sx_err(() => {
    let _ = db7.query("WITH c(x) SELECT 1")
  })
  assert_eq(err_no_as, "ParseError: Expected keyword AS in WITH clause")

  // 9. A157: column aliases over a base table with WHERE filtering.
  let r_emp = r10_sx_assert_equiv_all(
    db0,
    db7,
    (
      #|WITH emp_alias(eid, sal) AS (
      #|  SELECT e_id, salary FROM emp WHERE salary IS NOT NULL
      #|)
      #|SELECT eid, sal FROM emp_alias ORDER BY eid ASC
    ),
    ordered=true,
  )
  assert_eq(r_emp.rows.length(), 5)
  assert_eq(r10_sx_as_int(r_emp.rows[0][0]), 101)
  assert_eq(r10_sx_as_int(r_emp.rows[0][1]), 120)
  assert_eq(r10_sx_as_int(r_emp.rows[4][0]), 106)
  assert_eq(r10_sx_as_int(r_emp.rows[4][1]), 150)

  // 10. A158: multiple aliased CTEs joined together with an aggregate CTE.
  let r_join = r10_sx_assert_equiv_all(
    db0,
    db7,
    (
      #|WITH a(x, y) AS (SELECT d_id, d_name FROM dept),
      #|     b(k, c) AS (SELECT d_id, COUNT(*) FROM emp WHERE d_id IS NOT NULL GROUP BY d_id)
      #|SELECT a.x, a.y, b.c FROM a JOIN b ON a.x = b.k ORDER BY a.x ASC
    ),
    ordered=true,
  )
  assert_eq(r_join.rows.length(), 3)
  assert_eq(r10_sx_as_int(r_join.rows[0][0]), 1)
  assert_eq(r10_sx_as_str(r_join.rows[0][1]), "ENG")
  assert_eq(r10_sx_as_int(r_join.rows[0][2]), 3)
  assert_eq(r10_sx_as_int(r_join.rows[1][0]), 2)
  assert_eq(r10_sx_as_int(r_join.rows[1][2]), 1)
  assert_eq(r10_sx_as_int(r_join.rows[2][0]), 4)
  assert_eq(r10_sx_as_int(r_join.rows[2][2]), 1)

  // 11. CTE column aliases shadow a base table with the same name.
  let r_shadow = r10_sx_assert_equiv_all(
    db0,
    db7,
    "WITH dept(d_id, d_name, budget) AS (SELECT 9, 'SHADOW', 1.0) SELECT * FROM dept",
    ordered=true,
  )
  assert_eq(r_shadow.columns.length(), 3)
  assert_eq(r10_sx_as_int(r_shadow.rows[0][0]), 9)
  assert_eq(r10_sx_as_str(r_shadow.rows[0][1]), "SHADOW")
}

///|
test "Round 10: WITH column aliases with JOIN, GROUP BY, HAVING, ORDER BY, LIMIT, OFFSET, DISTINCT and set-op branches" {
  let (db0, db7) = r10_sx_setup()

  let r_agg = r10_sx_assert_equiv_all(
    db0,
    db7,
    (
      #|WITH e(eid, did, sal) AS (
      #|  SELECT e_id, d_id, salary FROM emp WHERE salary IS NOT NULL
      #|)
      #|SELECT did, COUNT(*) AS cnt, SUM(sal) AS total
      #|FROM e
      #|GROUP BY did
      #|HAVING COUNT(*) >= 1
      #|ORDER BY did ASC
      #|LIMIT 2 OFFSET 0
    ),
    ordered=true,
  )
  assert_eq(r_agg.rows.length(), 2)
  assert_eq(r10_sx_as_int(r_agg.rows[0][0]), 1)
  assert_eq(r10_sx_as_int(r_agg.rows[0][1]), 2)
  assert_eq(r10_sx_as_int(r_agg.rows[0][2]), 200)

  let r_distinct = r10_sx_assert_equiv_all(
    db0,
    db7,
    (
      #|WITH e(did) AS (SELECT d_id FROM emp)
      #|SELECT DISTINCT did FROM e ORDER BY did ASC
    ),
    ordered=true,
  )
  assert_eq(r_distinct.rows.length(), 4)
  assert_eq(r10_sx_as_int(r_distinct.rows[0][0]), 1)
  assert_eq(r10_sx_as_int(r_distinct.rows[2][0]), 4)
  assert_true(r_distinct.rows[3][0] is Null)

  // CTE with column aliases in a compound set-op branch.
  let r_union_all = r10_sx_assert_equiv_all(
    db0,
    db7,
    "WITH c(x) AS (SELECT 1) SELECT x FROM c UNION ALL SELECT 2 ORDER BY 1 ASC",
    ordered=true,
  )
  assert_eq(r_union_all.rows.length(), 2)
  assert_eq(r10_sx_as_int(r_union_all.rows[0][0]), 1)
  assert_eq(r10_sx_as_int(r_union_all.rows[1][0]), 2)

  let r_union = r10_sx_assert_equiv_all(
    db0,
    db7,
    "WITH c(x) AS (SELECT 1) SELECT x FROM c UNION SELECT 2 ORDER BY 1 ASC",
    ordered=true,
  )
  assert_eq(r_union.rows.length(), 2)
  assert_eq(r10_sx_as_int(r_union.rows[0][0]), 1)
  assert_eq(r10_sx_as_int(r_union.rows[1][0]), 2)

  // CTE column aliases + JOIN + WHERE + ORDER BY.
  let r_join = r10_sx_assert_equiv_all(
    db0,
    db7,
    (
      #|WITH d(k, name) AS (SELECT d_id, d_name FROM dept),
      #|     e(eid, did, sal) AS (SELECT e_id, d_id, salary FROM emp)
      #|SELECT e.eid, d.name, e.sal
      #|FROM e JOIN d ON e.did = d.k
      #|WHERE e.sal >= 100
      #|ORDER BY e.eid ASC
    ),
    ordered=true,
  )
  assert_eq(r_join.rows.length(), 2)
  assert_eq(r10_sx_as_int(r_join.rows[0][0]), 101)
  assert_eq(r10_sx_as_str(r_join.rows[0][1]), "ENG")
  assert_eq(r10_sx_as_int(r_join.rows[1][0]), 104)
  assert_eq(r10_sx_as_str(r_join.rows[1][1]), "SALES")

  // Keyword compatibility: `with` remains usable as CTE/table/alias identifier.
  let r_with_ident = r10_sx_assert_equiv_all(
    db0,
    db7,
    "WITH with AS (SELECT 1 AS x) SELECT x FROM with",
    ordered=true,
  )
  assert_eq(r_with_ident.columns[0], "x")
  assert_eq(r10_sx_as_int(r_with_ident.rows[0][0]), 1)

  let r_with_alias = r10_sx_assert_equiv_all(
    db0,
    db7,
    "WITH c(x) AS (SELECT 1) SELECT x AS with FROM c",
    ordered=true,
  )
  assert_eq(r_with_alias.columns[0], "with")
  assert_eq(r10_sx_as_int(r_with_alias.rows[0][0]), 1)
}

///|
test "Round 10: WITH column aliases with set-op CTE bodies (A156) and O0..O8 equivalence" {
  let (db0, db7) = r10_sx_setup()

  // A156: UNION ALL inside a CTE body with column aliases.
  let r_a156 = r10_sx_assert_equiv_all(
    db0,
    db7,
    (
      #|WITH t(a, b) AS (SELECT 1, 2 UNION ALL SELECT 3, 4)
      #|SELECT a, b FROM t ORDER BY a ASC
    ),
    ordered=true,
  )
  assert_eq(r_a156.columns.length(), 2)
  assert_eq(r_a156.columns[0], "a")
  assert_eq(r_a156.columns[1], "b")
  assert_eq(r_a156.rows.length(), 2)
  assert_eq(r10_sx_as_int(r_a156.rows[0][0]), 1)
  assert_eq(r10_sx_as_int(r_a156.rows[0][1]), 2)
  assert_eq(r10_sx_as_int(r_a156.rows[1][0]), 3)
  assert_eq(r10_sx_as_int(r_a156.rows[1][1]), 4)

  // UNION DISTINCT inside a CTE body.
  let r_ud = r10_sx_assert_equiv_all(
    db0,
    db7,
    (
      #|WITH t(x) AS (SELECT 1 UNION DISTINCT SELECT 1 UNION DISTINCT SELECT 2)
      #|SELECT x FROM t ORDER BY x ASC
    ),
    ordered=true,
  )
  assert_eq(r_ud.rows.length(), 2)
  assert_eq(r10_sx_as_int(r_ud.rows[0][0]), 1)
  assert_eq(r10_sx_as_int(r_ud.rows[1][0]), 2)

  // INTERSECT / EXCEPT inside a CTE body.
  let r_int = r10_sx_assert_equiv_all(
    db0,
    db7,
    "WITH t(x) AS (SELECT 1 INTERSECT SELECT 1) SELECT x FROM t",
    ordered=true,
  )
  assert_eq(r_int.rows.length(), 1)
  assert_eq(r10_sx_as_int(r_int.rows[0][0]), 1)

  let r_exc = r10_sx_assert_equiv_all(
    db0,
    db7,
    "WITH t(x) AS (SELECT 1 EXCEPT SELECT 2) SELECT x FROM t",
    ordered=true,
  )
  assert_eq(r_exc.rows.length(), 1)
  assert_eq(r10_sx_as_int(r_exc.rows[0][0]), 1)

  // Compound ORDER BY / LIMIT / OFFSET inside a CTE body.
  let r_tail = r10_sx_assert_equiv_all(
    db0,
    db7,
    (
      #|WITH t(x) AS (
      #|  SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3
      #|  ORDER BY 1 DESC LIMIT 2 OFFSET 1
      #|)
      #|SELECT x FROM t ORDER BY x ASC
    ),
    ordered=true,
  )
  assert_eq(r_tail.rows.length(), 2)
  assert_eq(r10_sx_as_int(r_tail.rows[0][0]), 1)
  assert_eq(r10_sx_as_int(r_tail.rows[1][0]), 2)

  // Set-op CTE consumed by an aggregate and by a join.
  let r_agg = r10_sx_assert_equiv_all(
    db0,
    db7,
    (
      #|WITH t(a, b) AS (SELECT 1, 2 UNION ALL SELECT 3, 4)
      #|SELECT COUNT(*) AS n, SUM(a) AS s FROM t
    ),
    ordered=true,
  )
  assert_eq(r_agg.rows.length(), 1)
  assert_eq(r10_sx_as_int(r_agg.rows[0][0]), 2)
  assert_eq(r10_sx_as_int(r_agg.rows[0][1]), 4)

  let r_join = r10_sx_assert_equiv_all(
    db0,
    db7,
    (
      #|WITH t(a, b) AS (SELECT 1, 2 UNION ALL SELECT 3, 4)
      #|SELECT t.a, d.d_name FROM t JOIN dept d ON t.a = d.d_id ORDER BY t.a ASC
    ),
    ordered=true,
  )
  assert_eq(r_join.rows.length(), 2)
  assert_eq(r10_sx_as_int(r_join.rows[0][0]), 1)
  assert_eq(r10_sx_as_str(r_join.rows[0][1]), "ENG")
  assert_eq(r10_sx_as_int(r_join.rows[1][0]), 3)
  assert_eq(r10_sx_as_str(r_join.rows[1][1]), "GHOST")

  // Set-op CTE in an outer compound branch.
  let r_outer = r10_sx_assert_equiv_all(
    db0,
    db7,
    (
      #|WITH t(x) AS (SELECT 1 UNION ALL SELECT 2)
      #|SELECT x FROM t UNION ALL SELECT 3 ORDER BY 1 ASC
    ),
    ordered=true,
  )
  assert_eq(r_outer.rows.length(), 3)

  // Arity mismatch inside the CTE body and against the column alias list.
  let err_body = r10_sx_err(() => {
    let _ = db7.query(
      "WITH t(a) AS (SELECT 1 UNION ALL SELECT 2, 3) SELECT * FROM t",
    )
  })
  assert_eq(
    err_body, "BindError: SELECTs to the left and right of UNION ALL do not have the same number of result columns",
  )

  let err_alias = r10_sx_err(() => {
    let _ = db7.query(
      "WITH t(a, b) AS (SELECT 1 UNION ALL SELECT 2) SELECT * FROM t",
    )
  })
  assert_eq(err_alias, "BindError: table t has 1 values for 2 columns")

  // Derived-table set ops remain top-level-only (existing Round 9 contract).
  let err_derived = r10_sx_err(() => {
    let _ = db7.query("SELECT * FROM (SELECT 1 AS x UNION SELECT 2) t")
  })
  assert_true(err_derived.contains("only supported at the top level"))

  // Self-reference inside a non-recursive set-op CTE is still rejected.
  let err_self = r10_sx_err(() => {
    let _ = db7.query(
      "WITH c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c) SELECT * FROM c",
    )
  })
  assert_eq(err_self, "BindError: Circular CTE reference: c")

  // Nested WITH inside a set-op CTE body and aliased CTE wildcards.
  let r_nested = r10_sx_assert_equiv_all(
    db0,
    db7,
    (
      #|WITH c(x) AS (
      #|  WITH d(y) AS (SELECT 1) SELECT y FROM d UNION ALL SELECT 2
      #|)
      #|SELECT x FROM c ORDER BY x ASC
    ),
    ordered=true,
  )
  assert_eq(r_nested.rows.length(), 2)

  let r_wild = r10_sx_assert_equiv_all(
    db0,
    db7,
    "WITH c(x) AS (SELECT 1) SELECT c.* FROM c",
    ordered=true,
  )
  assert_eq(r_wild.columns[0], "x")
  assert_eq(r10_sx_as_int(r_wild.rows[0][0]), 1)
}

///|
test "Round 10: WITH RECURSIVE support (A161-A164), limits and CTE named recursive compatibility" {
  let (db0, db7) = r10_sx_setup()
  let tree_script = "CREATE TABLE r10_tree (id INT NOT NULL, parent INT, name TEXT);" +
    "INSERT INTO r10_tree VALUES (1,NULL,'root'),(2,1,'a'),(3,1,'b'),(4,2,'a1'),(5,4,'a1i');" +
    "CREATE TABLE c (x INT); INSERT INTO c VALUES (99);"
  let _ = db0.exec_script(tree_script)
  let _ = db7.exec_script(tree_script)

  // Parser: WITH RECURSIVE marks CTEs recursive; `WITH recursive AS` stays a CTE name.
  let parsed_rec = @sql.parse_select_sql(
    "WITH RECURSIVE c AS (SELECT 1 AS x) SELECT * FROM c",
  )
  assert_eq(parsed_rec.ctes.length(), 1)
  assert_true(parsed_rec.ctes[0].recursive)
  let parsed_named = @sql.parse_select_sql(
    "WITH recursive AS (SELECT 1 AS x) SELECT * FROM recursive",
  )
  assert_eq(parsed_named.ctes[0].name, "recursive")
  assert_false(parsed_named.ctes[0].recursive)

  // Non-recursive bodies under WITH RECURSIVE still execute once.
  let r_plain = r10_sx_assert_equiv_all(
    db0,
    db7,
    "WITH RECURSIVE c AS (SELECT 1 AS x) SELECT * FROM c",
    ordered=true,
  )
  assert_eq(r_plain.rows.length(), 1)
  assert_eq(r10_sx_as_int(r_plain.rows[0][0]), 1)

  let r_cols = r10_sx_assert_equiv_all(
    db0,
    db7,
    "WITH RECURSIVE c(x) AS (SELECT 1) SELECT * FROM c",
    ordered=true,
  )
  assert_eq(r_cols.columns[0], "x")
  assert_eq(r10_sx_as_int(r_cols.rows[0][0]), 1)

  let r_lower = r10_sx_assert_equiv_all(
    db0,
    db7,
    "with recursive c as (select 1 as x) select * from c",
    ordered=true,
  )
  assert_eq(r10_sx_as_int(r_lower.rows[0][0]), 1)

  let r_non_self = r10_sx_assert_equiv_all(
    db0,
    db7,
    "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT 2) SELECT x FROM c ORDER BY x ASC",
    ordered=true,
  )
  assert_eq(r_non_self.rows.length(), 2)
  assert_eq(r10_sx_as_int(r_non_self.rows[0][0]), 1)
  assert_eq(r10_sx_as_int(r_non_self.rows[1][0]), 2)

  // A161: linear UNION ALL recursion.
  let r_a161 = r10_sx_assert_equiv_all(
    db0,
    db7,
    (
      #|WITH RECURSIVE cnt(x) AS (
      #|  SELECT 1 UNION ALL SELECT x + 1 FROM cnt WHERE x < 5
      #|)
      #|SELECT x FROM cnt ORDER BY x ASC
    ),
    ordered=true,
  )
  assert_eq(r_a161.rows.length(), 5)
  for i in 0..<5 {
    assert_eq(r10_sx_as_int(r_a161.rows[i][0]), i + 1)
  }

  // EXPLAIN / EXPLAIN ANALYZE materialize the recursive CTE then plan the main query.
  let rec_explain_q = "WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM cnt WHERE x < 5) SELECT x FROM cnt ORDER BY x ASC"
  let plan_rec = db7.explain(rec_explain_q)
  assert_true(plan_rec.contains("Optimization Level: O7_HolisticFusion"))
  assert_true(plan_rec.contains("--- Logical Plan ---"))
  let plan_rec_analyze = db7.explain(rec_explain_q, analyze=true)
  assert_true(plan_rec_analyze.contains("--- Execution Stats ---"))
  assert_true(plan_rec_analyze.contains("output_rows=5"))

  // A162: UNION distinct recursion terminates on cycles.
  let r_a162 = r10_sx_assert_equiv_all(
    db0,
    db7,
    (
      #|WITH RECURSIVE cnt(x) AS (
      #|  SELECT 1 UNION SELECT (x % 3) + 1 FROM cnt
      #|)
      #|SELECT x FROM cnt ORDER BY x ASC
    ),
    ordered=true,
  )
  assert_eq(r_a162.rows.length(), 3)
  assert_eq(r10_sx_as_int(r_a162.rows[0][0]), 1)
  assert_eq(r10_sx_as_int(r_a162.rows[1][0]), 2)
  assert_eq(r10_sx_as_int(r_a162.rows[2][0]), 3)

  // A163: hierarchy traversal joining the recursive CTE to a base table.
  let r_a163 = r10_sx_assert_equiv_all(
    db0,
    db7,
    (
      #|WITH RECURSIVE tree(id, name, depth) AS (
      #|  SELECT id, name, 0 FROM r10_tree WHERE parent IS NULL
      #|  UNION ALL
      #|  SELECT t.id, t.name, tree.depth + 1
      #|  FROM r10_tree t JOIN tree ON t.parent = tree.id
      #|)
      #|SELECT id, name, depth FROM tree ORDER BY depth ASC, id ASC
    ),
    ordered=true,
  )
  assert_eq(r_a163.rows.length(), 5)
  assert_eq(r10_sx_as_int(r_a163.rows[0][0]), 1)
  assert_eq(r10_sx_as_str(r_a163.rows[0][1]), "root")
  assert_eq(r10_sx_as_int(r_a163.rows[0][2]), 0)
  assert_eq(r10_sx_as_int(r_a163.rows[4][0]), 5)
  assert_eq(r10_sx_as_int(r_a163.rows[4][2]), 3)

  // A164: multi-column state (Fibonacci).
  let r_a164 = r10_sx_assert_equiv_all(
    db0,
    db7,
    (
      #|WITH RECURSIVE fib(n, a, b) AS (
      #|  SELECT 1, 0, 1
      #|  UNION ALL
      #|  SELECT n + 1, b, a + b FROM fib WHERE n < 6
      #|)
      #|SELECT n, a FROM fib ORDER BY n ASC
    ),
    ordered=true,
  )
  assert_eq(r_a164.rows.length(), 6)
  assert_eq(r10_sx_as_int(r_a164.rows[0][1]), 0)
  assert_eq(r10_sx_as_int(r_a164.rows[1][1]), 1)
  assert_eq(r10_sx_as_int(r_a164.rows[2][1]), 1)
  assert_eq(r10_sx_as_int(r_a164.rows[3][1]), 2)
  assert_eq(r10_sx_as_int(r_a164.rows[4][1]), 3)
  assert_eq(r10_sx_as_int(r_a164.rows[5][1]), 5)

  // CTE shadows a base table of the same name and restores it afterwards.
  let r_shadow = r10_sx_assert_equiv_all(
    db0,
    db7,
    "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 3) SELECT x FROM c ORDER BY x ASC",
    ordered=true,
  )
  assert_eq(r_shadow.rows.length(), 3)
  let r_restored = r10_sx_assert_equiv_all(
    db0,
    db7,
    "SELECT x FROM c",
    ordered=true,
  )
  assert_eq(r_restored.rows.length(), 1)
  assert_eq(r10_sx_as_int(r_restored.rows[0][0]), 99)

  // `WITH recursive AS (...)` remains a legal CTE named `recursive`.
  let r_named = r10_sx_assert_equiv_all(
    db0,
    db7,
    "WITH recursive AS (SELECT 1 AS x) SELECT * FROM recursive",
    ordered=true,
  )
  assert_eq(r_named.columns[0], "x")
  assert_eq(r10_sx_as_int(r_named.rows[0][0]), 1)

  // `WITH recursive(x)` keeps the legacy rejection message.
  let err_recursive_cols = r10_sx_err(() => {
    let _ = db7.query("WITH recursive(x) AS (SELECT 1) SELECT * FROM recursive")
  })
  assert_eq(err_recursive_cols, "ParseError: Recursive CTEs are not supported")

  let err_bare = r10_sx_err(() => {
    let _ = db7.query("WITH RECURSIVE")
  })
  assert_eq(err_bare, "ParseError: Expected identifier")

  let err_arity = r10_sx_err(() => {
    let _ = db7.query(
      "WITH RECURSIVE c(x, y) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c) SELECT * FROM c",
    )
  })
  assert_eq(err_arity, "BindError: table c has 1 values for 2 columns")

  let err_term_arity = r10_sx_err(() => {
    let _ = db7.query(
      "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x, x FROM c) SELECT * FROM c",
    )
  })
  assert_eq(
    err_term_arity, "BindError: SELECTs to the left and right of UNION ALL do not have the same number of result columns",
  )

  let err_iter = r10_sx_err(() => {
    let _ = db7.query(
      "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c) SELECT * FROM c",
    )
  })
  assert_eq(err_iter, "ExecError: Recursive CTE iteration limit exceeded: c")

  let err_rows = r10_sx_err(() => {
    let _ = db7.query(
      "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c UNION ALL SELECT x + 2 FROM c) SELECT COUNT(*) FROM c",
    )
  })
  assert_eq(err_rows, "ExecError: Recursive CTE row limit exceeded: c")
}

///|
test "Round 10: WITH RECURSIVE UNION dedup uses SQL key equivalence" {
  let (db0, db7) = r10_sx_setup()

  // Int(1) and Float(1.0) are equal UNION keys: the recursive row is a duplicate
  // of the base row and must not be emitted twice.
  let r_mul = r10_sx_assert_equiv_all(
    db0,
    db7,
    "WITH RECURSIVE c(x) AS (SELECT 1 UNION SELECT x * 1.0 FROM c) SELECT x FROM c",
    ordered=true,
  )
  assert_eq(r_mul.rows.length(), 1)
  assert_eq(r10_sx_as_int(r_mul.rows[0][0]), 1)

  let r_lit = r10_sx_assert_equiv_all(
    db0,
    db7,
    "WITH RECURSIVE c(x) AS (SELECT 1 UNION SELECT 1.0 FROM c) SELECT x FROM c",
    ordered=true,
  )
  assert_eq(r_lit.rows.length(), 1)
  assert_eq(r10_sx_as_int(r_lit.rows[0][0]), 1)

  // Multi-column cross-type duplicates dedup on every column.
  let r_multi = r10_sx_assert_equiv_all(
    db0,
    db7,
    "WITH RECURSIVE c(a, b) AS (SELECT 1, 2 UNION SELECT a * 1.0, b + 0.0 FROM c) SELECT a, b FROM c",
    ordered=true,
  )
  assert_eq(r_multi.rows.length(), 1)
  assert_eq(r10_sx_as_int(r_multi.rows[0][0]), 1)
  assert_eq(r10_sx_as_int(r_multi.rows[0][1]), 2)

  // -0.0 and +0.0 are equal UNION keys; NULL equals NULL.
  let r_zero = r10_sx_assert_equiv_all(
    db0,
    db7,
    "WITH RECURSIVE c(x) AS (SELECT -0.0 UNION SELECT 0.0 FROM c) SELECT x FROM c",
    ordered=true,
  )
  assert_eq(r_zero.rows.length(), 1)
  assert_true(r_zero.rows[0][0] is Float(_))

  let r_null = r10_sx_assert_equiv_all(
    db0,
    db7,
    "WITH RECURSIVE c(x) AS (SELECT NULL UNION SELECT NULL FROM c) SELECT x FROM c",
    ordered=true,
  )
  assert_eq(r_null.rows.length(), 1)
  assert_true(r_null.rows[0][0] is Null)

  // Distinct values are still preserved.
  let r_distinct = r10_sx_assert_equiv_all(
    db0,
    db7,
    "WITH RECURSIVE c(x) AS (SELECT 1 UNION SELECT 2 FROM c) SELECT x FROM c ORDER BY x ASC",
    ordered=true,
  )
  assert_eq(r_distinct.rows.length(), 2)
  assert_eq(r10_sx_as_int(r_distinct.rows[0][0]), 1)
  assert_eq(r10_sx_as_int(r_distinct.rows[1][0]), 2)
}

///|
test "Round 10: UNION DISTINCT / INTERSECT DISTINCT / EXCEPT DISTINCT as standard aliases" {
  let (db0, db7) = r10_sx_setup()

  // Parser maps the DISTINCT spelling to the same SetOpKind as the bare operator.
  let u = @sql.parse_select_sql("SELECT 1 UNION DISTINCT SELECT 2")
  assert_true(u.set_ops[0].op is @sql.SetOpKind::Union)
  let ua = @sql.parse_select_sql("SELECT 1 UNION ALL SELECT 2")
  assert_true(ua.set_ops[0].op is @sql.SetOpKind::UnionAll)
  let i = @sql.parse_select_sql("SELECT 1 INTERSECT DISTINCT SELECT 2")
  assert_true(i.set_ops[0].op is @sql.SetOpKind::Intersect)
  let e = @sql.parse_select_sql("SELECT 1 EXCEPT DISTINCT SELECT 2")
  assert_true(e.set_ops[0].op is @sql.SetOpKind::Except)

  // A159: UNION DISTINCT deduplicates with NULL equals NULL.
  let r_union_distinct = r10_sx_assert_equiv_all(
    db0,
    db7,
    "SELECT id FROM s1 UNION DISTINCT SELECT id FROM s2 ORDER BY 1 ASC",
    ordered=true,
  )
  assert_eq(r_union_distinct.rows.length(), 5)
  assert_eq(r10_sx_as_int(r_union_distinct.rows[0][0]), 1)
  assert_eq(r10_sx_as_int(r_union_distinct.rows[1][0]), 2)
  assert_eq(r10_sx_as_int(r_union_distinct.rows[2][0]), 3)
  assert_eq(r10_sx_as_int(r_union_distinct.rows[3][0]), 4)
  assert_true(r_union_distinct.rows[4][0] is Null)

  // UNION DISTINCT is equivalent to UNION.
  let r_union = r10_sx_assert_equiv_all(
    db0,
    db7,
    "SELECT id FROM s1 UNION SELECT id FROM s2 ORDER BY 1 ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_union_distinct, r_union, ordered=true))

  // A160: compound ORDER BY resolves the leftmost branch alias, with LIMIT/OFFSET.
  let r_compound = r10_sx_assert_equiv_all(
    db0,
    db7,
    (
      #|SELECT d_id AS x FROM dept UNION DISTINCT SELECT e_id FROM emp
      #|ORDER BY x DESC LIMIT 3 OFFSET 1
    ),
    ordered=true,
  )
  assert_eq(r_compound.rows.length(), 3)
  assert_eq(r10_sx_as_int(r_compound.rows[0][0]), 105)
  assert_eq(r10_sx_as_int(r_compound.rows[1][0]), 104)
  assert_eq(r10_sx_as_int(r_compound.rows[2][0]), 103)

  // INTERSECT DISTINCT / EXCEPT DISTINCT are equivalent to their bare forms.
  let r_int_d = r10_sx_assert_equiv_all(
    db0,
    db7,
    "SELECT id FROM s1 INTERSECT DISTINCT SELECT id FROM s2 ORDER BY 1 ASC",
    ordered=true,
  )
  let r_int = r10_sx_assert_equiv_all(
    db0,
    db7,
    "SELECT id FROM s1 INTERSECT SELECT id FROM s2 ORDER BY 1 ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_int_d, r_int, ordered=true))
  assert_eq(r_int_d.rows.length(), 3)

  let r_exc_d = r10_sx_assert_equiv_all(
    db0,
    db7,
    "SELECT id FROM s1 EXCEPT DISTINCT SELECT id FROM s2 ORDER BY 1 ASC",
    ordered=true,
  )
  let r_exc = r10_sx_assert_equiv_all(
    db0,
    db7,
    "SELECT id FROM s1 EXCEPT SELECT id FROM s2 ORDER BY 1 ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_exc_d, r_exc, ordered=true))
  assert_eq(r_exc_d.rows.length(), 1)
  assert_eq(r10_sx_as_int(r_exc_d.rows[0][0]), 1)

  // UNION ALL still preserves duplicates.
  let r_all = r10_sx_assert_equiv_all(
    db0,
    db7,
    "SELECT id FROM s1 UNION ALL SELECT id FROM s2",
    ordered=true,
  )
  assert_eq(r_all.rows.length(), 10)
}

///|
test "Round 10: SELECT * without FROM rejection and SELECT 1 compatibility" {
  let (db0, db7) = r10_sx_setup()

  let err_star = r10_sx_err(() => {
    let _ = db7.query("SELECT *")
  })
  assert_eq(err_star, "BindError: SELECT * requires a FROM clause")

  let err_tstar = r10_sx_err(() => {
    let _ = db7.query("SELECT t.*")
  })
  assert_eq(err_tstar, "BindError: SELECT * requires a FROM clause")

  let err_star_where = r10_sx_err(() => {
    let _ = db7.query("SELECT * WHERE 1 = 1")
  })
  assert_eq(err_star_where, "BindError: SELECT * requires a FROM clause")

  // Wildcard + aggregate without FROM reports the wildcard error first.
  let err_star_agg = r10_sx_err(() => {
    let _ = db7.query("SELECT *, COUNT(*)")
  })
  assert_eq(err_star_agg, "BindError: SELECT * requires a FROM clause")

  // SELECT 1 / SELECT 1 AS x without FROM still produce one row.
  let r_one = r10_sx_assert_equiv_all(db0, db7, "SELECT 1", ordered=true)
  assert_eq(r_one.rows.length(), 1)
  assert_eq(r10_sx_as_int(r_one.rows[0][0]), 1)

  let r_alias = r10_sx_assert_equiv_all(db0, db7, "SELECT 1 AS x", ordered=true)
  assert_eq(r_alias.columns[0], "x")
  assert_eq(r10_sx_as_int(r_alias.rows[0][0]), 1)

  // SELECT * FROM (SELECT 1 AS x) works (unaliased derived table).
  let r_derived = r10_sx_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM (SELECT 1 AS x)",
    ordered=true,
  )
  assert_eq(r_derived.columns.length(), 1)
  assert_eq(r_derived.columns[0], "x")
  assert_eq(r10_sx_as_int(r_derived.rows[0][0]), 1)

  let r_derived_anon = r10_sx_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM (SELECT 1)",
    ordered=true,
  )
  assert_eq(r_derived_anon.rows.length(), 1)
  assert_eq(r10_sx_as_int(r_derived_anon.rows[0][0]), 1)

  let r_derived_where = r10_sx_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM (SELECT 1 AS x) WHERE x = 1",
    ordered=true,
  )
  assert_eq(r_derived_where.rows.length(), 1)

  let r_derived_empty = r10_sx_assert_equiv_all(
    db0,
    db7,
    "SELECT * FROM (SELECT 1 AS x) WHERE x = 2",
    ordered=true,
  )
  assert_eq(r_derived_empty.rows.length(), 0)
  assert_eq(r_derived_empty.columns.length(), 1)

  let r_derived_alias = r10_sx_assert_equiv_all(
    db0,
    db7,
    "SELECT t.* FROM (SELECT 1 AS x) t",
    ordered=true,
  )
  assert_eq(r_derived_alias.columns[0], "x")

  // Wildcard + aggregate with FROM keeps the existing aggregate error.
  let err_with_from = r10_sx_err(() => {
    let _ = db7.query("SELECT *, COUNT(*) FROM (SELECT 1 AS x) t")
  })
  assert_eq(
    err_with_from, "BindError: SELECT * is not allowed with GROUP BY / aggregates",
  )
}

///|
test "Round 10: compound ORDER BY resolves only leftmost branch (alias, ordinal, expression)" {
  let (db0, db7) = r10_sx_setup()

  // Left-branch alias is resolvable; output columns come from the left branch.
  let r_alias = r10_sx_assert_equiv_all(
    db0,
    db7,
    "SELECT id AS a FROM s1 UNION SELECT id AS b FROM s2 ORDER BY a ASC",
    ordered=true,
  )
  assert_eq(r_alias.columns.length(), 1)
  assert_eq(r_alias.columns[0], "a")
  assert_eq(r_alias.rows.length(), 5)

  let r_alias_distinct = r10_sx_assert_equiv_all(
    db0,
    db7,
    "SELECT id AS a FROM s1 UNION DISTINCT SELECT id AS b FROM s2 ORDER BY a ASC",
    ordered=true,
  )
  assert_true(@types.results_equiv(r_alias, r_alias_distinct, ordered=true))

  // Right-branch-only alias is rejected.
  let err_right = r10_sx_err(() => {
    let _ = db7.query(
      "SELECT id AS a FROM s1 UNION SELECT id AS b FROM s2 ORDER BY b ASC",
    )
  })
  assert_eq(
    err_right, "BindError: ORDER BY term does not match any column in the result set: b",
  )

  // Ordinal 1 is valid; ordinal 2 is out of range for a 1-column result.
  let r_ord = r10_sx_assert_equiv_all(
    db0,
    db7,
    "SELECT id AS a FROM s1 UNION SELECT id AS b FROM s2 ORDER BY 1 ASC",
    ordered=true,
  )
  assert_eq(r_ord.rows.length(), 5)

  let err_ord = r10_sx_err(() => {
    let _ = db7.query(
      "SELECT id AS a FROM s1 UNION SELECT id AS b FROM s2 ORDER BY 2 ASC",
    )
  })
  assert_eq(err_ord, "BindError: ORDER BY term out of range: 2")

  // Expressions are rejected in compound ORDER BY.
  let err_expr = r10_sx_err(() => {
    let _ = db7.query(
      "SELECT id AS a FROM s1 UNION SELECT id AS b FROM s2 ORDER BY a + 1 ASC",
    )
  })
  assert_eq(
    err_expr, "BindError: ORDER BY term does not match any column in the result set",
  )
}

///|
test "Round 10: WITH column aliases EXPLAIN and O0..O8 equivalence" {
  let (db0, db7) = r10_sx_setup()

  let q =
    #|WITH c(x, y) AS (SELECT 1, 2)
    #|SELECT c.x, c.y FROM c ORDER BY c.x ASC
  let plan = db7.explain(q)
  assert_true(plan.contains("Optimization Level: O7_HolisticFusion"))
  assert_true(plan.contains("--- Logical Plan ---"))
  assert_true(plan.contains("--- Physical Plan ---"))

  let r = r10_sx_assert_equiv_all(db0, db7, q, ordered=true)
  assert_eq(r.rows.length(), 1)
  assert_eq(r10_sx_as_int(r.rows[0][0]), 1)
  assert_eq(r10_sx_as_int(r.rows[0][1]), 2)

  // EXPLAIN ANALYZE also binds and executes the aliased CTE.
  let plan_analyze = db7.explain(q, analyze=true)
  assert_true(plan_analyze.contains("--- Execution Stats ---"))
  assert_true(plan_analyze.contains("output_rows=1"))

  // EXPLAIN for a set-op CTE body and for a top-level UNION DISTINCT.
  let plan_setop_cte = db7.explain(
    (
      #|WITH t(a, b) AS (SELECT 1, 2 UNION ALL SELECT 3, 4)
      #|SELECT a, b FROM t ORDER BY a ASC
    ),
  )
  assert_true(plan_setop_cte.contains("SetOp(branches=2)"))
  assert_true(plan_setop_cte.contains("SetOpExec(branches=2)"))

  let plan_union_distinct = db7.explain(
    "SELECT 1 UNION DISTINCT SELECT 2 ORDER BY 1 ASC",
  )
  assert_true(plan_union_distinct.contains("--- Set Operation Plan ---"))
  assert_true(plan_union_distinct.contains("--- UNION ---"))
}
