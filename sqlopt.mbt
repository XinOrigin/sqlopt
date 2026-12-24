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
fn Database::execute_select_stmt(
  self : Database,
  sel : @sql.SelectStmt,
  level : @plan.OptLevel,
) -> @types.QueryResult raise @types.SqlOptError {
  if sel.set_ops.length() == 0 {
    let bound = @plan.bind_select(self.catalog, sel)
    return self.execute_bound_query(bound, level)
  }
  let bound = @plan.bind_set_op_query(self.catalog, sel)
  let stats = @types.ExecStats::new()
  let first_res = self.execute_bound_query(bound.first, level)
  merge_exec_stats(stats, first_res.stats)
  let mut rows = first_res.rows
  for pair in bound.ops {
    let (op, branch) = pair
    let res = self.execute_bound_query(branch, level)
    merge_exec_stats(stats, res.stats)
    rows = @exec.combine_set_op_rows(rows, res.rows, op, stats)
  }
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
fn Database::explain_select(
  self : Database,
  sel : @sql.SelectStmt,
  level : @plan.OptLevel,
  analyze : Bool,
) -> String raise @types.SqlOptError {
  let sb = StringBuilder()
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
    return sb.to_string()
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
  sb.to_string()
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
/// Execute a semicolon-separated SQL script (`CREATE TABLE`, `CREATE VIEW`, `INSERT INTO`,
/// `ANALYZE`, `EXPLAIN`, `SELECT`), returning the result of the final statement (if any).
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
      InsertValues(table~, rows~) => {
        let tbl = match self.catalog.get_table(table) {
          Some(t) => t
          None =>
            match self.catalog.get_view(table) {
              Some(_) =>
                raise @types.BindError(
                  "cannot modify " + table + " because it is a view",
                )
              None =>
                raise @types.BindError("Unknown table in INSERT: " + table)
            }
        }
        let empty_scope_cols : Array[@plan.ColMeta] = []
        let dummy_sub = fn(
          _p : @plan.LogicalPlan,
        ) -> @plan.PhysicalPlan raise @types.SqlOptError {
          raise @types.BindError("Subqueries not allowed in INSERT VALUES")
        }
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
          tbl.insert_row(vals)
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
        if sel.set_ops.length() == 0 {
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
          let text = self.explain_select(sel, self.default_level, analyze)
          let res_stats = if analyze {
            self.execute_select_stmt(sel, self.default_level).stats
          } else {
            @types.ExecStats::new()
          }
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
