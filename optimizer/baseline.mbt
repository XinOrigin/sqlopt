///|
/// Optimizer pipeline entrypoint and `O0_Baseline` unoptimized reference planner.

///|
#derive(@debug.Debug)
pub(all) struct OptimizedQuery {
  level : @plan.OptLevel
  logical : @plan.LogicalPlan
  physical : @plan.PhysicalPlan
  out_names : Array[String]
  has_order_by : Bool
  col_names : Map[@plan.ColId, String]
  memo_groups : Int32
  memo_exprs : Int32
}

///|
/// Naive `O0_Baseline` lowering: preserves exact lexical join order, reads all
/// columns of scanned tables, uses `NestedLoopJoin`, and performs zero rewrites.
pub fn lower_baseline_physical(
  plan : @plan.LogicalPlan,
  catalog : @types.Catalog,
  stats : @stats.StatsCatalog,
) -> @plan.PhysicalPlan raise @types.SqlOptError {
  let rec_sub = fn(
    sub : @plan.LogicalPlan,
  ) -> @plan.PhysicalPlan raise @types.SqlOptError {
    lower_baseline_physical(sub, catalog, stats)
  }
  match plan {
    LSingleRow(..) => PSingleRow(cost=@plan.PlanCost::zero())
    LScan(table_name~, table_alias~, pushed_preds~, out_cols~, ..) => {
      let tbl = match catalog.get_table(table_name) {
        Some(t) => t
        None => raise @types.PlanError("Unknown table in scan: " + table_name)
      }
      let col_indices : Array[Int32] = []
      for c in out_cols {
        match tbl.find_column(c.base_col) {
          Some(idx) => col_indices.push(idx)
          None =>
            raise @types.PlanError(
              "Column not found in table " + table_name + ": " + c.base_col,
            )
        }
      }
      let ppreds : Array[@plan.PExpr] = []
      for p in pushed_preds {
        ppreds.push(@plan.compile_pexpr(p, out_cols, rec_sub))
      }
      let nrows = stats.table_row_count(catalog, table_name)
      let cost = @stats.naive_scan_cost(nrows, ppreds.length())
      PSeqScan(
        table_name~,
        table_alias~,
        col_indices~,
        pushed_preds=ppreds,
        scan_range=None,
        use_columnar=false,
        cost~,
      )
    }
    LFilter(input~, pred~, ..) => {
      let child = lower_baseline_physical(input, catalog, stats)
      let ppred = @plan.compile_pexpr(pred, input.schema(), rec_sub)
      let cc = child.cost()
      let est_rows = if cc.est_rows * 0.33 < 1.0 && cc.est_rows > 0.0 {
        1.0
      } else {
        cc.est_rows * 0.33
      }
      let cost : @plan.PlanCost = {
        est_rows,
        total_cost: cc.total_cost + cc.est_rows * 0.25,
      }
      PFilter(input=child, pred=ppred, cost~)
    }
    LProject(input~, exprs~, ..) => {
      let child = lower_baseline_physical(input, catalog, stats)
      let pexprs : Array[@plan.PExpr] = []
      let in_schema = input.schema()
      for pair in exprs {
        pexprs.push(@plan.compile_pexpr(pair.1, in_schema, rec_sub))
      }
      let cc = child.cost()
      let cost : @plan.PlanCost = {
        est_rows: cc.est_rows,
        total_cost: cc.total_cost +
        cc.est_rows * 0.05 * pexprs.length().to_double(),
      }
      PProject(input=child, exprs=pexprs, cost~)
    }
    LJoin(left~, right~, kind~, cond~, ..) => {
      let lphys = lower_baseline_physical(left, catalog, stats)
      let rphys = lower_baseline_physical(right, catalog, stats)
      let lschema = left.schema()
      let rschema = right.schema()
      let combined_schema : Array[@plan.ColMeta] = []
      for c in lschema {
        combined_schema.push(c)
      }
      for c in rschema {
        combined_schema.push(c)
      }
      let pcond : @plan.PExpr? = match cond {
        Some(c) => Some(@plan.compile_pexpr(c, combined_schema, rec_sub))
        None => None
      }
      let lc = lphys.cost()
      let rc = rphys.cost()
      let raw_pairs = lc.est_rows * rc.est_rows
      let sel = match (kind, cond) {
        (Cross, _) | (_, None) => 1.0
        (Semi | Anti, _) => 0.5
        _ => 0.1
      }
      let est_rows = match kind {
        Semi | Anti => lc.est_rows * sel
        Left =>
          if raw_pairs * sel < lc.est_rows {
            lc.est_rows
          } else {
            raw_pairs * sel
          }
        Right =>
          if raw_pairs * sel < rc.est_rows {
            rc.est_rows
          } else {
            raw_pairs * sel
          }
        Full =>
          if raw_pairs * sel < lc.est_rows + rc.est_rows {
            lc.est_rows + rc.est_rows
          } else {
            raw_pairs * sel
          }
        _ => raw_pairs * sel
      }
      let cost : @plan.PlanCost = {
        est_rows: if est_rows < 1.0 {
          1.0
        } else {
          est_rows
        },
        total_cost: lc.total_cost + rc.total_cost + raw_pairs,
      }
      PNestedLoopJoin(
        left=lphys,
        right=rphys,
        kind~,
        left_arity=lschema.length(),
        right_arity=rschema.length(),
        cond=pcond,
        cost~,
      )
    }
    LAggregate(input~, group_keys~, aggs~, ..) => {
      let child = lower_baseline_physical(input, catalog, stats)
      let in_schema = input.schema()
      let gexprs : Array[@plan.PExpr] = []
      for gk in group_keys {
        gexprs.push(@plan.compile_pexpr(gk.1, in_schema, rec_sub))
      }
      let paggs : Array[@plan.PAggSpec] = []
      for ag in aggs {
        let parg : @plan.PExpr? = match ag.arg {
          Some(a) => Some(@plan.compile_pexpr(a, in_schema, rec_sub))
          None => None
        }
        paggs.push({ func: ag.func, distinct: ag.distinct, arg: parg, })
      }
      let cc = child.cost()
      let est_rows = if gexprs.length() == 0 {
        1.0
      } else if cc.est_rows * 0.25 < 1.0 {
        1.0
      } else {
        cc.est_rows * 0.25
      }
      let cost : @plan.PlanCost = {
        est_rows,
        total_cost: cc.total_cost + cc.est_rows * 0.6,
      }
      PHashAggregate(input=child, group_exprs=gexprs, aggs=paggs, cost~)
    }
    LSort(input~, items~, ..) => {
      let child = lower_baseline_physical(input, catalog, stats)
      let in_schema = input.schema()
      let pitems : Array[@plan.PSortItem] = []
      for it in items {
        pitems.push({
          expr: @plan.compile_pexpr(it.expr, in_schema, rec_sub),
          asc: it.asc,
        })
      }
      let cc = child.cost()
      let n = if cc.est_rows < 2.0 { 2.0 } else { cc.est_rows }
      // Approximate n * log2(n) sort cost
      let mut log_n = 1.0
      let mut tmp = n
      while tmp > 2.0 {
        tmp *= 0.5
        log_n += 1.0
      }
      let cost : @plan.PlanCost = {
        est_rows: cc.est_rows,
        total_cost: cc.total_cost + n * log_n * 0.5,
      }
      PSort(input=child, items=pitems, cost~)
    }
    LWindow(input~, specs~, ..) => {
      let child = lower_baseline_physical(input, catalog, stats)
      let in_schema = input.schema()
      let pspecs : Array[@plan.PWindowSpec] = []
      for spec in specs {
        let parg : @plan.PExpr? = match spec.arg {
          Some(a) => Some(@plan.compile_pexpr(a, in_schema, rec_sub))
          None => None
        }
        let ppart : Array[@plan.PExpr] = []
        for p in spec.partition_by {
          ppart.push(@plan.compile_pexpr(p, in_schema, rec_sub))
        }
        let pord : Array[@plan.PSortItem] = []
        for o in spec.order_by {
          pord.push({
            expr: @plan.compile_pexpr(o.expr, in_schema, rec_sub),
            asc: o.asc,
          })
        }
        pspecs.push({
          func: spec.func,
          arg: parg,
          partition_by: ppart,
          order_by: pord,
        })
      }
      let cc = child.cost()
      let cost : @plan.PlanCost = {
        est_rows: cc.est_rows,
        total_cost: cc.total_cost +
        cc.est_rows * (0.5 + 0.1 * specs.length().to_double()),
      }
      PWindow(input=child, specs=pspecs, cost~)
    }
    LDistinct(input~, out_cols~) => {
      let child = lower_baseline_physical(input, catalog, stats)
      let cc = child.cost()
      let cost : @plan.PlanCost = {
        est_rows: if cc.est_rows * 0.5 < 1.0 {
          1.0
        } else {
          cc.est_rows * 0.5
        },
        total_cost: cc.total_cost + cc.est_rows * 0.4,
      }
      PDistinct(input=child, arity=out_cols.length(), cost~)
    }
    LLimit(input~, limit~, offset~, ..) => {
      let child = lower_baseline_physical(input, catalog, stats)
      let cc = child.cost()
      let est_rows = match limit {
        Some(lim) => {
          let fl = lim.to_double()
          if fl < cc.est_rows {
            fl
          } else {
            cc.est_rows
          }
        }
        None => cc.est_rows
      }
      let cost : @plan.PlanCost = { est_rows, total_cost: cc.total_cost, }
      PLimit(input=child, limit~, offset~, cost~)
    }
    LSetOp(first~, ops~, out_cols~) => {
      let fphys = lower_baseline_physical(first, catalog, stats)
      let bphys : Array[(@sql.SetOpKind, @plan.PhysicalPlan)] = []
      let mut total_cost = fphys.cost().total_cost
      let mut est_rows = fphys.cost().est_rows
      for pair in ops {
        let bp = lower_baseline_physical(pair.1, catalog, stats)
        total_cost += bp.cost().total_cost
        est_rows += bp.cost().est_rows
        bphys.push((pair.0, bp))
      }
      let cost : @plan.PlanCost = { est_rows, total_cost, }
      PSetOp(first=fphys, ops=bphys, arity=out_cols.length(), cost~)
    }
  }
}

