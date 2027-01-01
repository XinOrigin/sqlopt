///|
/// The wide variant puts a.v, a.s and a.spare at IDs 62, 63 and 64.
fn pruning_catalog(wide : Bool) -> @types.Catalog raise {
  let catalog = @types.Catalog::new()
  let cols : Array[@types.ColumnDef] = [
    { name: "k", col_type: TInt, nullable: false, },
    { name: "v", col_type: TInt, nullable: true, },
    { name: "s", col_type: TInt, nullable: false, },
    { name: "spare", col_type: TInt, nullable: false, },
  ]
  let padding = if wide { 61 } else { 0 }
  let prefix : Array[@types.ColumnDef] = Array::makei(padding, i => {
    name: "pad\{i}",
    col_type: TInt,
    nullable: true,
  })
  let a = catalog.create_table("a", prefix + cols)
  let b = catalog.create_table("b", cols)
  let c = catalog.create_table("c", cols)
  for (k, s) in [(1, 3), (2, 1), (3, 2), (4, 0)] {
    a.insert_row(
      Array::make(padding, @types.Value::Null) +
      [Int(k), Int(k * 11), Int(s), Int(100 + k)],
    )
  }
  b.insert_row([Int(1), Int(101), Int(2), Int(8)])
  b.insert_row([Int(1), Int(102), Int(4), Int(9)])
  b.insert_row([Int(2), Int(201), Int(1), Int(8)])
  b.insert_row([Int(3), Null, Int(3), Int(7)])
  b.insert_row([Int(5), Int(501), Int(5), Int(9)])
  c.insert_row([Int(1), Int(101), Int(3), Int(6)])
  c.insert_row([Int(2), Int(202), Int(1), Int(7)])
  c.insert_row([Int(5), Int(501), Int(4), Int(9)])
  catalog
}

///|
fn pruning_scans(
  plan : @plan.LogicalPlan,
  scans : Map[String, Array[String]],
) -> Unit {
  match plan {
    LSingleRow(..) => ()
    LScan(table_alias~, out_cols~, ..) =>
      scans[table_alias] = out_cols.map(c => c.base_col)
    LJoin(left~, right~, ..) => {
      pruning_scans(left, scans)
      pruning_scans(right, scans)
    }
    LSetOp(first~, ops~, ..) => {
      pruning_scans(first, scans)
      for pair in ops {
        pruning_scans(pair.1, scans)
      }
    }
    LProject(input~, ..)
    | LFilter(input~, ..)
    | LAggregate(input~, ..)
    | LWindow(input~, ..)
    | LSort(input~, ..)
    | LDistinct(input~, ..)
    | LLimit(input~, ..) => pruning_scans(input, scans)
  }
}

///|
fn pruning_check(
  sql : String,
  expected : Array[Array[@types.Value]],
  scans~ : Map[String, Array[String]] = Map([]),
) -> Unit raise {
  for wide in [false, true] {
    let catalog = pruning_catalog(wide)
    let stats = @stats.StatsCatalog::new()
    stats.analyze_catalog(catalog)
    let bound = @plan.bind_select(catalog, @sql.parse_select_sql(sql))
    assert_eq(bound.next_col_id >= 63, wide)
    let plans = @optimizer.optimize_all(bound, catalog, stats)
    assert_eq(plans.length(), 9)
    for opt in plans {
      let ctx = "\{opt.level.name()}, wide=\{wide}, \{sql}"
      let actual = @exec.execute_physical(opt.physical, opt.out_names, catalog)
      assert_eq(actual.rows.length(), expected.length(), msg=ctx)
      for i, row in actual.rows {
        assert_true(
          @types.row_equiv(row, expected[i]),
          msg="\{ctx}, row \{i}\n\{actual.format_table()}",
        )
      }
      assert_true(opt.logical.schema() == bound.logical.schema(), msg=ctx)
      if opt.level != O0_Baseline {
        let found = Map([])
        pruning_scans(opt.logical, found)
        for name, columns in scans {
          assert_true(
            found.get(name) == Some(columns),
            msg="\{ctx}, scan \{name}",
          )
        }
        let required = Map([])
        for col in opt.logical.schema() {
          required[col.col_id] = true
        }
        let again = @optimizer.prune_columns(opt.logical, required)
        assert_true(
          physical_equal(again, opt.logical),
          msg="\{ctx}, second pass",
        )
      }
    }
  }
}

