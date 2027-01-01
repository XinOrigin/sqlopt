///|
test "query --csv writes a header and escapes commas and double quotes" {
  let result = @sqlopt.Database::new().query(
    "SELECT 'a,b' AS item, 'say\"hi' AS note",
  )
  assert_eq(format_query_csv(result), "item,note\n\"a,b\",\"say\"\"hi\"")
}

///|
test "query --csv preserves positional headers, NULL, empty text and precision" {
  let db = @sqlopt.Database::new()
  let sql =
    #|SELECT NULL AS x, '' AS x, 'NULL' AS literal, TRUE AS flag,
    #|  -42 AS n, 1.23456789 AS f, '中文🚀' AS label
  assert_eq(
    format_query_csv(db.query(sql)),
    "x,x,literal,flag,n,f,label\nNULL,\"\",\"NULL\",true,-42,1.23456789,中文🚀",
  )
  assert_eq(format_query_csv(db.query("SELECT 1 AS x WHERE FALSE")), "x")
  assert_eq(format_query_csv(db.query("SELECT NULL AS x")), "x\nNULL")
}

///|
test "query --csv quotes headers and embedded CR, LF and CRLF" {
  let db = @sqlopt.Database::new()
  let result = db.query("SELECT 'a\rb' AS a, 'c\nd' AS b, 'e\r\nf' AS c")
  let renamed = { ..result, columns: ["a,b", "c\"d", "e\nf"], }
  assert_eq(
    format_query_csv(renamed),
    "\"a,b\",\"c\"\"d\",\"e\nf\"\n\"a\rb\",\"c\nd\",\"e\r\nf\"",
  )
}

///|
test "query --csv returns rows in query order with exactly one separator" {
  let db = @sqlopt.Database::new()
  let _ = db.exec_script(
    "CREATE TABLE t(id INT, label TEXT); INSERT INTO t VALUES (1,'plain'),(2,'\"quoted\"');",
  )
  assert_eq(
    format_query_csv(db.query("SELECT * FROM t ORDER BY id DESC")),
    "id,label\n2,\"\"\"quoted\"\"\"\n1,plain",
  )
}

///|
test "query arguments require a single SELECT and an optional setup script" {
  assert_eq(
    parse_query_args(["sqlopt", "query", "--csv", "SELECT 1"]),
    Some((None, "SELECT 1")),
  )
  assert_eq(
    parse_query_args([
      "sqlopt", "query", "--csv", "--setup", "ANALYZE;", "SELECT 2",
    ]),
    Some((Some("ANALYZE;"), "SELECT 2")),
  )
  for
    args in [
      ["sqlopt", "query"],
      ["sqlopt", "query", "--csv"],
      ["sqlopt", "query", "--csv", " \t "],
      ["sqlopt", "query", "--csv", "--setup"],
      ["sqlopt", "query", "--csv", "--setup", "ANALYZE;"],
      ["sqlopt", "query", "--csv", "SELECT 1", "SELECT 2"],
      ["sqlopt", "query", "--other", "SELECT 1"],
    ] {
    assert_true(parse_query_args(args) is None)
  }
}
