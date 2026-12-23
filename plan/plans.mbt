///|
/// Logical Relational Algebra, Physical Execution Plan, Optimization Levels, and EXPLAIN.

///|
/// Multi-round optimization levels (`O0` Reference Oracle through `O7` Holistic Push Pipeline).
#derive(@debug.Debug, Eq, Compare, Hash)
pub(all) enum OptLevel {
  O0_Baseline
  O1_Rewrite
  O2_Physical
  O3_DPhypCBO
  O4_Cascades
  O5_Vectorized
  O6_LateMat
  O7_HolisticFusion
}

///|
pub fn OptLevel::name(self : OptLevel) -> String {
  match self {
    O0_Baseline => "O0_Baseline"
    O1_Rewrite => "O1_Rewrite"
    O2_Physical => "O2_Physical"
    O3_DPhypCBO => "O3_DPhypCBO"
    O4_Cascades => "O4_Cascades"
    O5_Vectorized => "O5_Vectorized"
    O6_LateMat => "O6_LateMat"
    O7_HolisticFusion => "O7_HolisticFusion"
  }
}

///|
/// Cost & cardinality estimate attached to physical plan operators.
#derive(@debug.Debug)
pub(all) struct PlanCost {
  est_rows : Double
  total_cost : Double
}

///|
pub fn PlanCost::zero() -> PlanCost {
  { est_rows: 1.0, total_cost: 0.0, }
}

///|
/// Logical Relational Algebra plan tree.
#derive(@debug.Debug)
pub(all) enum LogicalPlan {
  LSingleRow(out_cols~ : Array[ColMeta])
  LScan(
    rel_id~ : Int32,
    table_name~ : String,
    table_alias~ : String,
    pushed_preds~ : Array[BExpr],
    out_cols~ : Array[ColMeta],
  )
  LFilter(input~ : LogicalPlan, pred~ : BExpr, out_cols~ : Array[ColMeta])
  LProject(
    input~ : LogicalPlan,
    exprs~ : Array[(ColId, BExpr)],
    out_cols~ : Array[ColMeta],
  )
  LJoin(
    left~ : LogicalPlan,
    right~ : LogicalPlan,
    kind~ : @sql.JoinKind,
    cond~ : BExpr?,
    out_cols~ : Array[ColMeta],
  )
  LAggregate(
    input~ : LogicalPlan,
    group_keys~ : Array[(ColId, BExpr)],
    aggs~ : Array[AggSpec],
    out_cols~ : Array[ColMeta],
  )
  LSort(
    input~ : LogicalPlan,
    items~ : Array[BoundSortItem],
    out_cols~ : Array[ColMeta],
  )
  LDistinct(input~ : LogicalPlan, out_cols~ : Array[ColMeta])
  LLimit(
    input~ : LogicalPlan,
    limit~ : Int32?,
    offset~ : Int32,
    out_cols~ : Array[ColMeta],
  )
}

///|
pub fn LogicalPlan::schema(self : LogicalPlan) -> Array[ColMeta] {
  match self {
    LSingleRow(out_cols~)
    | LScan(out_cols~, ..)
    | LFilter(out_cols~, ..)
    | LProject(out_cols~, ..)
    | LJoin(out_cols~, ..)
    | LAggregate(out_cols~, ..)
    | LSort(out_cols~, ..)
    | LDistinct(out_cols~, ..)
    | LLimit(out_cols~, ..) => out_cols
  }
}

///|
/// Compute the union of `RelSet` base relations contained inside a `LogicalPlan`.
pub fn LogicalPlan::rel_set(self : LogicalPlan) -> RelSet {
  match self {
    LSingleRow(..) => RelSet::empty()
    LScan(rel_id~, ..) => RelSet::singleton(rel_id)
    LFilter(input~, ..)
    | LProject(input~, ..)
    | LAggregate(input~, ..)
    | LSort(input~, ..)
    | LDistinct(input~, ..)
    | LLimit(input~, ..) => input.rel_set()
    LJoin(left~, right~, ..) => left.rel_set().union(right.rel_set())
  }
}

///|