///|
test "prune derived join outputs while keeping ON, filters, hidden sort keys and duplicate aliases" {
  pruning_check(
    (
      #|SELECT x.val AS first_v, x.val AS second_v
      #|FROM (SELECT a.k, a.v AS val, a.s, a.spare FROM a) x
      #|JOIN b ON x.k = b.k JOIN c ON b.v = c.v
      #|WHERE b.s >= 2 ORDER BY x.s DESC, c.k
    ),
    [[Int(11), Int(11)]],
    scans={ "a": ["k", "v", "s"], "b": ["k", "v", "s"], "c": ["k", "v"] },
  )
}

///|
test "correlated projection retains outer references from both join inputs" {
  pruning_check(
    (
      #|SELECT a.k, EXISTS (SELECT 1 FROM c WHERE c.s = a.s AND c.v = b.v LIMIT 1)
      #|FROM a JOIN b ON a.k = b.k ORDER BY a.k, b.s
    ),
    [
      [Int(1), Bool(true)],
      [Int(1), Bool(false)],
      [Int(2), Bool(false)],
      [Int(3), Bool(false)],
    ],
    scans={ "a": ["k", "s"], "b": ["k", "v", "s"] },
  )
}

///|
test "semi and anti joins retain correlation keys without leaking right-side columns" {
  for (op, rows) in [("EXISTS", [11]), ("NOT EXISTS", [11, 22, 33])] {
    pruning_check(
      "SELECT a.v FROM a JOIN b ON a.k = b.k WHERE \{op} (SELECT c.spare FROM c WHERE c.v = b.v) ORDER BY a.v",
      rows.map(v => [@types.Value::Int(v)]),
      scans={ "a": ["k", "v"], "b": ["k", "v"], "c": ["v"] },
    )
  }
}

///|
test "aggregate pruning retains group and HAVING keys and removes unused arguments" {
  pruning_check(
    (
      #|SELECT a.v, d.n FROM a JOIN
      #|  (SELECT k, SUM(spare) AS unused, COUNT(*) AS n FROM b
      #|   GROUP BY k HAVING MIN(s) > 1) d ON a.k = d.k ORDER BY a.v
    ),
    [[Int(11), Int(2)], [Int(33), Int(1)]],
    scans={ "a": ["k", "v"], "b": ["k", "s"] },
  )
}

///|
test "a scalar aggregate with no live outputs still returns one row on empty input" {
  pruning_check(
    "SELECT COUNT(*) FROM a CROSS JOIN (SELECT SUM(spare) AS unused FROM b WHERE k < 0) d",
    [[Int(4)]],
    scans={ "a": [], "b": ["k"] },
  )
}

///|
test "drop unused window specs but keep live partition, ordering and value columns" {
  pruning_check(
    (
      #|SELECT a.v, d.running FROM a JOIN
      #| (SELECT k, SUM(spare) OVER () AS unused,
      #|         SUM(v) OVER (PARTITION BY k ORDER BY s) AS running
      #|  FROM b) d ON a.k = d.k ORDER BY a.v, d.running
    ),
    [
      [Int(11), Int(101)],
      [Int(11), Int(203)],
      [Int(22), Int(201)],
      [Int(33), Null],
    ],
    scans={ "a": ["k", "v"], "b": ["k", "v", "s"] },
  )
}

///|
test "window above reordered three-way join preserves projected slots" {
  pruning_check(
    (
      #|SELECT d.av, d.bv, d.cv, d.rn FROM
      #| (SELECT a.v AS av, b.v AS bv, c.v AS cv, c.spare,
      #|  ROW_NUMBER() OVER (PARTITION BY a.k ORDER BY b.s) AS rn
      #|  FROM b JOIN a ON a.k = b.k JOIN c ON b.k = c.k) d
      #|ORDER BY d.av, d.rn
    ),
    [
      [Int(11), Int(101), Int(101), Int(1)],
      [Int(11), Int(102), Int(101), Int(2)],
      [Int(22), Int(201), Int(202), Int(1)],
    ],
    scans={ "a": ["k", "v"], "b": ["k", "v", "s"], "c": ["k", "v"] },
  )
}

