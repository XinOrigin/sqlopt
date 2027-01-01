///|
/// Top-level compounds bind branches independently. Nested sets stay in
/// their enclosing logical plan and use its normal lowering rules.
priv struct CompoundTail {
  ops : Array[@sql.SetOpKind]
  order_by : Array[@plan.SetOpOrderItem]
  limit : Int32?
  offset : Int32
}

///|
/// Valid only during the current statement, while its catalog is unchanged.
/// Execution and reporting have no SQL text, binder or optimizer to re-enter.
struct Prepared {
  catalog : @types.Catalog
  branches : Array[@optimizer.OptimizedQuery]
  tail : CompoundTail?
}

///|
fn bind(
  catalog : @types.Catalog,
  stmt : @sql.SelectStmt,
) -> (Array[@plan.BoundQuery], CompoundTail?) raise @types.SqlOptError {
  if stmt.set_ops.is_empty() {
    return ([@plan.bind_select(catalog, stmt)], None)
  }
  let bound = @plan.bind_set_op_query(catalog, stmt)
  let branches = [bound.first]
  let ops = []
  for pair in bound.ops {
    ops.push(pair.0)
    branches.push(pair.1)
  }
  (
    branches,
    Some({
      ops,
      order_by: bound.order_by,
      limit: bound.limit,
      offset: bound.offset,
    }),
  )
}

///|
pub fn prepare(
  catalog : @types.Catalog,
  stats : @stats.StatsCatalog,
  stmt : @sql.SelectStmt,
  level : @plan.OptLevel,
) -> Prepared raise @types.SqlOptError {
  let (bound, tail) = bind(catalog, stmt)
  let branches = bound.map(b => {
    @optimizer.optimize_bound(b, catalog, stats, level)
  })
  { catalog, branches, tail, }
}

///|
fn execute_branch(
  catalog : @types.Catalog,
  branch : @optimizer.OptimizedQuery,
) -> @types.QueryResult raise @types.SqlOptError {
  @exec.execute_physical(branch.physical, branch.out_names, catalog)
}

///|
pub fn Prepared::execute(
  self : Prepared,
) -> @types.QueryResult raise @types.SqlOptError {
  guard self.tail is Some(tail) else {
    return execute_branch(self.catalog, self.branches[0])
  }
  let stats = @types.ExecStats::new()
  let inputs = []
  for branch in self.branches {
    let result = execute_branch(self.catalog, branch)
    merge_exec_stats(stats, result.stats)
    inputs.push(result.rows)
  }
  let combined = @exec.execute_set_op_chain(inputs, tail.ops, stats)
  let rows = @exec.sort_limit_set_op_rows(
    combined,
    tail.order_by,
    tail.limit,
    tail.offset,
    stats,
  )
  stats.output_rows = rows.length()
  { columns: self.branches[0].out_names, rows, stats, }
}

///|
pub fn merge_exec_stats(dst : @types.ExecStats, src : @types.ExecStats) -> Unit {
  dst.rows_scanned += src.rows_scanned
  dst.tuples_evaluated += src.tuples_evaluated
  dst.predicate_evals += src.predicate_evals
  dst.join_comparisons += src.join_comparisons
  dst.hash_builds += src.hash_builds
  dst.hash_probes += src.hash_probes
  dst.sort_comparisons += src.sort_comparisons
  dst.subquery_evals += src.subquery_evals
  dst.output_rows += src.output_rows
  dst.logical_rows_scanned += src.logical_rows_scanned
  dst.logical_join_cmps += src.logical_join_cmps
  dst.logical_hash_builds += src.logical_hash_builds
  dst.logical_hash_probes += src.logical_hash_probes
  dst.logical_sort_cmps += src.logical_sort_cmps
}