///|
/// Verified clustered-column binary-search range metadata (`O4_Cascades`+).
/// Present ONLY when `ANALYZE` verified `is_sorted_asc && null_count == 0 && ts.row_count == tbl.row_count()`.
#derive(@debug.Debug)
pub(all) struct ClusteredScanRange {
  base_col : Int32
  lo : (@types.Value, Bool)?
  hi : (@types.Value, Bool)?
}

///|
/// Physical Execution Plan with pre-linked positional tuple slots.
#derive(@debug.Debug)
pub(all) enum PhysicalPlan {
  PSingleRow(cost~ : PlanCost)
  PSeqScan(
    table_name~ : String,
    table_alias~ : String,
    col_indices~ : Array[Int32],
    pushed_preds~ : Array[PExpr],
    scan_range~ : ClusteredScanRange?,
    use_columnar~ : Bool,
    cost~ : PlanCost,
  )
  PFilter(input~ : PhysicalPlan, pred~ : PExpr, cost~ : PlanCost)
  PProject(input~ : PhysicalPlan, exprs~ : Array[PExpr], cost~ : PlanCost)
  PNestedLoopJoin(
    left~ : PhysicalPlan,
    right~ : PhysicalPlan,
    kind~ : @sql.JoinKind,
    left_arity~ : Int32,
    right_arity~ : Int32,
    cond~ : PExpr?,
    cost~ : PlanCost,
  )
  PHashJoin(
    left~ : PhysicalPlan,
    right~ : PhysicalPlan,
    kind~ : @sql.JoinKind,
    build_left~ : Bool,
    runtime_filter~ : Bool,
    left_keys~ : Array[PExpr],
    right_keys~ : Array[PExpr],
    left_arity~ : Int32,
    right_arity~ : Int32,
    residual~ : PExpr?,
    cost~ : PlanCost,
  )
  PMergeJoin(
    left~ : PhysicalPlan,
    right~ : PhysicalPlan,
    kind~ : @sql.JoinKind,
    left_keys~ : Array[Int32],
    right_keys~ : Array[Int32],
    key_asc~ : Array[Bool],
    left_arity~ : Int32,
    right_arity~ : Int32,
    residual~ : PExpr?,
    cost~ : PlanCost,
  )
  PHashAggregate(
    input~ : PhysicalPlan,
    group_exprs~ : Array[PExpr],
    aggs~ : Array[PAggSpec],
    cost~ : PlanCost,
  )
  PStreamAggregate(
    input~ : PhysicalPlan,
    group_slots~ : Array[Int32],
    aggs~ : Array[PAggSpec],
    max_groups~ : Int32?,
    cost~ : PlanCost,
  )
  PSort(input~ : PhysicalPlan, items~ : Array[PSortItem], cost~ : PlanCost)
  PDistinct(input~ : PhysicalPlan, arity~ : Int32, cost~ : PlanCost)
  PLimit(
    input~ : PhysicalPlan,
    limit~ : Int32?,
    offset~ : Int32,
    cost~ : PlanCost,
  )
  PVectorTier(
    tier~ : Int32,
    input~ : PhysicalPlan,
    cost~ : PlanCost,
    prog~ : HolisticProgram?,
  )
}

///|
pub fn PhysicalPlan::cost(self : PhysicalPlan) -> PlanCost {
  match self {
    PSingleRow(cost~)
    | PSeqScan(cost~, ..)
    | PFilter(cost~, ..)
    | PProject(cost~, ..)
    | PNestedLoopJoin(cost~, ..)
    | PHashJoin(cost~, ..)
    | PMergeJoin(cost~, ..)
    | PHashAggregate(cost~, ..)
    | PStreamAggregate(cost~, ..)
    | PSort(cost~, ..)
    | PDistinct(cost~, ..)
    | PLimit(cost~, ..)
    | PVectorTier(cost~, ..) => cost
  }
}

///|
/// Bound top-level query bundle produced by `bind_select`.
#derive(@debug.Debug)
pub(all) struct BoundQuery {
  logical : LogicalPlan
  out_names : Array[String]
  has_order_by : Bool
  col_names : Map[ColId, String]
  col_to_rel : Map[ColId, Int32]
  next_col_id : Int32
  next_rel_id : Int32
}

