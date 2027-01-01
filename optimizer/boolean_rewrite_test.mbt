///|
fn bool_bind(catalog : @types.Catalog, sql : String) -> @plan.BoundQuery raise {
  @plan.bind_select(catalog, @sql.parse_select_sql(sql))
}

///|
fn bool_projection(sql : String) -> @plan.BExpr raise {
  let bound = bool_bind(@types.Catalog::new(), "SELECT " + sql)
  guard bound.logical is LProject(exprs=[(_, expr)], ..) else {
    fail("Expected one projection for \{sql}")
  }
  expr
}

///|
fn bool_run_all(
  catalog : @types.Catalog,
  sql : String,
  expected : Array[Array[@types.Value]],
) -> Unit raise {
  let bound = bool_bind(catalog, sql)
  for opt in @optimizer.optimize_all(bound, catalog, @stats.StatsCatalog::new()) {
    let actual = @exec.execute_physical(opt.physical, opt.out_names, catalog).rows
    let context = "\{opt.level.name()} for \{sql}"
    assert_eq(actual.length(), expected.length(), msg=context)
    for i, row in actual {
      assert_true(
        @types.row_equiv(row, expected[i]),
        msg="\{context}, row \{i}",
      )
    }
  }
}

///|
fn bool_expect_exec_error(
  sql : String,
  expected : String,
  catalog~ : @types.Catalog = @types.Catalog::new(),
) -> Unit raise {
  let bound = bool_bind(catalog, sql)
  for opt in @optimizer.optimize_all(bound, catalog, @stats.StatsCatalog::new()) {
    let context = "\{opt.level.name()} for \{sql}"
    try @exec.execute_physical(opt.physical, opt.out_names, catalog) catch {
      @types.ExecError(message) => assert_eq(message, expected, msg=context)
      err => fail("Unexpected error \{err} at \{context}")
    } noraise {
      _ => fail("Expected \{expected} at \{context}")
    }
  }
}

///|
test "AND and OR fold the complete SQL three-valued truth tables" {
  let values : Array[@types.Value] = [Bool(true), Bool(false), Null]
  let and_table : Array[Array[@types.Value]] = [
    [Bool(true), Bool(false), Null],
    [Bool(false), Bool(false), Bool(false)],
    [Null, Bool(false), Null],
  ]
  let or_table : Array[Array[@types.Value]] = [
    [Bool(true), Bool(true), Bool(true)],
    [Bool(true), Bool(false), Null],
    [Bool(true), Null, Null],
  ]
  for i, left in values {
    for j, right in values {
      for
        (op, expected) in [
          (@sql.BinOp::And, and_table[i][j]),
          (Or, or_table[i][j]),
        ] {
        let expr : @plan.BExpr = Binary(op~, Lit(left), Lit(right))
        guard @optimizer.fold_expr(expr) is Lit(actual) else {
          fail(
            "Expected a literal for \{left.format()} \{op.symbol()} \{right.format()}",
          )
        }
        assert_true(@types.row_equiv([actual], [expected]))
      }
    }
  }
}

///|
test "mixed constant AND OR and NOT retain false true and unknown" {
  let cases : Array[(String, @types.Value)] = [
    ("NOT ((NULL OR FALSE) AND (TRUE OR NULL))", Null),
    ("NOT ((NULL AND FALSE) OR (FALSE AND NULL))", Bool(true)),
    ("(NULL AND (FALSE OR TRUE)) OR (NULL AND FALSE)", Null),
    ("(NULL OR (FALSE AND TRUE)) AND (TRUE OR NULL)", Null),
    ("(NOT NULL OR (TRUE AND FALSE)) AND NOT (FALSE OR TRUE)", Bool(false)),
    ("(NULL OR TRUE) AND NOT (NULL AND FALSE)", Bool(true)),
    ("NOT (NOT (NULL = 1) OR (1 = 2 AND NULL))", Null),
    ("(1 = 1 OR NULL) AND (NULL IS NULL OR FALSE)", Bool(true)),
    ("NOT (NULL IS NOT NULL OR (NULL = NULL AND TRUE))", Null),
    ("COALESCE(NOT (NULL OR FALSE), TRUE AND NOT FALSE)", Bool(true)),
    (
      "CASE WHEN NOT (NULL AND TRUE) THEN FALSE ELSE TRUE OR NULL END",
      Bool(true),
    ),
    ("(NULL AND NOT (NULL OR FALSE)) IS NOT NULL", Bool(false)),
  ]
  for (sql, expected) in cases {
    guard @optimizer.fold_expr(bool_projection(sql)) is Lit(actual) else {
      fail("Expected a literal for \{sql}")
    }
    assert_true(@types.row_equiv([actual], [expected]), msg=sql)
  }
}

