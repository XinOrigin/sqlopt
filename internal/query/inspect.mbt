///|
pub(all) enum Comparison {
  Skipped
  Reference
  Matched
  Mismatched
}

///|
pub struct LevelReport {
  level : @plan.OptLevel
  comparison : Comparison
  stats : @types.ExecStats
  memo_groups : Int32
  memo_exprs : Int32
  cost : @plan.PlanCost
  logical_plan : String
  physical_plan : String
}

///|
pub struct Inspection {
  reference_level : @plan.OptLevel
  result_level : @plan.OptLevel
  result : @types.QueryResult
  levels : Array[LevelReport]
}

///|
fn prepare_all(
  catalog : @types.Catalog,
  stats : @stats.StatsCatalog,
  stmt : @sql.SelectStmt,
) -> Array[Prepared] raise @types.SqlOptError {
  let (bound, tail) = bind(catalog, stmt)
  let plans : Array[Prepared] = @optimizer.optimize_all(
    bound[0],
    catalog,
    stats,
  ).map(first => { catalog, branches: [first], tail, })
  for i in 1..<bound.length() {
    let branch = @optimizer.optimize_all(bound[i], catalog, stats)
    for j, plan in plans {
      plan.branches.push(branch[j])
    }
  }
  plans
}

///|
fn Prepared::level(self : Prepared) -> @plan.OptLevel {
  self.branches[0].level
}

///|
priv struct Estimate {
  cost : @plan.PlanCost
  memo_groups : Int32
  memo_exprs : Int32
  skipped : Bool
}

///|
/// Use the same additive estimates as PSetOp. The guard covers the entire
/// statement, including a costly branch after a cheap first SELECT.
fn Prepared::estimate(self : Prepared, naive_cost_limit : Double) -> Estimate {
  let mut memo_groups = 0
  let mut memo_exprs = 0
  let mut total_cost = 0.0
  let mut est_rows = 0.0
  for branch in self.branches {
    memo_groups += branch.memo_groups
    memo_exprs += branch.memo_exprs
    let cost = branch.physical.cost()
    total_cost += cost.total_cost
    est_rows += cost.est_rows
  }
  let skipped = self.level() is (O0_Baseline | O1_Rewrite) &&
    total_cost > naive_cost_limit
  { cost: { total_cost, est_rows, }, memo_groups, memo_exprs, skipped, }
}

///|
fn Prepared::shares_logical_plan(self : Prepared, other : Prepared) -> Bool {
  for i, branch in self.branches {
    if !physical_equal(branch.logical, other.branches[i].logical) {
      return false
    }
  }
  true
}

///|
/// Sort a copy once for the reference, leaving preview rows in execution order.
fn canonical_result(
  res : @types.QueryResult,
  ordered : Bool,
) -> @types.QueryResult {
  if ordered || res.rows.length() < 2 {
    return res
  }
  let rows = res.rows.copy()
  rows.sort_by(@types.canonical_row_cmp)
  { ..res, rows, }
}

///|
fn inspect_plans(
  plans : Array[Prepared],
  naive_cost_limit~ : Double = 5.0e8,
) -> Inspection raise @types.SqlOptError {
  let estimates = plans.map(p => p.estimate(naive_cost_limit))
  let result_level = @plan.OptLevel::O7_HolisticFusion
  let reference_level = if estimates[0].skipped {
    result_level
  } else {
    O0_Baseline
  }
  guard plans.iter().find_first(p => p.level() == reference_level)
    is Some(reference) else {
    raise @types.PlanError(
      "Missing reference plan for " + reference_level.name(),
    )
  }
  let ordered = match reference.tail {
    Some(tail) => !tail.order_by.is_empty()
    None => reference.branches[0].has_order_by
  }
  let ref_result = reference.execute()
  let canonical = canonical_result(ref_result, ordered)
  let mut result = ref_result
  let levels : Array[LevelReport] = []
  for i, plan in plans {
    let level = plan.level()
    let { skipped, cost, memo_groups, memo_exprs, } = estimates[i]
    let (comparison, stats) : (Comparison, @types.ExecStats) = if skipped {
      (Skipped, @types.ExecStats::new())
    } else if level == reference_level {
      (Reference, ref_result.stats)
    } else {
      let candidate = plan.execute()
      if level == result_level {
        result = candidate
      }
      let matched = @types.results_equiv(
        canonical,
        canonical_result(candidate, ordered),
        ordered=true,
      )
      (if matched { Matched } else { Mismatched }, candidate.stats)
    }
    let logical_plan = if i > 0 && plan.shares_logical_plan(plans[i - 1]) {
      levels[i - 1].logical_plan
    } else {
      plan.format_plans(Logical)
    }
    levels.push({
      level,
      comparison,
      stats,
      memo_groups,
      memo_exprs,
      cost,
      logical_plan,
      physical_plan: plan.physical_plan(),
    })
  }
  { reference_level, result_level, result, levels, }
}

///|
/// Inspect all levels, using O0 as reference unless guarded, and O7 for
/// the result preview. Only the reference and preview need to retain rows.
pub fn inspect(
  catalog : @types.Catalog,
  stats : @stats.StatsCatalog,
  sql_text : String,
) -> Inspection raise @types.SqlOptError {
  inspect_plans(prepare_all(catalog, stats, @sql.parse_select_sql(sql_text)))
}
