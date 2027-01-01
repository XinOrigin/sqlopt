///|
test "prepared SELECT explains without evaluating and runs its displayed plan" {
  let catalog = @types.Catalog::new()
  let stats = @stats.StatsCatalog::new()
  let stmt = @sql.parse_select_sql("SELECT 42 AS answer")
  let prepared = @query.prepare(catalog, stats, stmt, O7_HolisticFusion)
  let text = prepared.explain()
  assert_true(text.contains("Optimization Level: O7_HolisticFusion"))
  assert_true(text.contains(prepared.physical_plan()))
  let result = prepared.execute()
  assert_eq(result.columns, ["answer"])
  assert_true(result.rows[0][0] is Int(42))

  let bad = @query.prepare(
    catalog,
    stats,
    @sql.parse_select_sql("SELECT 1 / 0"),
    O0_Baseline,
  )
  assert_true(bad.explain().contains("ProjectExec"))
  let failed = try {
    let _ = bad.execute()
    false
  } catch {
    @types.ExecError(_) => true
    _ => false
  }
  assert_true(failed)
}

///|
test "inspection covers top-level and nested sets, aliases, NULL keys and the compound tail" {
  let catalog = @types.Catalog::new()
  let stats = @stats.StatsCatalog::new()
  let sql =
    #|WITH t(x) AS (SELECT NULL UNION ALL SELECT 2 UNION ALL SELECT NULL)
    #|SELECT x AS item FROM t UNION SELECT 1 AS other
    #|ORDER BY item ASC LIMIT 2 OFFSET 1
  let report = @query.inspect(catalog, stats, sql)
  assert_true(report.reference_level is O0_Baseline)
  assert_eq(report.result.columns, ["item"])
  assert_eq(report.result.rows.length(), 2)
  assert_true(report.result.rows[0][0] is Int(2))
  assert_true(report.result.rows[1][0] is Null)
  assert_eq(report.levels.length(), 9)
  for i, tier in report.levels {
    if i == 0 {
      assert_true(tier.comparison is Reference)
    } else {
      assert_true(tier.comparison is Matched)
    }
    let prepared = @query.prepare(
      catalog,
      stats,
      @sql.parse_select_sql(sql),
      tier.level,
    )
    assert_eq(tier.physical_plan, prepared.physical_plan())
    assert_true(tier.physical_plan.contains("SetOpExec(branches=3)"))
    assert_true(tier.logical_plan.contains("Branch 1:"))
    assert_true(tier.logical_plan.contains("order_by=1, limit=2, offset=1"))
    let direct = prepared.execute()
    assert_eq(tier.stats.total_work(), direct.stats.total_work())
    assert_eq(tier.stats.logical_work(), direct.stats.logical_work())
    assert_eq(tier.stats.output_rows, 2)
    assert_true(@types.results_equiv(direct, report.result, ordered=true))
  }
}