///|
test "double negation and boolean identities preserve scalar coercion" {
  let catalog = @types.Catalog::new()
  let t = catalog.create_table("t", [
    { name: "n", col_type: TInt, nullable: true, },
  ])
  t.insert_row([Int(1)])
  t.insert_row([Null])
  bool_run_all(
    catalog,
    "SELECT NOT NOT n, n AND TRUE, FALSE OR n FROM t ORDER BY n",
    [[Bool(false), Bool(false), Bool(false)], [Null, Null, Null]],
  )
}

///|
test "a nullable predicate and its negation can both be unknown" {
  let catalog = @types.Catalog::new()
  let t = catalog.create_table("t", [
    { name: "n", col_type: TInt, nullable: true, },
  ])
  let values : Array[@types.Value] = [Int(1), Int(2), Null]
  for value in values {
    t.insert_row([value])
  }
  bool_run_all(
    catalog,
    "SELECT (n = 1 OR NOT (n = 1)), (n = 1 AND NOT (n = 1)), (n = 1 AND n = 1) FROM t ORDER BY n",
    [
      [Bool(true), Bool(false), Bool(true)],
      [Bool(true), Bool(false), Bool(false)],
      [Null, Null, Null],
    ],
  )
}

///|
test "NOT over AND and OR matches De Morgan throughout the 3VL matrix" {
  let catalog = @types.Catalog::new()
  let t = catalog.create_table("t", [
    { name: "id", col_type: TInt, nullable: false, },
    { name: "a", col_type: TBool, nullable: true, },
    { name: "b", col_type: TBool, nullable: true, },
  ])
  let values : Array[@types.Value] = [Bool(true), Bool(false), Null]
  let mut id = 0
  for a in values {
    for b in values {
      t.insert_row([Int(id), a, b])
      id += 1
    }
  }
  bool_run_all(
    catalog,
    "SELECT NOT (a AND b), NOT (a OR b), NOT (a OR (b AND (a IS NULL))) FROM t ORDER BY id",
    [
      [Bool(false), Bool(false), Bool(false)],
      [Bool(true), Bool(false), Bool(false)],
      [Null, Bool(false), Bool(false)],
      [Bool(true), Bool(false), Bool(true)],
      [Bool(true), Bool(true), Bool(true)],
      [Bool(true), Null, Bool(true)],
      [Null, Bool(false), Bool(false)],
      [Bool(true), Null, Null],
      [Null, Null, Null],
    ],
  )
}

///|
test "boolean annihilators keep reached division and type errors" {
  bool_expect_exec_error("SELECT (1 / 0 = 1) OR TRUE", "Division by zero")
  bool_expect_exec_error(
    "SELECT (('x' + 1) = 2) OR TRUE", "Operator '+' requires numeric operands",
  )
  bool_expect_exec_error(
    "SELECT NOT ((-'x' = 1) AND FALSE)", "Unary '-' requires numeric operand",
  )
}