///|
fn find_schema_slot_linear(schema : Array[ColMeta], cid : ColId) -> Int32? {
  for i in 0..<schema.length() {
    if schema[i].col_id == cid {
      return Some(i)
    }
  }
  None
}

///|
fn compile_pexpr_linear(
  expr : BExpr,
  schema : Array[ColMeta],
  subplan_compiler : (LogicalPlan) -> PhysicalPlan raise @types.SqlOptError,
) -> PExpr raise @types.SqlOptError {
  match expr {
    Lit(v) => PLit(v)
    Col(cid) =>
      match find_schema_slot_linear(schema, cid) {
        Some(idx) => PSlot(idx)
        None =>
          raise @types.PlanError(
            "Unresolved ColId #" + cid.id.to_string() + " during slot lowering",
          )
      }
    OuterCol(cid) => POuter(cid)
    Unary(op~, e) =>
      PUnary(op~, compile_pexpr_linear(e, schema, subplan_compiler))
    Binary(op~, l, r) =>
      PBinary(
        op~,
        compile_pexpr_linear(l, schema, subplan_compiler),
        compile_pexpr_linear(r, schema, subplan_compiler),
      )
    InList(expr=e, negated~, list~) => {
      let plist : Array[PExpr] = []
      for item in list {
        plist.push(compile_pexpr_linear(item, schema, subplan_compiler))
      }
      PInList(
        expr=compile_pexpr_linear(e, schema, subplan_compiler),
        negated~,
        list=plist,
      )
    }
    CaseWhen(branches~, else_expr~) => {
      let pb : Array[(PExpr, PExpr)] = []
      for b in branches {
        pb.push(
          (
            compile_pexpr_linear(b.0, schema, subplan_compiler),
            compile_pexpr_linear(b.1, schema, subplan_compiler),
          ),
        )
      }
      let pel = match else_expr {
        Some(el) => Some(compile_pexpr_linear(el, schema, subplan_compiler))
        None => None
      }
      PCaseWhen(branches=pb, else_expr=pel)
    }
    Coalesce(args) => {
      let pargs : Array[PExpr] = []
      for a in args {
        pargs.push(compile_pexpr_linear(a, schema, subplan_compiler))
      }
      PCoalesce(pargs)
    }
    ExistsSubq(negated~, subquery~) => {
      let outer_cols : Map[ColId, Bool] = Map([])
      collect_outer_cols_in_plan(subquery, outer_cols)
      let bindings : Array[(ColId, Int32)] = []
      for cid, _ in outer_cols {
        match find_schema_slot_linear(schema, cid) {
          Some(idx) => bindings.push((cid, idx))
          None => ()
        }
      }
      let sp = subplan_compiler(subquery)
      PExistsSubq(negated~, outer_bindings=bindings, subplan=sp)
    }
    InSubq(expr=e, negated~, subquery~) => {
      let outer_cols : Map[ColId, Bool] = Map([])
      collect_outer_cols_in_plan(subquery, outer_cols)
      let bindings : Array[(ColId, Int32)] = []
      for cid, _ in outer_cols {
        match find_schema_slot_linear(schema, cid) {
          Some(idx) => bindings.push((cid, idx))
          None => ()
        }
      }
      let pe = compile_pexpr_linear(e, schema, subplan_compiler)
      let sp = subplan_compiler(subquery)
      PInSubq(expr=pe, negated~, outer_bindings=bindings, subplan=sp)
    }
  }
}

///|
/// Compile a `BExpr` against a schema `Array[ColMeta]` into a fast slot-indexed `PExpr`.
pub fn compile_pexpr(
  expr : BExpr,
  schema : Array[ColMeta],
  subplan_compiler : (LogicalPlan) -> PhysicalPlan raise @types.SqlOptError,
) -> PExpr raise @types.SqlOptError {
  if schema.length() <= 32 {
    compile_pexpr_linear(expr, schema, subplan_compiler)
  } else {
    let slot_map : Map[ColId, Int32] = Map([])
    for i in 0..<schema.length() {
      slot_map[schema[i].col_id] = i
    }
    compile_pexpr_with_map(expr, slot_map, subplan_compiler)
  }
}

