///|
/// All tiers lower the same window shape. Only expression compilation varies.
fn compile_window_specs(
  specs : Array[@plan.WindowSpec],
  compile : (@plan.BExpr) -> @plan.PExpr raise @types.SqlOptError,
) -> Array[@plan.PWindowSpec] raise @types.SqlOptError {
  let result : Array[@plan.PWindowSpec] = Array(capacity=specs.length())
  for spec in specs {
    let arg = match spec.arg {
      Some(a) => Some(compile(a))
      None => None
    }
    let partition_by : Array[@plan.PExpr] = []
    for p in spec.partition_by {
      partition_by.push(compile(p))
    }
    let order_by : Array[@plan.PSortItem] = []
    for item in spec.order_by {
      order_by.push({ expr: compile(item.expr), asc: item.asc, })
    }
    result.push({
      func: spec.func,
      arg,
      partition_by,
      order_by,
      frame: spec.frame,
    })
  }
  result
}

///|
/// PWindow copies its child's slots verbatim, then appends one result per spec.
/// A pruned or reordered join can supply a different prefix than the binder did.
fn window_output_schema(
  child : Array[@plan.ColMeta],
  out_cols : Array[@plan.ColMeta],
  spec_count : Int32,
) -> Array[@plan.ColMeta] {
  let start = out_cols.length() - spec_count
  let mut same = child.length() == start
  if same {
    for i, col in child {
      if col != out_cols[i] {
        same = false
        break
      }
    }
  }
  if same {
    return out_cols
  }
  let result = child.copy()
  for i in start..<out_cols.length() {
    result.push(out_cols[i])
  }
  result
}