///|
test "nested short-circuiting skips dead operands but evaluates after unknown" {
  let catalog = @types.Catalog::new()
  bool_run_all(
    catalog,
    "SELECT NOT (TRUE OR (NULL AND (1 / 0 = 3))), NOT (FALSE AND (NULL OR (1 / 0 = 3)))",
    [[Bool(false), Bool(true)]],
  )
  bool_expect_exec_error("SELECT NOT (NULL OR (1 / 0 = 3))", "Division by zero")
  bool_expect_exec_error(
    "SELECT 1 WHERE NULL AND (1 / 0 = 3)", "Division by zero",
  )
  bool_expect_exec_error(
    "SELECT id FROM l WHERE NULL AND (1 / 0 = 3)",
    "Division by zero",
    catalog=bool_join_catalog(),
  )
}

///|
test "negated singleton IN skips its right operand for a NULL left operand" {
  bool_run_all(
    @types.Catalog::new(),
    "SELECT NOT (NULL IN (1 / 0)), (NULL NOT IN (1 / 0)) IS NULL",
    [[Null, Bool(true)]],
  )
  bool_expect_exec_error("SELECT NOT (1 IN (1 / 0))", "Division by zero")
}

///|
test "a negated singleton IN with nullable column keeps conditional evaluation" {
  let catalog = bool_join_catalog()
  bool_run_all(
    catalog,
    "SELECT NOT (flag IN (1 / 0)) FROM l WHERE flag IS NULL",
    [[Null]],
  )
  bool_expect_exec_error(
    "SELECT NOT (flag IN (1 / 0)) FROM l WHERE flag IS NOT NULL",
    "Division by zero",
    catalog~,
  )
}

///|
fn bool_join_catalog() -> @types.Catalog raise {
  let catalog = @types.Catalog::new()
  let schema : Array[@types.ColumnDef] = [
    { name: "id", col_type: TInt, nullable: false, },
    { name: "flag", col_type: TBool, nullable: true, },
  ]
  let l = catalog.create_table("l", schema)
  let r = catalog.create_table("r", schema)
  for
    (id, flag) in [
      (1, @types.Value::Bool(true)),
      (2, Bool(false)),
      (3, Null),
      (4, Bool(true)),
      (5, Bool(false)),
    ] {
    l.insert_row([Int(id), flag])
  }
  for
    (id, flag) in [
      (1, @types.Value::Bool(false)),
      (2, Bool(true)),
      (3, Null),
      (6, Bool(true)),
    ] {
    r.insert_row([Int(id), flag])
  }
  catalog
}

///|
test "pushdown moves whole single-table OR groups below an inner join" {
  let catalog = bool_join_catalog()
  let sql = "SELECT l.id FROM l JOIN r ON l.id = r.id WHERE (l.flag = TRUE OR l.flag IS NULL) AND (r.flag = FALSE OR r.flag IS NULL) ORDER BY l.id"
  bool_run_all(catalog, sql, [[Int(1)], [Int(3)]])
  let bound = bool_bind(catalog, sql)
  let optimized = @optimizer.rewrite_logical(bound.logical)
  assert_true(
    optimized
    is LProject(
      input=LSort(
        input=LJoin(
          left=LScan(pushed_preds=[Binary(op=Or, _, _)], ..),
          right=LScan(pushed_preds=[Binary(op=Or, _, _)], ..),
          kind=Inner,
          cond=Some(Binary(op=Eq, _, _)),
          ..
        ),
        ..
      ),
      ..
    ),
  )
}

///|
test "cross-table OR with nested AND stays in the join condition" {
  let catalog = bool_join_catalog()
  let sql = "SELECT l.id FROM l JOIN r ON l.id = r.id WHERE (l.flag = TRUE AND r.flag = FALSE) OR r.flag IS NULL ORDER BY l.id"
  bool_run_all(catalog, sql, [[Int(1)], [Int(3)]])
  let bound = bool_bind(catalog, sql)
  let optimized = @optimizer.rewrite_logical(bound.logical)
  assert_true(
    optimized
    is LProject(
      input=LSort(
        input=LJoin(
          left=LScan(pushed_preds=[], ..),
          right=LScan(pushed_preds=[], ..),
          kind=Inner,
          cond=Some(
            Binary(
              op=And,
              Binary(op=Or, Binary(op=And, _, _), _),
              Binary(op=Eq, _, _),
            ),
          ),
          ..
        ),
        ..
      ),
      ..
    ),
  )
}

