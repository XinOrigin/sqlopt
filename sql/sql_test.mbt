///|
test "parse complex TPC-H style multi-join and EXISTS query" {
  let q =
    #|SELECT c.mktsegment, COUNT(*), SUM(l.price * (1.0 - l.discount)) AS revenue
    #|FROM customer AS c
    #|JOIN orders o ON c.custkey = o.custkey
    #|LEFT JOIN lineitem l ON o.orderkey = l.orderkey
    #|WHERE c.nationkey IN (1, 2, 3)
    #|  AND o.orderdate BETWEEN 100 AND 500
    #|  AND EXISTS (SELECT 1 FROM supplier s WHERE s.suppkey = l.suppkey AND s.acctbal > 0.0)
    #|GROUP BY c.mktsegment
    #|HAVING COUNT(*) > 2
    #|ORDER BY revenue DESC
    #|LIMIT 10;
  let sel = @sql.parse_select_sql(q)
  assert_eq(sel.projections.length(), 3)
  assert_eq(sel.from.length(), 1)
  assert_eq(sel.group_by.length(), 1)
  assert_true(sel.having is Some(_))
  assert_eq(sel.order_by.length(), 1)
  assert_false(sel.order_by[0].asc)
  assert_eq(sel.limit, Some(10))
}

///|
test "parse WITH CTE single, chained, nested and EXPLAIN" {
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
}

///|
test "parse multi-statement DDL and DML script" {
  let script =
    #|CREATE TABLE dept (id INT NOT NULL, name TEXT);
    #|INSERT INTO dept VALUES (1, 'eng'), (2, 'research');
    #|ANALYZE dept;
    #|EXPLAIN ANALYZE SELECT d.id, d.name FROM dept d WHERE d.id = 1;
  let stmts = @sql.parse_script(script)
  assert_eq(stmts.length(), 4)
  assert_true(stmts[0] is @sql.Stmt::CreateTable(..))
  assert_true(stmts[1] is @sql.Stmt::InsertValues(..))
  assert_true(stmts[2] is @sql.Stmt::Analyze(..))
  assert_true(stmts[3] is @sql.Stmt::Explain(analyze=true, _))
}
