///|
priv enum PlanView {
  Logical
  Physical
  Both
}

///|
fn Prepared::format_plans(self : Prepared, view : PlanView) -> String {
  let sb = StringBuilder()
  if self.tail is Some(_) {
    sb.write_string("--- Set Operation Plan ---\n")
  }
  for i, branch in self.branches {
    if self.tail is Some(tail) {
      if i > 0 {
        sb.write_string("--- " + tail.ops[i - 1].label() + " ---\n")
      }
      sb.write_string("Branch " + i.to_string() + ":\n")
    }
    if view is (Logical | Both) {
      sb.write_string(
        @plan.format_logical_plan(branch.logical, branch.col_names),
      )
    }
    if view is (Physical | Both) {
      sb.write_string(@plan.format_physical_plan(branch.physical))
    }
  }
  if self.tail is Some(tail) {
    let limit = match tail.limit {
      Some(n) => n.to_string()
      None => "ALL"
    }
    sb.write_string(
      "--- Compound Tail ---\norder_by=" +
      tail.order_by.length().to_string() +
      ", limit=" +
      limit +
      ", offset=" +
      tail.offset.to_string() +
      "\n",
    )
  }
  sb.to_string()
}

///|
pub fn Prepared::physical_plan(self : Prepared) -> String {
  self.format_plans(Physical)
}

///|
pub fn Prepared::explain(self : Prepared) -> String {
  let first = self.branches[0]
  let sb = StringBuilder()
  sb.write_string("Optimization Level: " + first.level.name() + "\n")
  if self.tail is Some(_) {
    sb.write_string(self.format_plans(Both))
  } else {
    if first.memo_groups > 0 {
      sb.write_string(
        "Cascades Memo: " +
        first.memo_groups.to_string() +
        " groups, " +
        first.memo_exprs.to_string() +
        " expressions\n",
      )
    }
    sb.write_string("--- Logical Plan ---\n")
    sb.write_string(self.format_plans(Logical))
    sb.write_string("--- Physical Plan ---\n")
    sb.write_string(self.physical_plan())
  }
  sb.to_string()
}

///|
pub fn Prepared::explain_with_stats(
  self : Prepared,
  analyze : Bool,
  physical_only~ : Bool = false,
) -> (String, @types.ExecStats) raise @types.SqlOptError {
  let text = if physical_only && self.tail is None {
    self.physical_plan()
  } else {
    self.explain()
  }
  if !analyze {
    return (text, @types.ExecStats::new())
  }
  let stats = self.execute().stats
  let report = text +
    "--- Execution Stats ---\n" +
    "output_rows=" +
    stats.output_rows.to_string() +
    ", rows_scanned=" +
    stats.rows_scanned.to_string() +
    ", join_cmps=" +
    stats.join_comparisons.to_string() +
    ", hash_probes=" +
    stats.hash_probes.to_string() +
    ", subq_evals=" +
    stats.subquery_evals.to_string() +
    ", total_work=" +
    stats.total_work().to_string() +
    ", logical_work=" +
    stats.logical_work().to_string() +
    "\n"
  (report, stats)
}