///|
test "NOT pushes independent conjuncts to each side of an inner join" {
  let catalog = bool_join_catalog()
  let sql = "SELECT l.id FROM l JOIN r ON l.id = r.id WHERE NOT (l.flag IS NULL OR r.flag IS NULL) ORDER BY l.id"
  bool_run_all(catalog, sql, [[Int(1)], [Int(2)]])
  let bound = bool_bind(catalog, sql)
  for
    optimized in [
      @optimizer.rewrite_logical(bound.logical),
      @optimizer.rewrite_and_pushdown_fast(bound.logical, bound.next_col_id),
    ] {
    assert_true(
      optimized
      is LProject(
        input=LSort(
          input=LJoin(
            left=LScan(pushed_preds=[Unary(op=IsNotNull, _)], ..),
            right=LScan(pushed_preds=[Unary(op=IsNotNull, _)], ..),
            kind=Inner,
            ..
          ),
          ..
        ),
        ..
      ),
    )
  }
}

///|
test "negated mixed predicate promotes a left join when it rejects unmatched rows" {
  let catalog = bool_join_catalog()
  let sql = "SELECT l.id FROM l LEFT JOIN r ON l.id = r.id WHERE NOT (r.flag IS NULL OR (r.flag = FALSE AND l.flag = TRUE)) ORDER BY l.id"
  bool_run_all(catalog, sql, [[Int(2)]])
  let bound = bool_bind(catalog, sql)
  let optimized = @optimizer.rewrite_logical(bound.logical)
  assert_true(
    optimized is LProject(input=LSort(input=LJoin(kind=Inner, ..), ..), ..),
  )
}

///|
test "negated mixed predicate preserves unmatched rows allowed by a left join filter" {
  let catalog = bool_join_catalog()
  let sql = "SELECT l.id FROM l LEFT JOIN r ON l.id = r.id WHERE NOT (r.flag IS NOT NULL AND l.flag = TRUE) AND (l.flag = TRUE OR l.flag IS NULL) ORDER BY l.id"
  bool_run_all(catalog, sql, [[Int(3)], [Int(4)]])
  let bound = bool_bind(catalog, sql)
  let optimized = @optimizer.rewrite_logical(bound.logical)
  assert_true(
    optimized
    is LProject(
      input=LSort(
        input=LFilter(
          input=LJoin(
            kind=Left,
            left=LScan(pushed_preds=[Binary(op=Or, _, _)], ..),
            right=LScan(pushed_preds=[], ..),
            ..
          ),
          pred=Binary(op=Or, _, _),
          ..
        ),
        ..
      ),
      ..
    ),
  )
}

///|
test "wide-column predicate pushdown respects null rejection under mixed negation" {
  let catalog = bool_join_catalog()
  let wide_schema : Array[@types.ColumnDef] = [
    { name: "id", col_type: TInt, nullable: false, },
  ]
  for i in 0..<63 {
    wide_schema.push({ name: "pad\{i}", col_type: TInt, nullable: true, })
  }
  let wide = catalog.create_table("wide", wide_schema)
  for id in [1, 2, 3, 4] {
    let row = Array::make(wide_schema.length(), @types.Value::Null)
    row[0] = Int(id)
    wide.insert_row(row)
  }
  let rejecting = "SELECT wide.id FROM wide LEFT JOIN r ON wide.id = r.id WHERE NOT (r.flag IS NULL OR (r.flag = FALSE AND wide.id = 1)) ORDER BY wide.id"
  let accepting = "SELECT wide.id FROM wide LEFT JOIN r ON wide.id = r.id WHERE NOT (r.flag IS NOT NULL AND (r.flag = FALSE OR wide.id = 2)) ORDER BY wide.id"
  for
    (sql, ids, kind) in [
      (rejecting, [[@types.Value::Int(2)]], @sql.JoinKind::Inner),
      (accepting, [[@types.Value::Int(3)], [Int(4)]], Left),
    ] {
    bool_run_all(catalog, sql, ids)
    let bound = bool_bind(catalog, sql)
    assert_true(bound.next_col_id > 63)
    let optimized = @optimizer.rewrite_logical(bound.logical)
    guard optimized is LProject(input=LSort(input~, ..), ..) else {
      fail("Expected sorted projection for \{sql}")
    }
    match input {
      LJoin(kind=actual, ..) | LFilter(input=LJoin(kind=actual, ..), ..) =>
        assert_eq(actual, kind)
      _ => fail("Expected join for \{sql}")
    }
  }
}