///|
/// Optimize a `BoundQuery` at the requested `OptLevel`.
pub fn optimize_bound(
  bound : @plan.BoundQuery,
  catalog : @types.Catalog,
  stats : @stats.StatsCatalog,
  level : @plan.OptLevel,
) -> OptimizedQuery raise @types.SqlOptError {
  match level {
    O0_Baseline => {
      let phys = lower_baseline_physical(bound.logical, catalog, stats)
      {
        level,
        logical: bound.logical,
        physical: phys,
        out_names: bound.out_names,
        has_order_by: bound.has_order_by,
        col_names: bound.col_names,
        memo_groups: 0,
        memo_exprs: 0,
      }
    }
    O1_Rewrite => {
      let rw = rewrite_logical(bound.logical)
      let phys = lower_baseline_physical(rw, catalog, stats)
      {
        level,
        logical: rw,
        physical: phys,
        out_names: bound.out_names,
        has_order_by: bound.has_order_by,
        col_names: bound.col_names,
        memo_groups: 0,
        memo_exprs: 0,
      }
    }
    O2_Physical => {
      let rw = rewrite_logical(bound.logical)
      let phys = lower_physical_o2(rw, catalog, stats)
      {
        level,
        logical: rw,
        physical: phys,
        out_names: bound.out_names,
        has_order_by: bound.has_order_by,
        col_names: bound.col_names,
        memo_groups: 0,
        memo_exprs: 0,
      }
    }
    O3_DPhypCBO => {
      let rw = pushdown_semi_anti_joins(rewrite_logical(bound.logical))
      let (phys, _, pairs) = lower_dphyp_cbo(rw, catalog, stats)
      {
        level,
        logical: rw,
        physical: phys,
        out_names: bound.out_names,
        has_order_by: bound.has_order_by,
        col_names: bound.col_names,
        memo_groups: 0,
        memo_exprs: pairs,
      }
    }
    O4_Cascades => {
      let rw = pushdown_semi_anti_joins(rewrite_logical(bound.logical))
      let cr = optimize_cascades(rw, catalog, stats, enable_pruning=true)
      {
        level,
        logical: rw,
        physical: cr.physical,
        out_names: bound.out_names,
        has_order_by: bound.has_order_by,
        col_names: bound.col_names,
        memo_groups: cr.memo_groups,
        memo_exprs: cr.memo_exprs,
      }
    }
    O5_Vectorized => {
      let rw = pushdown_semi_anti_joins(rewrite_logical(bound.logical))
      let cr = optimize_vectorized(rw, catalog, stats, enable_pruning=true)
      {
        level,
        logical: rw,
        physical: cr.physical,
        out_names: bound.out_names,
        has_order_by: bound.has_order_by,
        col_names: bound.col_names,
        memo_groups: cr.memo_groups,
        memo_exprs: cr.memo_exprs,
      }
    }
    O6_LateMat => {
      let rw = pushdown_semi_anti_joins(rewrite_logical(bound.logical))
      let cr = optimize_vectorized(rw, catalog, stats, enable_pruning=true)
      let c0 = cr.physical.cost()
      let tiered = @plan.PhysicalPlan::PVectorTier(
        tier=6,
        input=cr.physical,
        cost={ est_rows: c0.est_rows, total_cost: c0.total_cost * 0.65, },
        prog=None,
      )
      {
        level,
        logical: rw,
        physical: tiered,
        out_names: bound.out_names,
        has_order_by: bound.has_order_by,
        col_names: bound.col_names,
        memo_groups: cr.memo_groups,
        memo_exprs: cr.memo_exprs,
      }
    }
    O7_HolisticFusion => {
      let rw = rewrite_and_pushdown_fast(bound.logical, bound.next_col_id)
      let cr = optimize_holistic(rw, catalog, stats, enable_pruning=true)
      let c0 = cr.physical.cost()
      let tiered = @plan.PhysicalPlan::PVectorTier(
        tier=7,
        input=cr.physical,
        cost={ est_rows: c0.est_rows, total_cost: c0.total_cost * 0.42, },
        prog=@plan.compile_holistic_program(cr.physical),
      )
      {
        level,
        logical: rw,
        physical: tiered,
        out_names: bound.out_names,
        has_order_by: bound.has_order_by,
        col_names: bound.col_names,
        memo_groups: cr.memo_groups,
        memo_exprs: cr.memo_exprs,
      }
    }
    O8_CompiledPipeline => {
      let rw = rewrite_and_pushdown_fast(bound.logical, bound.next_col_id)
      let cr = optimize_holistic(rw, catalog, stats, enable_pruning=true)
      let c0 = cr.physical.cost()
      let tiered = @plan.PhysicalPlan::PVectorTier(
        tier=8,
        input=cr.physical,
        cost={ est_rows: c0.est_rows, total_cost: c0.total_cost * 0.42, },
        prog=@plan.compile_holistic_program(cr.physical),
      )
      {
        level,
        logical: rw,
        physical: tiered,
        out_names: bound.out_names,
        has_order_by: bound.has_order_by,
        col_names: bound.col_names,
        memo_groups: cr.memo_groups,
        memo_exprs: cr.memo_exprs,
      }
    }
  }
}
