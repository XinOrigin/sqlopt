///|
/// Public `Database` facade for `sqlopt` (DDL, DML, `ANALYZE`, `EXPLAIN`, and multi-level CBO execution).

///|
#derive(@debug.Debug)
pub(all) struct Database {
  catalog : @types.Catalog
  stats : @stats.StatsCatalog
  mut default_level : @plan.OptLevel
}

///|
pub fn Database::new(level~ : @plan.OptLevel = O7_HolisticFusion) -> Database {
  {
    catalog: @types.Catalog::new(),
    stats: @stats.StatsCatalog::new(),
    default_level: level,
  }
}

///|
/// Create a pre-populated TPC-H-inspired analytical database at `scale`.
pub fn Database::tpch(
  scale~ : Int32 = 2,
  level~ : @plan.OptLevel = O7_HolisticFusion,
) -> Database raise @types.SqlOptError {
  let (catalog, stats) = @bench_suite.build_tpch_catalog(scale~)
  { catalog, stats, default_level: level, }
}

///|
pub fn Database::analyze_all(self : Database) -> Unit {
  self.stats.analyze_catalog(self.catalog)
}

///|
fn merge_exec_stats(dst : @types.ExecStats, src : @types.ExecStats) -> Unit {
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

///|
fn Database::execute_bound_query(
  self : Database,
  bound : @plan.BoundQuery,
  level : @plan.OptLevel,
) -> @types.QueryResult raise @types.SqlOptError {
  let opt = @optimizer.optimize_bound(bound, self.catalog, self.stats, level)
  @exec.execute_physical(opt.physical, opt.out_names, self.catalog)
}

///|
fn rec_expr_refs_table(expr : @sql.Expr, lname : String) -> Bool {
  match expr {
    Lit(_) | ColRef(..) => false
    Unary(op=_, e) => rec_expr_refs_table(e, lname)
    Binary(op=_, l, r) =>
      rec_expr_refs_table(l, lname) || rec_expr_refs_table(r, lname)
    Between(expr=e, low~, high~, ..) =>
      rec_expr_refs_table(e, lname) ||
      rec_expr_refs_table(low, lname) ||
      rec_expr_refs_table(high, lname)
    InList(expr=e, list~, ..) => {
      if rec_expr_refs_table(e, lname) {
        return true
      }
      for item in list {
        if rec_expr_refs_table(item, lname) {
          return true
        }
      }
      false
    }
    InSubquery(expr=e, query~, ..) =>
      rec_expr_refs_table(e, lname) || rec_select_refs_table(query, lname)
    Exists(query~, ..) => rec_select_refs_table(query, lname)
    Agg(arg~, ..) =>
      match arg {
        Some(a) => rec_expr_refs_table(a, lname)
        None => false
      }
    Window(arg~, partition_by~, order_by~, ..) => {
      match arg {
        Some(a) => if rec_expr_refs_table(a, lname) { return true }
        None => ()
      }
      for p in partition_by {
        if rec_expr_refs_table(p, lname) {
          return true
        }
      }
      for ob in order_by {
        if rec_expr_refs_table(ob.expr, lname) {
          return true
        }
      }
      false
    }
    CaseWhen(branches~, else_expr~) => {
      for b in branches {
        if rec_expr_refs_table(b.0, lname) || rec_expr_refs_table(b.1, lname) {
          return true
        }
      }
      match else_expr {
        Some(el) => rec_expr_refs_table(el, lname)
        None => false
      }
    }
    Coalesce(args) => {
      for a in args {
        if rec_expr_refs_table(a, lname) {
          return true
        }
      }
      false
    }
  }
}

///|
fn rec_table_ref_refs(tref : @sql.TableRef, lname : String) -> Bool {
  match tref {
    BaseTable(name~, ..) => name.to_lower() == lname
    SubqueryTable(query~, ..) => rec_select_refs_table(query, lname)
    JoinTable(left~, right~, on_cond~, ..) => {
      if rec_table_ref_refs(left, lname) || rec_table_ref_refs(right, lname) {
        return true
      }
      match on_cond {
        Some(e) => rec_expr_refs_table(e, lname)
        None => false
      }
    }
  }
}

///|
fn rec_select_refs_table(sel : @sql.SelectStmt, lname : String) -> Bool {
  for tref in sel.from {
    if rec_table_ref_refs(tref, lname) {
      return true
    }
  }
  for item in sel.projections {
    match item {
      ExprItem(expr~, ..) => if rec_expr_refs_table(expr, lname) { return true }
      _ => ()
    }
  }
  match sel.where_clause {
    Some(e) => if rec_expr_refs_table(e, lname) { return true }
    None => ()
  }
  for g in sel.group_by {
    if rec_expr_refs_table(g, lname) {
      return true
    }
  }
  match sel.having {
    Some(e) => if rec_expr_refs_table(e, lname) { return true }
    None => ()
  }
  for ob in sel.order_by {
    if rec_expr_refs_table(ob.expr, lname) {
      return true
    }
  }
  for cte in sel.ctes {
    if rec_select_refs_table(cte.query, lname) {
      return true
    }
  }
  for branch in sel.set_ops {
    if rec_select_refs_table(branch.select, lname) {
      return true
    }
  }
  false
}

///|
fn rec_row_hash(row : Array[@types.Value]) -> UInt32 {
  let mut h = 0x811c9dc5U
  for v in row {
    h = @types.hash_combine_u32(h, @types.value_hash(v))
  }
  h
}

///|
fn rec_row_equiv(a : Array[@types.Value], b : Array[@types.Value]) -> Bool {
  if a.length() != b.length() {
    return false
  }
  for i in 0..<a.length() {
    if !@types.exact_key_equiv(a[i], b[i]) {
      return false
    }
  }
  true
}

///|
fn rec_seen_insert(
  seen : Map[UInt32, Array[Array[@types.Value]]],
  row : Array[@types.Value],
) -> Bool {
  let h = rec_row_hash(row)
  match seen.get(h) {
    Some(bucket) => {
      for prev in bucket {
        if rec_row_equiv(prev, row) {
          return false
        }
      }
      bucket.push(row)
      true
    }
    None => {
      seen[h] = [row]
      true
    }
  }
}

///|
fn rec_infer_col_type(
  rows : Array[Array[@types.Value]],
  idx : Int32,
) -> (@types.DataType, Bool) {
  let mut dt : @types.DataType = @types.TNull
  let mut nullable = false
  let mut mixed = false
  for row in rows {
    match row[idx] {
      Null => nullable = true
      Bool(_) =>
        match dt {
          @types.TNull => dt = @types.TBool
          @types.TBool => ()
          _ => mixed = true
        }
      Int(_) =>
        match dt {
          @types.TNull => dt = @types.TInt
          @types.TInt | @types.TFloat => ()
          _ => mixed = true
        }
      Float(_) =>
        match dt {
          @types.TNull | @types.TInt => dt = @types.TFloat
          @types.TFloat => ()
          _ => mixed = true
        }
      Str(_) =>
        match dt {
          @types.TNull => dt = @types.TStr
          @types.TStr => ()
          _ => mixed = true
        }
    }
  }
  if mixed {
    (@types.TNull, true)
  } else {
    let is_null = match dt {
      @types.TNull => true
      _ => false
    }
    (dt, nullable || is_null)
  }
}

///|
fn rec_build_table(
  name : String,
  col_names : Array[String],
  rows : Array[Array[@types.Value]],
) -> @types.Table raise @types.SqlOptError {
  let cols : Array[@types.ColumnDef] = Array(capacity=col_names.length())
  for i in 0..<col_names.length() {
    let (dt, nullable) = rec_infer_col_type(rows, i)
    cols.push({ name: col_names[i].to_lower(), col_type: dt, nullable, })
  }
  let tbl = @types.Table::new(name, cols)
  for row in rows {
    tbl.insert_row(row)
  }
  tbl
}

///|
fn rec_merge_ctes(
  outer : Array[@sql.CteDef],
  inner : Array[@sql.CteDef],
) -> Array[@sql.CteDef] {
  let inner_names : Map[String, Bool] = Map([])
  for c in inner {
    inner_names[c.name.to_lower()] = true
  }
  let out : Array[@sql.CteDef] = []
  for c in outer {
    if !inner_names.contains(c.name.to_lower()) {
      out.push(c)
    }
  }
  for c in inner {
    out.push(c)
  }
  out
}

///|
fn has_recursive_cte(sel : @sql.SelectStmt) -> Bool {
  for cte in sel.ctes {
    if cte.recursive && cte.query.set_ops.length() > 0 {
      return true
    }
  }
  false
}

///|
fn Database::materialize_recursive_ctes(
  self : Database,
  sel : @sql.SelectStmt,
  level : @plan.OptLevel,
) -> (
  @sql.SelectStmt,
  Array[(String, @types.Table?)],
  Array[(String, @types.ViewDef?)],
  Array[(String, @stats.TableStats?)],
  @types.ExecStats,
) raise @types.SqlOptError {
  let remaining_ctes : Array[@sql.CteDef] = []
  let rec_ctes : Array[@sql.CteDef] = []
  for cte in sel.ctes {
    if cte.recursive && cte.query.set_ops.length() > 0 {
      rec_ctes.push(cte)
    } else {
      remaining_ctes.push(cte)
    }
  }
  let saved_tables : Array[(String, @types.Table?)] = []
  let saved_views : Array[(String, @types.ViewDef?)] = []
  let saved_stats : Array[(String, @stats.TableStats?)] = []
  errdefer self.restore_recursive_ctes(saved_tables, saved_views, saved_stats)
  let total_stats = @types.ExecStats::new()
  for cte in rec_ctes {
    let lname = cte.name.to_lower()
    let q = cte.query
    let n_branches = q.set_ops.length()
    let mut rec_start = -1
    for i in 0..<n_branches {
      if rec_start < 0 && rec_select_refs_table(q.set_ops[i].select, lname) {
        rec_start = i
      }
    }
    let orig_tbl = self.catalog.tables.get(lname)
    let orig_view = self.catalog.views.get(lname)
    let orig_stats = self.stats.tables.get(lname)
    saved_tables.push((lname, orig_tbl))
    saved_views.push((lname, orig_view))
    saved_stats.push((lname, orig_stats))
    self.catalog.views.remove(lname)
    self.catalog.tables.remove(lname)
    self.stats.tables.remove(lname)
    if rec_start < 0 {
      let first_only : @sql.SelectStmt = { ..q, set_ops: [], }
      if rec_select_refs_table(first_only, lname) {
        raise @types.BindError("Circular CTE reference: " + cte.name)
      }
      let full_res = self.execute_select_stmt(
        { ..q, ctes: rec_merge_ctes(remaining_ctes, q.ctes), },
        level,
      )
      merge_exec_stats(total_stats, full_res.stats)
      let col_names : Array[String] = if cte.columns.length() > 0 {
        if full_res.columns.length() != cte.columns.length() {
          raise @types.BindError(
            "table " +
            cte.name +
            " has " +
            full_res.columns.length().to_string() +
            " values for " +
            cte.columns.length().to_string() +
            " columns",
          )
        }
        cte.columns
      } else {
        full_res.columns
      }
      let tbl = rec_build_table(lname, col_names, full_res.rows)
      self.catalog.tables[lname] = tbl
      self.catalog.schema_epoch += 1UL
      self.stats.tables.remove(lname)
      continue
    }
    for i in rec_start..<n_branches {
      if !rec_select_refs_table(q.set_ops[i].select, lname) {
        raise @types.BindError(
          "Recursive CTE term must reference the recursive table: " + cte.name,
        )
      }
    }
    let is_distinct = match q.set_ops[rec_start].op {
      @sql.SetOpKind::Union => true
      @sql.SetOpKind::UnionAll => false
      _ =>
        raise @types.BindError(
          "Recursive CTE only supports UNION and UNION ALL: " + cte.name,
        )
    }
    let rec_next = rec_start + 1
    for i in rec_next..<n_branches {
      match q.set_ops[i].op {
        @sql.SetOpKind::UnionAll => ()
        _ =>
          raise @types.BindError(
            "Recursive CTE only supports UNION ALL between recursive terms: " +
            cte.name,
          )
      }
    }
    let base_ops : Array[@sql.SetOpBranch] = Array(capacity=rec_start)
    for i in 0..<rec_start {
      base_ops.push(q.set_ops[i])
    }
    let base_stmt : @sql.SelectStmt = {
      ..q,
      ctes: rec_merge_ctes(remaining_ctes, q.ctes),
      order_by: [],
      limit: None,
      offset: None,
      set_ops: base_ops,
    }
    if rec_select_refs_table(base_stmt, lname) {
      raise @types.BindError("Circular CTE reference: " + cte.name)
    }
    let base_res = self.execute_select_stmt(base_stmt, level)
    merge_exec_stats(total_stats, base_res.stats)
    let col_names : Array[String] = if cte.columns.length() > 0 {
      if base_res.columns.length() != cte.columns.length() {
        raise @types.BindError(
          "table " +
          cte.name +
          " has " +
          base_res.columns.length().to_string() +
          " values for " +
          cte.columns.length().to_string() +
          " columns",
        )
      }
      cte.columns
    } else {
      base_res.columns
    }
    let arity = col_names.length()
    let rec_branches : Array[@sql.SetOpBranch] = Array(
      capacity=n_branches - rec_start,
    )
    for i in rec_start..<n_branches {
      rec_branches.push(q.set_ops[i])
    }
    let lim : Int32? = match q.limit {
      Some(n) => if n < 0 { None } else { Some(n) }
      None => None
    }
    let off = match q.offset {
      Some(o) => if o < 0 { 0 } else { o }
      None => 0
    }
    let cap : Int64 = match lim {
      Some(n) => off.to_int64() + n.to_int64()
      None => -1L
    }
    let all_rows : Array[Array[@types.Value]] = []
    let working : Array[Array[@types.Value]] = []
    let seen : Map[UInt32, Array[Array[@types.Value]]] = Map([])
    for row in base_res.rows {
      if is_distinct {
        if rec_seen_insert(seen, row) {
          all_rows.push(row)
          working.push(row)
        }
      } else {
        all_rows.push(row)
        working.push(row)
      }
    }
    let mut iter = 0
    let mut capped = cap >= 0L && all_rows.length().to_int64() >= cap
    while working.length() > 0 && !capped {
      iter += 1
      if iter > 1000 {
        raise @types.ExecError(
          "Recursive CTE iteration limit exceeded: " + cte.name,
        )
      }
      let step_tbl = rec_build_table(lname, col_names, working)
      self.catalog.tables[lname] = step_tbl
      self.catalog.schema_epoch += 1UL
      self.stats.tables.remove(lname)
      let next_working : Array[Array[@types.Value]] = []
      for branch in rec_branches {
        let rec_branch = branch.select
        let rec_stmt : @sql.SelectStmt = {
          ..rec_branch,
          ctes: rec_merge_ctes(remaining_ctes, rec_branch.ctes),
          order_by: [],
          limit: None,
          offset: None,
          set_ops: [],
        }
        let step_res = self.execute_select_stmt(rec_stmt, level)
        merge_exec_stats(total_stats, step_res.stats)
        if step_res.columns.length() != arity {
          raise @types.BindError(
            "SELECTs to the left and right of " +
            branch.op.label() +
            " do not have the same number of result columns",
          )
        }
        for row in step_res.rows {
          if is_distinct {
            if rec_seen_insert(seen, row) {
              all_rows.push(row)
              next_working.push(row)
            }
          } else {
            all_rows.push(row)
            next_working.push(row)
          }
          if cap >= 0L && all_rows.length().to_int64() >= cap {
            capped = true
            break
          }
        }
        if capped {
          break
        }
      }
      if all_rows.length() > 100000 {
        raise @types.ExecError("Recursive CTE row limit exceeded: " + cte.name)
      }
      if capped {
        break
      }
      working.clear()
      for row in next_working {
        working.push(row)
      }
    }
    let total = all_rows.length()
    let start = if off > total { total } else { off }
    let end = match lim {
      Some(n) => {
        let e64 = start.to_int64() + n.to_int64()
        if e64 > total.to_int64() {
          total
        } else {
          e64.to_int()
        }
      }
      None => total
    }
    let final_rows : Array[Array[@types.Value]] = Array(capacity=end - start)
    for i in start..<end {
      final_rows.push(all_rows[i])
    }
    let final_tbl = rec_build_table(lname, col_names, final_rows)
    self.catalog.tables[lname] = final_tbl
    self.catalog.schema_epoch += 1UL
    self.stats.tables.remove(lname)
  }
  let main_sel : @sql.SelectStmt = { ..sel, ctes: remaining_ctes, }
  (main_sel, saved_tables, saved_views, saved_stats, total_stats)
}

///|
fn Database::restore_recursive_ctes(
  self : Database,
  saved_tables : Array[(String, @types.Table?)],
  saved_views : Array[(String, @types.ViewDef?)],
  saved_stats : Array[(String, @stats.TableStats?)],
) -> Unit {
  for i in 0..<saved_tables.length() {
    let idx = saved_tables.length() - 1 - i
    let (key, orig) = saved_tables[idx]
    match orig {
      Some(t) => self.catalog.tables[key] = t
      None => self.catalog.tables.remove(key)
    }
    let (_, orig_v) = saved_views[idx]
    match orig_v {
      Some(v) => self.catalog.views[key] = v
      None => ()
    }
    let (_, orig_s) = saved_stats[idx]
    match orig_s {
      Some(s) => self.stats.tables[key] = s
      None => self.stats.tables.remove(key)
    }
  }
  self.catalog.schema_epoch += 1UL
}

///|
fn Database::execute_select_with_recursive_ctes(
  self : Database,
  sel : @sql.SelectStmt,
  level : @plan.OptLevel,
) -> @types.QueryResult raise @types.SqlOptError {
  let (main_sel, saved_tables, saved_views, saved_stats, total_stats) = self.materialize_recursive_ctes(
    sel, level,
  )
  errdefer self.restore_recursive_ctes(saved_tables, saved_views, saved_stats)
  let final_res = self.execute_select_stmt(main_sel, level)
  self.restore_recursive_ctes(saved_tables, saved_views, saved_stats)
  merge_exec_stats(total_stats, final_res.stats)
  { columns: final_res.columns, rows: final_res.rows, stats: total_stats, }
}

///|
fn Database::execute_select_stmt(
  self : Database,
  sel : @sql.SelectStmt,
  level : @plan.OptLevel,
) -> @types.QueryResult raise @types.SqlOptError {
  if has_recursive_cte(sel) {
    return self.execute_select_with_recursive_ctes(sel, level)
  }
  if sel.set_ops.length() == 0 {
    let bound = @plan.bind_select(self.catalog, sel)
    return self.execute_bound_query(bound, level)
  }
  let bound = @plan.bind_set_op_query(self.catalog, sel)
  let stats = @types.ExecStats::new()
  let branches : Array[Array[Array[@types.Value]]] = []
  let ops : Array[@sql.SetOpKind] = []
  let first_res = self.execute_bound_query(bound.first, level)
  merge_exec_stats(stats, first_res.stats)
  branches.push(first_res.rows)
  for pair in bound.ops {
    let (op, branch) = pair
    let res = self.execute_bound_query(branch, level)
    merge_exec_stats(stats, res.stats)
    branches.push(res.rows)
    ops.push(op)
  }
  let mut rows = @exec.execute_set_op_chain(branches, ops, stats)
  rows = @exec.sort_limit_set_op_rows(
    rows,
    bound.order_by,
    bound.limit,
    bound.offset,
    stats,
  )
  stats.output_rows = rows.length()
  { columns: bound.out_names, rows, stats, }
}

///|
fn Database::explain_select_with_stats(
  self : Database,
  sel : @sql.SelectStmt,
  level : @plan.OptLevel,
  analyze : Bool,
) -> (String, @types.ExecStats) raise @types.SqlOptError {
  if has_recursive_cte(sel) {
    let (main_sel, saved_tables, saved_views, saved_stats, mat_stats) = self.materialize_recursive_ctes(
      sel, level,
    )
    errdefer self.restore_recursive_ctes(saved_tables, saved_views, saved_stats)
    let (text, res_stats) = self.explain_select_with_stats(
      main_sel, level, analyze,
    )
    self.restore_recursive_ctes(saved_tables, saved_views, saved_stats)
    merge_exec_stats(res_stats, mat_stats)
    return (text, res_stats)
  }
  let sb = StringBuilder()
  let mut res_stats = @types.ExecStats::new()
  if sel.set_ops.length() == 0 {
    let bound = @plan.bind_select(self.catalog, sel)
    let opt = @optimizer.optimize_bound(bound, self.catalog, self.stats, level)
    sb.write_string("Optimization Level: " + level.name() + "\n")
    if opt.memo_groups > 0 {
      sb.write_string(
        "Cascades Memo: " +
        opt.memo_groups.to_string() +
        " groups, " +
        opt.memo_exprs.to_string() +
        " expressions\n",
      )
    }
    sb.write_string("--- Logical Plan ---\n")
    sb.write_string(@plan.format_logical_plan(opt.logical, opt.col_names))
    sb.write_string("--- Physical Plan ---\n")
    sb.write_string(@plan.format_physical_plan(opt.physical))
    if analyze {
      let res = @exec.execute_physical(
        opt.physical,
        opt.out_names,
        self.catalog,
      )
      res_stats = res.stats
      sb.write_string("--- Execution Stats ---\n")
      sb.write_string(
        "output_rows=" +
        res.stats.output_rows.to_string() +
        ", rows_scanned=" +
        res.stats.rows_scanned.to_string() +
        ", join_cmps=" +
        res.stats.join_comparisons.to_string() +
        ", hash_probes=" +
        res.stats.hash_probes.to_string() +
        ", subq_evals=" +
        res.stats.subquery_evals.to_string() +
        ", total_work=" +
        res.stats.total_work().to_string() +
        ", logical_work=" +
        res.stats.logical_work().to_string() +
        "\n",
      )
    }
    return (sb.to_string(), res_stats)
  }
  let bound = @plan.bind_set_op_query(self.catalog, sel)
  sb.write_string("Optimization Level: " + level.name() + "\n")
  sb.write_string("--- Set Operation Plan ---\n")
  let first_opt = @optimizer.optimize_bound(
    bound.first,
    self.catalog,
    self.stats,
    level,
  )
  sb.write_string("Branch 0:\n")
  sb.write_string(
    @plan.format_logical_plan(first_opt.logical, first_opt.col_names),
  )
  sb.write_string(@plan.format_physical_plan(first_opt.physical))
  for i in 0..<bound.ops.length() {
    let (op, branch) = bound.ops[i]
    let opt = @optimizer.optimize_bound(branch, self.catalog, self.stats, level)
    sb.write_string("--- " + op.label() + " ---\n")
    sb.write_string("Branch " + (i + 1).to_string() + ":\n")
    sb.write_string(@plan.format_logical_plan(opt.logical, opt.col_names))
    sb.write_string(@plan.format_physical_plan(opt.physical))
  }
  let limit_str = match bound.limit {
    Some(n) => n.to_string()
    None => "ALL"
  }
  sb.write_string(
    "--- Compound Tail ---\n" +
    "order_by=" +
    bound.order_by.length().to_string() +
    ", limit=" +
    limit_str +
    ", offset=" +
    bound.offset.to_string() +
    "\n",
  )
  if analyze {
    let res = self.execute_select_stmt(sel, level)
    res_stats = res.stats
    sb.write_string("--- Execution Stats ---\n")
    sb.write_string(
      "output_rows=" +
      res.stats.output_rows.to_string() +
      ", rows_scanned=" +
      res.stats.rows_scanned.to_string() +
      ", join_cmps=" +
      res.stats.join_comparisons.to_string() +
      ", hash_probes=" +
      res.stats.hash_probes.to_string() +
      ", subq_evals=" +
      res.stats.subquery_evals.to_string() +
      ", total_work=" +
      res.stats.total_work().to_string() +
      ", logical_work=" +
      res.stats.logical_work().to_string() +
      "\n",
    )
  }
  (sb.to_string(), res_stats)
}

///|
fn Database::explain_select(
  self : Database,
  sel : @sql.SelectStmt,
  level : @plan.OptLevel,
  analyze : Bool,
) -> String raise @types.SqlOptError {
  let (text, _) = self.explain_select_with_stats(sel, level, analyze)
  text
}

///|
/// Execute a `SELECT` query at a specific `OptLevel`.
pub fn Database::query_with_level(
  self : Database,
  sql_text : String,
  level : @plan.OptLevel,
) -> @types.QueryResult raise @types.SqlOptError {
  let sel = @sql.parse_select_sql(sql_text)
  self.execute_select_stmt(sel, level)
}

///|
/// Execute a `SELECT` query using `self.default_level`.
pub fn Database::query(
  self : Database,
  sql_text : String,
) -> @types.QueryResult raise @types.SqlOptError {
  self.query_with_level(sql_text, self.default_level)
}

///|
/// Generate a human-readable `EXPLAIN` (or `EXPLAIN ANALYZE`) report for `sql_text`.
pub fn Database::explain(
  self : Database,
  sql_text : String,
  level~ : @plan.OptLevel = self.default_level,
  analyze~ : Bool = false,
) -> String raise @types.SqlOptError {
  let sel = @sql.parse_select_sql(sql_text)
  self.explain_select(sel, level, analyze)
}

///|
fn Database::resolve_insert_target(
  self : Database,
  table : String,
) -> @types.Table raise @types.SqlOptError {
  match self.catalog.get_table(table) {
    Some(t) => t
    None =>
      match self.catalog.get_view(table) {
        Some(_) =>
          raise @types.BindError(
            "cannot modify " + table + " because it is a view",
          )
        None => raise @types.BindError("Unknown table in INSERT: " + table)
      }
  }
}

///|
fn resolve_insert_columns(
  tbl : @types.Table,
  columns : Array[String],
) -> Array[Int32] raise @types.SqlOptError {
  let indices : Array[Int32] = Array(capacity=columns.length())
  let seen : Map[String, Bool] = Map([])
  for cname in columns {
    match tbl.find_column(cname) {
      None =>
        raise @types.BindError(
          "table " + tbl.name + " has no column named " + cname,
        )
      Some(idx) => {
        let key = cname.to_lower()
        if seen.contains(key) {
          raise @types.BindError("duplicate column name in INSERT: " + cname)
        }
        seen[key] = true
        indices.push(idx)
      }
    }
  }
  indices
}

///|
fn build_insert_row(
  tbl : @types.Table,
  col_indices : Array[Int32],
  vals : Array[@types.Value],
) -> Array[@types.Value] {
  let full : Array[@types.Value] = Array::make(
    tbl.columns.length(),
    @types.Value::Null,
  )
  for i in 0..<col_indices.length() {
    full[col_indices[i]] = vals[i]
  }
  full
}

///|
fn Database::invalidate_table_stats(
  self : Database,
  table_name : String,
) -> Unit {
  self.stats.tables.remove(table_name.to_lower())
}

///|
/// Execute a semicolon-separated SQL script (`CREATE TABLE`, `CREATE VIEW`, `INSERT INTO`,
/// `ANALYZE`,
/// `EXPLAIN`, `SELECT`), returning the result of the final statement (if any).
pub fn Database::exec_script(
  self : Database,
  script : String,
) -> @types.QueryResult? raise @types.SqlOptError {
  let stmts = @sql.parse_script(script)
  let mut last : @types.QueryResult? = None
  let empty_env : Map[@plan.ColId, @types.Value] = Map([])
  let dummy_stats = @types.ExecStats::new()
  for stmt in stmts {
    match stmt {
      CreateTable(name~, columns~) => {
        let _ = self.catalog.create_table(name, columns)
      }
      CreateView(name~, columns~, query=_, query_sql~) => {
        let _ = self.catalog.create_view(name, columns, query_sql)
      }
      InsertValues(table~, columns~, rows~) => {
        let tbl = self.resolve_insert_target(table)
        let empty_scope_cols : Array[@plan.ColMeta] = []
        let dummy_sub = fn(
          _p : @plan.LogicalPlan,
        ) -> @plan.PhysicalPlan raise @types.SqlOptError {
          raise @types.BindError("Subqueries not allowed in INSERT VALUES")
        }
        let evaluated : Array[Array[@types.Value]] = Array(
          capacity=rows.length(),
        )
        for expr_row in rows {
          let vals : Array[@types.Value] = Array(capacity=expr_row.length())
          for e in expr_row {
            match e {
              Lit(v) => vals.push(v)
              _ => {
                let sel_wrap : @sql.SelectStmt = {
                  ctes: [],
                  distinct: false,
                  projections: [ExprItem(expr=e, item_alias=None)],
                  from: [],
                  where_clause: None,
                  group_by: [],
                  having: None,
                  order_by: [],
                  limit: None,
                  offset: None,
                  set_ops: [],
                }
                let bound = @plan.bind_select(self.catalog, sel_wrap)
                match bound.logical {
                  LProject(exprs~, ..) => {
                    let pe = @plan.compile_pexpr(
                      exprs[0].1,
                      empty_scope_cols,
                      dummy_sub,
                    )
                    vals.push(
                      @exec.eval_pexpr(
                        pe,
                        [],
                        empty_env,
                        self.catalog,
                        dummy_stats,
                      ),
                    )
                  }
                  _ =>
                    raise @types.ExecError("Unexpected plan in INSERT VALUES")
                }
              }
            }
          }
          evaluated.push(vals)
        }
        let normalized : Array[Array[@types.Value]] = Array(
          capacity=evaluated.length(),
        )
        if columns.length() == 0 {
          for vals in evaluated {
            normalized.push(tbl.normalize_row(vals))
          }
        } else {
          for vals in evaluated {
            if vals.length() != columns.length() {
              raise @types.BindError(
                vals.length().to_string() +
                " values for " +
                columns.length().to_string() +
                " columns",
              )
            }
          }
          let col_indices = resolve_insert_columns(tbl, columns)
          for vals in evaluated {
            let full = build_insert_row(tbl, col_indices, vals)
            normalized.push(tbl.normalize_row(full))
          }
        }
        tbl.insert_normalized_rows(normalized)
        if normalized.length() > 0 {
          self.invalidate_table_stats(tbl.name)
        }
      }
      InsertSelect(table~, columns~, query~) => {
        let tbl = self.resolve_insert_target(table)
        let res = self.execute_select_stmt(query, self.default_level)
        let normalized : Array[Array[@types.Value]] = Array(
          capacity=res.rows.length(),
        )
        if columns.length() == 0 {
          if res.columns.length() != tbl.columns.length() {
            raise @types.BindError(
              "table " +
              tbl.name +
              " has " +
              tbl.columns.length().to_string() +
              " columns but " +
              res.columns.length().to_string() +
              " values were supplied",
            )
          }
          for row in res.rows {
            normalized.push(tbl.normalize_row(row))
          }
        } else {
          if res.columns.length() != columns.length() {
            raise @types.BindError(
              res.columns.length().to_string() +
              " values for " +
              columns.length().to_string() +
              " columns",
            )
          }
          let col_indices = resolve_insert_columns(tbl, columns)
          for row in res.rows {
            let full = build_insert_row(tbl, col_indices, row)
            normalized.push(tbl.normalize_row(full))
          }
        }
        tbl.insert_normalized_rows(normalized)
        if normalized.length() > 0 {
          self.invalidate_table_stats(tbl.name)
        }
      }
      Analyze(table=Some(tname)) =>
        match self.catalog.get_table(tname) {
          Some(t) => self.stats.analyze_table(t)
          None =>
            match self.catalog.get_view(tname) {
              Some(_) => ()
              None =>
                raise @types.BindError("Unknown table in ANALYZE: " + tname)
            }
        }
      Analyze(table=None) => self.analyze_all()
      Explain(analyze~, sel) =>
        if sel.set_ops.length() == 0 && !has_recursive_cte(sel) {
          let bound = @plan.bind_select(self.catalog, sel)
          let opt = @optimizer.optimize_bound(
            bound,
            self.catalog,
            self.stats,
            self.default_level,
          )
          let mut text = @plan.format_physical_plan(opt.physical)
          let res_stats = if analyze {
            let res = @exec.execute_physical(
              opt.physical,
              opt.out_names,
              self.catalog,
            )
            text = text +
              "--- Execution Stats ---\n" +
              "output_rows=" +
              res.stats.output_rows.to_string() +
              ", rows_scanned=" +
              res.stats.rows_scanned.to_string() +
              ", join_cmps=" +
              res.stats.join_comparisons.to_string() +
              ", hash_probes=" +
              res.stats.hash_probes.to_string() +
              ", subq_evals=" +
              res.stats.subquery_evals.to_string() +
              ", total_work=" +
              res.stats.total_work().to_string() +
              ", logical_work=" +
              res.stats.logical_work().to_string() +
              "\n"
            res.stats
          } else {
            @types.ExecStats::new()
          }
          last = Some({
            columns: ["plan"],
            rows: [[Str(text)]],
            stats: res_stats,
          })
        } else {
          let (text, res_stats) = self.explain_select_with_stats(
            sel,
            self.default_level,
            analyze,
          )
          last = Some({
            columns: ["plan"],
            rows: [[Str(text)]],
            stats: res_stats,
          })
        }
      Select(sel) =>
        last = Some(self.execute_select_stmt(sel, self.default_level))
    }
  }
  last
}