///|
test "UNION ALL uses positions across different column IDs and preserves duplicates" {
  pruning_check(
    (
      #|WITH d AS (SELECT k, spare, v AS val FROM b UNION ALL SELECT k, s, v FROM c)
      #|SELECT a.v, d.val FROM a JOIN d ON a.k = d.k ORDER BY a.v, d.val
    ),
    [
      [Int(11), Int(101)],
      [Int(11), Int(101)],
      [Int(11), Int(102)],
      [Int(22), Int(201)],
      [Int(22), Int(202)],
      [Int(33), Null],
    ],
    scans={ "a": ["k", "v"], "b": ["k", "v"], "c": ["k", "v"] },
  )
}

///|
test "DISTINCT and set membership retain unprojected tuple keys" {
  for
    (sub, n) in [
      ("SELECT DISTINCT k, v FROM b", 4),
      ("SELECT k, v FROM b UNION SELECT k, v FROM c", 5),
      ("SELECT k, v FROM b INTERSECT SELECT k, v FROM c", 1),
      ("SELECT k, v FROM b EXCEPT SELECT k, v FROM c", 3),
    ] {
    pruning_check(
      "WITH d AS (\{sub}) SELECT COUNT(*) FROM a JOIN d ON a.k = d.k",
      [[Int(n)]],
      scans={ "a": ["k"], "b": ["k", "v"] },
    )
  }
}

///|
test "unused derived projection must still evaluate reachable division errors" {
  for wide in [false, true] {
    let catalog = pruning_catalog(wide)
    bool_expect_exec_error(
      "SELECT a.v FROM a JOIN (SELECT k, 1 / (s - 2) AS bad FROM b) d ON a.k = d.k",
      "Division by zero",
      catalog~,
    )
  }
}

///|
test "outer filters cannot erase errors in unused projected expressions" {
  for wide in [false, true] {
    bool_expect_exec_error(
      "SELECT d.k FROM (SELECT k, 1 / (s - 3) AS bad FROM a) d WHERE d.k > 1",
      "Division by zero",
      catalog=pruning_catalog(wide),
    )
  }
}

///|
test "EXISTS unnesting cannot discard a failing projection" {
  for wide in [false, true] {
    bool_expect_exec_error(
      "SELECT a.k FROM a JOIN b ON a.k=b.k WHERE EXISTS (SELECT 1 / (s - 3) FROM c WHERE c.k = a.k)",
      "Division by zero",
      catalog=pruning_catalog(wide),
    )
  }
}

///|
test "prune_columns honors false entries and a repeated column at the 62 to 63 boundary" {
  for width in [62, 63] {
    let catalog = @types.Catalog::new()
    let table = catalog.create_table(
      "t",
      Array::makei(width, i => {
        name: "v\{i}",
        col_type: TInt,
        nullable: false,
      }),
    )
    table.insert_row(Array::makei(width, i => @types.Value::Int(i)))
    let sql = "SELECT v0 AS unused, v0 AS retained, v1 FROM t"
    let bound = @plan.bind_select(catalog, @sql.parse_select_sql(sql))
    let cols = bound.logical.schema()
    assert_eq(cols[1].col_id.id, width)
    let req : Map[@plan.ColId, Bool] = Map([])
    req[cols[0].col_id] = false
    req[cols[1].col_id] = true
    let pruned = @optimizer.prune_columns(bound.logical, req)
    assert_true(pruned.schema() == [cols[1]])
    guard pruned
      is LProject(input=LScan(out_cols~, ..), exprs=[(cid, Col(source))], ..) else {
      fail("Expected one live slot")
    }
    assert_true(cid == cols[1].col_id && source == cols[0].col_id)
    assert_true(out_cols.length() == 1 && out_cols[0].col_id == source)
    assert_true(physical_equal(pruned, @optimizer.prune_columns(pruned, req)))
    assert_eq(bound.logical.schema().length(), 3)
  }
}