///|
pub fn compile_pexpr_with_map(
  expr : BExpr,
  slot_map : Map[ColId, Int32],
  subplan_compiler : (LogicalPlan) -> PhysicalPlan raise @types.SqlOptError,
) -> PExpr raise @types.SqlOptError {
  match expr {
    Lit(v) => PLit(v)
    Col(cid) =>
      match slot_map.get(cid) {
        Some(idx) => PSlot(idx)
        None =>
          raise @types.PlanError(
            "Unresolved ColId #" + cid.id.to_string() + " during slot lowering",
          )
      }
    OuterCol(cid) => POuter(cid)
    Unary(op~, e) =>
      PUnary(op~, compile_pexpr_with_map(e, slot_map, subplan_compiler))
    Binary(op~, l, r) =>
      PBinary(
        op~,
        compile_pexpr_with_map(l, slot_map, subplan_compiler),
        compile_pexpr_with_map(r, slot_map, subplan_compiler),
      )
    InList(expr=e, negated~, list~) => {
      let plist : Array[PExpr] = []
      for item in list {
        plist.push(compile_pexpr_with_map(item, slot_map, subplan_compiler))
      }
      PInList(
        expr=compile_pexpr_with_map(e, slot_map, subplan_compiler),
        negated~,
        list=plist,
      )
    }
    CaseWhen(branches~, else_expr~) => {
      let pb : Array[(PExpr, PExpr)] = []
      for b in branches {
        pb.push(
          (
            compile_pexpr_with_map(b.0, slot_map, subplan_compiler),
            compile_pexpr_with_map(b.1, slot_map, subplan_compiler),
          ),
        )
      }
      let pel = match else_expr {
        Some(el) => Some(compile_pexpr_with_map(el, slot_map, subplan_compiler))
        None => None
      }
      PCaseWhen(branches=pb, else_expr=pel)
    }
    Coalesce(args) => {
      let pargs : Array[PExpr] = []
      for a in args {
        pargs.push(compile_pexpr_with_map(a, slot_map, subplan_compiler))
      }
      PCoalesce(pargs)
    }
    ExistsSubq(negated~, subquery~) => {
      let outer_cols : Map[ColId, Bool] = Map([])
      collect_outer_cols_in_plan(subquery, outer_cols)
      let bindings : Array[(ColId, Int32)] = []
      for cid, _ in outer_cols {
        match slot_map.get(cid) {
          Some(idx) => bindings.push((cid, idx))
          None => ()
        }
      }
      let sp = subplan_compiler(subquery)
      PExistsSubq(negated~, outer_bindings=bindings, subplan=sp)
    }
    InSubq(expr=e, negated~, subquery~) => {
      let outer_cols : Map[ColId, Bool] = Map([])
      collect_outer_cols_in_plan(subquery, outer_cols)
      let bindings : Array[(ColId, Int32)] = []
      for cid, _ in outer_cols {
        match slot_map.get(cid) {
          Some(idx) => bindings.push((cid, idx))
          None => ()
        }
      }
      let pe = compile_pexpr_with_map(e, slot_map, subplan_compiler)
      let sp = subplan_compiler(subquery)
      PInSubq(expr=pe, negated~, outer_bindings=bindings, subplan=sp)
    }
  }
}

///|
fn write_indent(sb : StringBuilder, depth : Int32) -> Unit {
  for _ in 0..<depth {
    sb.write_string("  ")
  }
}

///|
/// Format a `LogicalPlan` tree for `EXPLAIN` and audit inspection.
pub fn format_logical_plan(
  plan : LogicalPlan,
  col_names : Map[ColId, String],
) -> String {
  let sb = StringBuilder()
  format_logical_rec(plan, col_names, 0, sb)
  sb.to_string()
}

