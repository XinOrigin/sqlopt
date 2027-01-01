///|
test "skipping O0 and O1 still compares O8 against O7 and detects a difference" {
  let catalog = @types.Catalog::new()
  let stats = @stats.StatsCatalog::new()
  let plans = prepare_all(
    catalog,
    stats,
    @sql.parse_select_sql("SELECT 1 AS x"),
  )
  plans[8] = prepare(
    catalog,
    stats,
    @sql.parse_select_sql("SELECT 2 AS x"),
    O8_CompiledPipeline,
  )
  let report = inspect_plans(plans, naive_cost_limit=-1.0)
  assert_true(report.reference_level is O7_HolisticFusion)
  assert_true(report.levels[0].comparison is Skipped)
  assert_true(report.levels[1].comparison is Skipped)
  assert_true(report.levels[2].comparison is Matched)
  assert_true(report.levels[7].comparison is Reference)
  assert_true(report.levels[8].comparison is Mismatched)
}

///|
test "inspection compares unordered multisets but respects a compound ORDER BY" {
  let catalog = @types.Catalog::new()
  let stats = @stats.StatsCatalog::new()
  for suffix in ["", " ORDER BY 1"] {
    let stmt = @sql.parse_select_sql(
      "SELECT 1 AS x UNION ALL SELECT 2" + suffix,
    )
    let plans = prepare_all(catalog, stats, stmt)
    plans[8] = prepare(
      catalog,
      stats,
      @sql.parse_select_sql("SELECT 2 AS x UNION ALL SELECT 1"),
      O8_CompiledPipeline,
    )
    let report = inspect_plans(plans)
    if suffix == "" {
      assert_true(report.levels[8].comparison is Matched)
    } else {
      assert_true(report.levels[8].comparison is Mismatched)
    }
    assert_true(report.result.rows[0][0] is Int(1))
  }
}

///|
test "inspection compares rows beyond the web preview" {
  let catalog = @types.Catalog::new()
  let stats = @stats.StatsCatalog::new()
  let t = catalog.create_table("t", [
    { name: "x", col_type: TInt, nullable: false, },
  ])
  for i in 0..<101 {
    t.insert_row([Int(i)])
  }
  let stmt = @sql.parse_select_sql("SELECT x FROM t ORDER BY x")
  let plans = prepare_all(catalog, stats, stmt)
  plans[8] = prepare(
    catalog,
    stats,
    @sql.parse_select_sql(
      "SELECT x FROM t WHERE x < 100 UNION ALL SELECT 999 ORDER BY x",
    ),
    O8_CompiledPipeline,
  )
  let report = inspect_plans(plans)
  assert_eq(report.result.rows.length(), 101)
  assert_true(report.levels[8].comparison is Mismatched)
}
