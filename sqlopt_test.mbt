///|
test "end-to-end DDL, DML, NULL three-valued logic, and empty scalar aggregate" {
  let db = @sqlopt.Database::new()
  let setup =
    #|CREATE TABLE users (id INT NOT NULL, name TEXT, dept_id INT, bonus FLOAT);
    #|CREATE TABLE depts (id INT NOT NULL, title TEXT NOT NULL);
    #|INSERT INTO depts VALUES (10, 'Infra'), (20, 'DB'), (30, 'EmptyDept');
    #|INSERT INTO users VALUES
    #|  (1, 'Alice', 10, 100.5),
    #|  (2, 'Bob', 20, NULL),
    #|  (3, 'Carol', NULL, 50.0),
    #|  (4, 'Dave', 20, 200.0);
    #|ANALYZE;
  let _ = db.exec_script(setup)
  // 1. Empty-input scalar aggregation without GROUP BY MUST emit 1 row `[0, NULL]`
  let empty_agg = db.query(
    "SELECT COUNT(*), SUM(bonus) FROM users WHERE id > 999",
  )
  assert_eq(empty_agg.rows.length(), 1)
  assert_true(@types.value_equiv(empty_agg.rows[0][0], Int(0)))
  assert_true(empty_agg.rows[0][1] is Null)

  // 2. Empty-input grouped aggregation WITH GROUP BY MUST emit 0 rows
  let empty_grp = db.query(
    "SELECT dept_id, COUNT(*) FROM users WHERE id > 999 GROUP BY dept_id",
  )
  assert_eq(empty_grp.rows.length(), 0)

  // 3. ANSI SQL `NOT IN` with NULL inside subquery:
  // `users.dept_id` has a NULL (Carol), so `d.id NOT IN (SELECT dept_id FROM users)`
  // evaluates to `UNKNOWN` for EmptyDept (30) and `FALSE` for 10 & 20 -> 0 rows!
  let not_in_null = db.query(
    "SELECT d.id FROM depts d WHERE d.id NOT IN (SELECT u.dept_id FROM users u)",
  )
  assert_eq(not_in_null.rows.length(), 0)

  // Filtering NULLs out of the subquery yields EmptyDept (30):
  let not_in_clean = db.query(
    "SELECT d.id FROM depts d WHERE d.id NOT IN (SELECT u.dept_id FROM users u WHERE u.dept_id IS NOT NULL)",
  )
  assert_eq(not_in_clean.rows.length(), 1)
  assert_true(@types.value_equiv(not_in_clean.rows[0][0], Int(30)))

  // 4. LEFT JOIN preserves unmatched left row and pads NULLs
  let left_res = db.query(
    "SELECT d.title, COUNT(u.id) AS headcount FROM depts d LEFT JOIN users u ON d.id = u.dept_id GROUP BY d.title ORDER BY d.title ASC",
  )
  assert_eq(left_res.rows.length(), 3)
  assert_true(@types.value_equiv(left_res.rows[0][0], Str("DB")))
  assert_true(@types.value_equiv(left_res.rows[0][1], Int(2)))
  assert_true(@types.value_equiv(left_res.rows[1][0], Str("EmptyDept")))
  assert_true(@types.value_equiv(left_res.rows[1][1], Int(0)))
}

///|
test "all 12 canonical TPC-H benchmark queries execute cleanly on O0_Baseline" {
  let (cat, stats) = @bench_suite.build_tpch_catalog(scale=1)
  let (summary, results) = @bench_suite.evaluate_suite(
    cat,
    stats,
    O0_Baseline,
    repeats=1,
  )
  assert_eq(summary.queries.length(), 12)
  assert_eq(results.length(), 12)
  assert_true(summary.total_work > 10000)
}