///|
test "FULL USING retains both raw keys for the coalesced join key through a derived table" {
  pruning_check(
    (
      #|SELECT d.k, d.av, d.cv FROM
      #| (SELECT k, a.v AS av, c.v AS cv, a.spare FROM a FULL JOIN c USING (k)) d
      #| LEFT JOIN b ON d.k = b.k ORDER BY d.k, b.s
    ),
    [
      [Int(1), Int(11), Int(101)],
      [Int(1), Int(11), Int(101)],
      [Int(2), Int(22), Int(202)],
      [Int(3), Int(33), Null],
      [Int(4), Int(44), Null],
      [Int(5), Null, Int(501)],
    ],
    scans={ "a": ["k", "v"], "b": ["k", "s"], "c": ["k", "v"] },
  )
}

///|
test "ORDER BY LIMIT retains a hidden key when the last window output is pruned" {
  pruning_check(
    (
      #|SELECT a.v FROM a JOIN
      #| (SELECT b.k, RANK() OVER (ORDER BY b.spare) AS unused FROM b
      #|  ORDER BY b.s LIMIT 2 OFFSET 1) d ON d.k=a.k ORDER BY a.v
    ),
    [[Int(11)], [Int(33)]],
    scans={ "a": ["k", "v"], "b": ["k", "s"] },
  )
}

///|
test "zero-column UNION ALL inputs retain row multiplicity" {
  pruning_check(
    (
      #|WITH d AS (SELECT k, spare FROM b UNION ALL SELECT k, v FROM c)
      #|SELECT COUNT(*) FROM a CROSS JOIN d
    ),
    [[Int(32)]],
    scans={ "a": [], "b": [], "c": [] },
  )
}

///|
test "UNION ALL keeps a shared slot when only one branch can raise" {
  pruning_check(
    (
      #|WITH d AS (SELECT k, spare, v FROM b UNION ALL SELECT k, 1 / s, v FROM c)
      #|SELECT a.v, d.v FROM a JOIN d ON d.k=a.k ORDER BY a.v, d.v
    ),
    [
      [Int(11), Int(101)],
      [Int(11), Int(101)],
      [Int(11), Int(102)],
      [Int(22), Int(201)],
      [Int(22), Int(202)],
      [Int(33), Null],
    ],
    scans={ "a": ["k", "v"], "b": ["k", "v", "spare"], "c": ["k", "v", "s"] },
  )
}

///|
test "correlated IN does not evaluate its projected RHS for rejected rows" {
  pruning_check(
    (
      #|SELECT a.v FROM a JOIN b ON a.k=b.k
      #|WHERE a.k IN (SELECT 4 / (5 - c.k) FROM c WHERE c.k=a.k) ORDER BY a.v
    ),
    [[Int(11)], [Int(11)]],
  )
}

///|
test "NOT IN preserves NULL from a subquery and the empty-set case" {
  pruning_check(
    (
      #|SELECT a.k, c.v NOT IN (SELECT b.v FROM b WHERE b.k = a.k) AS missing
      #|FROM a LEFT JOIN c ON a.k = c.k ORDER BY a.k
    ),
    [
      [Int(1), Bool(false)],
      [Int(2), Bool(true)],
      [Int(3), Null],
      [Int(4), Bool(true)],
    ],
    scans={ "a": ["k"], "c": ["k", "v"] },
  )
}

///|
test "unused aggregate and window arguments still evaluate reachable errors" {
  for wide in [false, true] {
    for
      expr in [
        "SUM(1 / (s - 3))", "SUM(1 / (s - 3)) OVER ()", "ROW_NUMBER() OVER (ORDER BY 1 / (s - 3))",
      ] {
      bool_expect_exec_error(
        "SELECT COUNT(*) FROM (SELECT \{expr} AS bad FROM a) d",
        "Division by zero",
        catalog=pruning_catalog(wide),
      )
    }
  }
}

///|
test "EXISTS cannot strip a hidden ORDER BY expression that reports an error" {
  for wide in [false, true] {
    bool_expect_exec_error(
      "SELECT a.v FROM a WHERE EXISTS (SELECT b.k FROM b WHERE b.k=a.k ORDER BY 1 / (b.s - 2))",
      "Division by zero",
      catalog=pruning_catalog(wide),
    )
  }
}

