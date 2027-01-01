///|
test "all levels reuse common stages and match independent optimization" {
  let catalog = @types.Catalog::new()
  let stats = @stats.StatsCatalog::new()
  let t = catalog.create_table("t", [
    { name: "id", col_type: TInt, nullable: false, },
  ])
  t.insert_row([Int(1)])
  t.insert_row([Int(2)])
  stats.analyze_table(t)
  let stmt = @sql.parse_select_sql("SELECT COUNT(*) FROM t WHERE id >= 1")
  let bound = @plan.bind_select(catalog, stmt)
  let all = @optimizer.optimize_all(bound, catalog, stats)
  assert_eq(all.length(), 9)
  for i, opt in all {
    assert_true(opt.level.name().has_prefix("O" + i.to_string() + "_"))
    let one = @optimizer.optimize_bound(bound, catalog, stats, opt.level)
    assert_eq(
      @plan.format_logical_plan(opt.logical, opt.col_names),
      @plan.format_logical_plan(one.logical, one.col_names),
    )
    assert_eq(
      @plan.format_physical_plan(opt.physical),
      @plan.format_physical_plan(one.physical),
    )
    assert_eq(opt.memo_groups, one.memo_groups)
    assert_eq(opt.memo_exprs, one.memo_exprs)
  }
  assert_true(physical_equal(all[1].logical, all[2].logical))
  assert_true(physical_equal(all[3].logical, all[6].logical))
  guard all[6].physical is PVectorTier(input~, ..) else { fail("Expected O6") }
  assert_true(physical_equal(input, all[5].physical))
  guard all[7].physical is PVectorTier(prog=Some(program), ..) else {
    fail("Expected O7 program")
  }
  guard all[8].physical is PVectorTier(prog=Some(compiled), ..) else {
    fail("Expected O8 program")
  }
  assert_true(physical_equal(program, compiled))
}