///|
fn format_logical_rec(
  plan : LogicalPlan,
  col_names : Map[ColId, String],
  depth : Int32,
  sb : StringBuilder,
) -> Unit {
  write_indent(sb, depth)
  match plan {
    LSingleRow(..) => sb.write_string("SingleRow\n")
    LScan(table_name~, table_alias~, pushed_preds~, out_cols~, ..) => {
      sb.write_string("Scan(" + table_name)
      if table_alias != table_name {
        sb.write_string(" AS " + table_alias)
      }
      sb.write_string(", cols=" + out_cols.length().to_string())
      if pushed_preds.length() > 0 {
        sb.write_string(", filters=[")
        for i in 0..<pushed_preds.length() {
          if i > 0 {
            sb.write_string(", ")
          }
          sb.write_string(pushed_preds[i].format(col_names))
        }
        sb.write_string("]")
      }
      sb.write_string(")\n")
    }
    LFilter(input~, pred~, ..) => {
      sb.write_string("Filter(" + pred.format(col_names) + ")\n")
      format_logical_rec(input, col_names, depth + 1, sb)
    }
    LProject(input~, exprs~, ..) => {
      sb.write_string("Project(arity=" + exprs.length().to_string() + ")\n")
      format_logical_rec(input, col_names, depth + 1, sb)
    }
    LJoin(left~, right~, kind~, cond~, ..) => {
      sb.write_string(kind.label())
      match cond {
        Some(c) => sb.write_string(" ON " + c.format(col_names))
        None => ()
      }
      sb.write_string("\n")
      format_logical_rec(left, col_names, depth + 1, sb)
      format_logical_rec(right, col_names, depth + 1, sb)
    }
    LAggregate(input~, group_keys~, aggs~, ..) => {
      sb.write_string(
        "Aggregate(groups=" +
        group_keys.length().to_string() +
        ", aggs=" +
        aggs.length().to_string() +
        ")\n",
      )
      format_logical_rec(input, col_names, depth + 1, sb)
    }
    LSort(input~, items~, ..) => {
      sb.write_string("Sort(keys=" + items.length().to_string() + ")\n")
      format_logical_rec(input, col_names, depth + 1, sb)
    }
    LDistinct(input~, ..) => {
      sb.write_string("Distinct\n")
      format_logical_rec(input, col_names, depth + 1, sb)
    }
    LLimit(input~, limit~, offset~, ..) => {
      sb.write_string(
        "Limit(limit=" +
        (match limit {
          Some(n) => n.to_string()
          None => "ALL"
        }) +
        ", offset=" +
        offset.to_string() +
        ")\n",
      )
      format_logical_rec(input, col_names, depth + 1, sb)
    }
  }
}

///|
/// Format a `PhysicalPlan` tree with estimated rows and cost annotations.
pub fn format_physical_plan(plan : PhysicalPlan) -> String {
  let sb = StringBuilder()
  format_physical_rec(plan, 0, sb)
  sb.to_string()
}

///|
fn fmt_cost(c : PlanCost) -> String {
  let rows = (c.est_rows * 10.0).round() / 10.0
  let cost = (c.total_cost * 10.0).round() / 10.0
  " [rows=" + rows.to_string() + ", cost=" + cost.to_string() + "]"
}