///|
test "independent O8 planning only falls back for required error evaluation" {
  let catalog = pruning_catalog(true)
  for (extra, eager) in [("spare", false), ("1 / s", true)] {
    let sql = "SELECT a.v FROM a JOIN (SELECT k, \{extra} AS unused FROM b) d ON a.k=d.k ORDER BY a.v"
    let bound = @plan.bind_select(catalog, @sql.parse_select_sql(sql))
    let opt = @optimizer.optimize_bound(
      bound,
      catalog,
      @stats.StatsCatalog::new(),
      O8_CompiledPipeline,
    )
    assert_eq(opt.physical is PVectorTier(tier=8, ..), !eager)
    let result = @exec.execute_physical(opt.physical, opt.out_names, catalog)
    assert_eq(result.rows.length(), 4)
    for i, v in [11, 11, 22, 33] {
      assert_true(@types.row_equiv(result.rows[i], [Int(v)]))
    }
  }
}

///|
test "invalid required IDs do not alias live slots or determine mask size" {
  for wide in [false, true] {
    let catalog = pruning_catalog(wide)
    let bound = @plan.bind_select(
      catalog,
      @sql.parse_select_sql("SELECT k, s, spare FROM a"),
    )
    let cols = bound.logical.schema()
    let req : Map[@plan.ColId, Bool] = Map([])
    req[{ id: -1, }] = true
    req[{ id: 2147483647, }] = true
    req[cols[2].col_id] = true
    let pruned = @optimizer.prune_columns(bound.logical, req)
    assert_true(pruned.schema() == [cols[2]])
    guard pruned is LProject(input=LScan(out_cols=[col], ..), ..) else {
      fail("Expected exactly one scan slot")
    }
    assert_eq(col.base_col, "spare")
    assert_eq(col.col_id.id, if wide { 64 } else { 3 })
    assert_eq(req.length(), 3)
  }
}

///|
test "EXCEPT after UNION ALL compares hidden columns including NULL" {
  pruning_check(
    (
      #|WITH d AS (SELECT k, v FROM b UNION ALL SELECT k, v FROM c
      #|           EXCEPT SELECT k, v FROM a)
      #|SELECT COUNT(*) FROM a x JOIN d ON x.k = d.k
    ),
    [[Int(5)]],
    scans={ "a": ["k", "v"], "b": ["k", "v"], "c": ["k", "v"], "x": ["k"] },
  )
}

///|
test "prune both neighbors of a framed window with empty frames and an unmatched row" {
  pruning_check(
    (
      #|SELECT a.k, d.prev FROM a LEFT JOIN (
      #| SELECT k, s, ROW_NUMBER() OVER (PARTITION BY spare ORDER BY s) AS pre,
      #| SUM(v) OVER (PARTITION BY k ORDER BY s ROWS BETWEEN 1 PRECEDING AND 1 PRECEDING) AS prev,
      #| RANK() OVER (ORDER BY spare) AS post FROM b
      #|) d ON a.k = d.k ORDER BY a.k, d.s
    ),
    [
      [Int(1), Null],
      [Int(1), Int(101)],
      [Int(2), Null],
      [Int(3), Null],
      [Int(4), Null],
    ],
    scans={ "a": ["k"], "b": ["k", "v", "s"] },
  )
}

///|
test "an empty first UNION ALL branch cannot hide errors in an unused second slot" {
  for wide in [false, true] {
    bool_expect_exec_error(
      (
        #|WITH d AS (SELECT k, v FROM b WHERE k < 0
        #|           UNION ALL SELECT k, 1 / (s - 1) FROM c)
        #|SELECT COUNT(*) FROM a JOIN d ON a.k = d.k
      ),
      "Division by zero",
      catalog=pruning_catalog(wide),
    )
  }
}

///|
test "unused projections preserve CASE short circuiting and the first reachable error" {
  for wide in [false, true] {
    bool_expect_exec_error(
      (
        #|SELECT d.k FROM (
        #| SELECT k, CASE WHEN s = 0 THEN NULL ELSE 10 / s END AS guarded,
        #| CASE WHEN s = 0 THEN (-2147483647 - 1) % (s - 1) ELSE NULL END AS overflowed,
        #| 1 / s AS later FROM a
        #|) d
      ),
      "Integer modulo overflow",
      catalog=pruning_catalog(wide),
    )
  }
}