///|
test "a right-only disjunction in LEFT JOIN ON keeps the left rows on mismatch" {
  bool_run_all(
    bool_join_catalog(),
    "SELECT l.id, r.id FROM l LEFT JOIN r ON l.id = r.id AND (r.flag = TRUE OR r.flag IS NULL) ORDER BY l.id",
    [
      [Int(1), Null],
      [Int(2), Int(2)],
      [Int(3), Int(3)],
      [Int(4), Null],
      [Int(5), Null],
    ],
  )
}

///|
test "negation outside an IN list preserves unknown on unmatched and NULL values" {
  bool_run_all(
    bool_join_catalog(),
    "SELECT id, NOT (id IN (1, NULL) OR flag = FALSE) FROM l ORDER BY id",
    [
      [Int(1), Bool(false)],
      [Int(2), Bool(false)],
      [Int(3), Null],
      [Int(4), Null],
      [Int(5), Bool(false)],
    ],
  )
}

///|
test "mixed negation preserves unknown for NaN and handles infinite bounds" {
  let catalog = @types.Catalog::new()
  let t = catalog.create_table("t", [
    { name: "id", col_type: TInt, nullable: false, },
    { name: "x", col_type: TFloat, nullable: true, },
  ])
  let values : Array[@types.Value] = [
    Float(0.0 / 0.0),
    Float(1.0 / 0.0),
    Float(-1.0 / 0.0),
    Float(-0.0),
    Null,
  ]
  for id, value in values {
    t.insert_row([Int(id), value])
  }
  bool_run_all(
    catalog,
    "SELECT NOT (x >= 0 OR x IS NULL), NOT (x >= 0 AND x IS NOT NULL) FROM t ORDER BY id",
    [
      [Null, Null],
      [Bool(false), Bool(false)],
      [Bool(true), Bool(true)],
      [Bool(false), Bool(false)],
      [Bool(false), Bool(true)],
    ],
  )
}

///|
test "mixed boolean folds preserve reached Int32 division and modulo overflow" {
  bool_expect_exec_error(
    "SELECT NOT (((-2147483647 - 1) / -1 = 0) AND FALSE)", "Integer division overflow",
  )
  bool_expect_exec_error(
    "SELECT NOT (NULL OR (((-2147483647 - 1) % -1 = 0) OR TRUE))", "Integer modulo overflow",
  )
  bool_run_all(
    @types.Catalog::new(),
    "SELECT NOT (FALSE AND ((-2147483647 - 1) / -1 = 0)), TRUE OR ((-2147483647 - 1) % -1 = 0)",
    [[Bool(true), Bool(true)]],
  )
}

///|
test "an outer filter cannot bypass a fallible inner conjunction" {
  bool_expect_exec_error(
    "SELECT d.id FROM (SELECT id FROM l WHERE NULL AND (1 / 0 = 3)) d WHERE d.id = -1",
    "Division by zero",
    catalog=bool_join_catalog(),
  )
}

///|
test "negated IN skips a fallible singleton for NULL-padded outer join rows" {
  bool_run_all(
    bool_join_catalog(),
    "SELECT l.id, NOT (r.id IN (1 / 0)) FROM l LEFT JOIN r ON l.id = r.id WHERE r.id IS NULL ORDER BY l.id",
    [[Int(4), Null], [Int(5), Null]],
  )
}