///|
fn format_physical_rec(
  plan : PhysicalPlan,
  depth : Int32,
  sb : StringBuilder,
) -> Unit {
  write_indent(sb, depth)
  match plan {
    PSingleRow(cost~) => sb.write_string("SingleRow" + fmt_cost(cost) + "\n")
    PSeqScan(
      table_name~,
      table_alias~,
      col_indices~,
      pushed_preds~,
      scan_range~,
      use_columnar~,
      cost~,
    ) => {
      let has_bounds = match scan_range {
        Some(sr) => sr.lo is Some(_) || sr.hi is Some(_)
        None => false
      }
      let prefix = if use_columnar {
        "ColScan("
      } else if has_bounds {
        "RangeScan("
      } else {
        "SeqScan("
      }
      sb.write_string(prefix)
      sb.write_string(table_name)
      if table_alias != table_name {
        sb.write_string(" AS " + table_alias)
      }
      sb.write_string(
        ", cols=" +
        col_indices.length().to_string() +
        ", pushed=" +
        pushed_preds.length().to_string() +
        ")" +
        fmt_cost(cost) +
        "\n",
      )
    }
    PFilter(input~, cost~, ..) => {
      sb.write_string("FilterExec" + fmt_cost(cost) + "\n")
      format_physical_rec(input, depth + 1, sb)
    }
    PProject(input~, exprs~, cost~) => {
      sb.write_string(
        "ProjectExec(cols=" +
        exprs.length().to_string() +
        ")" +
        fmt_cost(cost) +
        "\n",
      )
      format_physical_rec(input, depth + 1, sb)
    }
    PNestedLoopJoin(left~, right~, kind~, cost~, ..) => {
      sb.write_string(
        "NestedLoopJoin(" + kind.label() + ")" + fmt_cost(cost) + "\n",
      )
      format_physical_rec(left, depth + 1, sb)
      format_physical_rec(right, depth + 1, sb)
    }
    PHashJoin(
      left~,
      right~,
      kind~,
      build_left~,
      runtime_filter~,
      left_keys~,
      cost~,
      ..
    ) => {
      sb.write_string(
        "HashJoin(" +
        kind.label() +
        ", keys=" +
        left_keys.length().to_string() +
        ", build=" +
        (if build_left { "left" } else { "right" }) +
        (if runtime_filter { ", rf=on" } else { "" }) +
        ")" +
        fmt_cost(cost) +
        "\n",
      )
      format_physical_rec(left, depth + 1, sb)
      format_physical_rec(right, depth + 1, sb)
    }
    PMergeJoin(left~, right~, kind~, left_keys~, cost~, ..) => {
      sb.write_string(
        "MergeJoin(" +
        kind.label() +
        ", keys=" +
        left_keys.length().to_string() +
        ")" +
        fmt_cost(cost) +
        "\n",
      )
      format_physical_rec(left, depth + 1, sb)
      format_physical_rec(right, depth + 1, sb)
    }
    PHashAggregate(input~, group_exprs~, aggs~, cost~) => {
      sb.write_string(
        "HashAggregate(groups=" +
        group_exprs.length().to_string() +
        ", aggs=" +
        aggs.length().to_string() +
        ")" +
        fmt_cost(cost) +
        "\n",
      )
      format_physical_rec(input, depth + 1, sb)
    }
    PStreamAggregate(input~, group_slots~, aggs~, max_groups~, cost~) => {
      sb.write_string(
        "StreamAggregate(groups=" +
        group_slots.length().to_string() +
        ", aggs=" +
        aggs.length().to_string() +
        (match max_groups {
          Some(mg) => ", topk=" + mg.to_string()
          None => ""
        }) +
        ")" +
        fmt_cost(cost) +
        "\n",
      )
      format_physical_rec(input, depth + 1, sb)
    }
    PSort(input~, items~, cost~) => {
      sb.write_string(
        "SortExec(keys=" +
        items.length().to_string() +
        ")" +
        fmt_cost(cost) +
        "\n",
      )
      format_physical_rec(input, depth + 1, sb)
    }
    PDistinct(input~, cost~, ..) => {
      sb.write_string("DistinctExec" + fmt_cost(cost) + "\n")
      format_physical_rec(input, depth + 1, sb)
    }
    PLimit(input~, limit~, offset~, cost~) => {
      sb.write_string(
        "LimitExec(limit=" +
        (match limit {
          Some(n) => n.to_string()
          None => "ALL"
        }) +
        ", offset=" +
        offset.to_string() +
        ")" +
        fmt_cost(cost) +
        "\n",
      )
      format_physical_rec(input, depth + 1, sb)
    }
    PVectorTier(tier~, input~, cost~, ..) => {
      let label = if tier == 6 {
        "LateMatZoneMapPipeline(tier=O6)"
      } else {
        "HolisticPushPipeline(tier=O7)"
      }
      sb.write_string(label + fmt_cost(cost) + "\n")
      format_physical_rec(input, depth + 1, sb)
    }
  }
}
