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
      let pspecs = compile_window_specs(specs, expr => {
        @plan.compile_pexpr(expr, in_schema, rec_sub)
      })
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
/// Shared only within a single planning request for one bound query.
/// A single-level caller computes just the stages it needs.
priv struct PlanningStages {
  bound : @plan.BoundQuery
  catalog : @types.Catalog
  stats : @stats.StatsCatalog
  pruning : PruneState
  mut rewritten : @plan.LogicalPlan?
  mut fast : @plan.LogicalPlan?
  mut pushed : @plan.LogicalPlan?
  mut vectorized : CascadesPlanResult?
  mut holistic : (CascadesPlanResult, @plan.HolisticProgram?)?
}

///|
fn PlanningStages::new(
  bound : @plan.BoundQuery,
  catalog : @types.Catalog,
  stats : @stats.StatsCatalog,
) -> PlanningStages {
  {
    bound,
    catalog,
    stats,
    pruning: { needs_eager: false, },
    rewritten: None,
    fast: None,
    pushed: None,
    vectorized: None,
    holistic: None,
  }
}

///|
fn PlanningStages::rewrite(
  self : PlanningStages,
  push~ : Bool,
) -> @plan.LogicalPlan {
  if push && self.pushed is Some(p) {
    return p
  }
  let rewritten = match self.rewritten {
    Some(p) => p
    None => {
      let p = self.pruning.rewrite(self.bound.logical, -1, push=false)
      self.rewritten = Some(p)
      p
    }
  }
  if !push {
    return rewritten
  }
  let pushed = pushdown_semi_anti_joins(rewritten)
  self.pushed = Some(pushed)
  pushed
}

///|
fn PlanningStages::optimize(
  self : PlanningStages,
  level : @plan.OptLevel,
) -> OptimizedQuery raise @types.SqlOptError {
  let { bound, catalog, stats, .. } = self
  let logical = match level {
    O0_Baseline => bound.logical
    O1_Rewrite | O2_Physical => self.rewrite(push=false)
    O7_HolisticFusion | O8_CompiledPipeline =>
      match self.fast {
        Some(p) => p
        None => {
          let p = self.pruning.rewrite(
            bound.logical,
            bound.next_col_id,
            push=true,
          )
          self.fast = Some(p)
          p
        }
      }
    _ => self.rewrite(push=true)
  }
  // Late materialization skips slots not consumed by a parent. Use the
  // row-based Cascades plan when an unused slot must still be evaluated.
  let effective = match level {
    O5_Vectorized | O6_LateMat | O7_HolisticFusion | O8_CompiledPipeline if self.pruning.needs_eager =>
      @plan.OptLevel::O4_Cascades
    _ => level
  }
  let (physical, memo_groups, memo_exprs) = match effective {
    O0_Baseline | O1_Rewrite | O2_Physical => {
      let phys = if level == O2_Physical {
        lower_physical_o2(logical, catalog, stats)
      } else {
        lower_baseline_physical(logical, catalog, stats)
      }
      (phys, 0, 0)
    }
    O3_DPhypCBO => {
      let (phys, _, pairs) = lower_dphyp_cbo(logical, catalog, stats)
      (phys, 0, pairs)
    }
    O4_Cascades => {
      let cr = optimize_cascades(logical, catalog, stats, enable_pruning=true)
      (cr.physical, cr.memo_groups, cr.memo_exprs)
    }
    O5_Vectorized | O6_LateMat => {
      let cr = match self.vectorized {
        Some(cr) => cr
        None => {
          let cr = optimize_vectorized(
            logical,
            catalog,
            stats,
            enable_pruning=true,
          )
          self.vectorized = Some(cr)
          cr
        }
      }
      let phys = if level == O5_Vectorized {
        cr.physical
      } else {
        let cost = cr.physical.cost()
        @plan.PhysicalPlan::PVectorTier(
          tier=6,
          input=cr.physical,
          cost={ ..cost, total_cost: cost.total_cost * 0.65, },
          prog=None,
        )
      }
      (phys, cr.memo_groups, cr.memo_exprs)
    }
    O7_HolisticFusion | O8_CompiledPipeline => {
      let (cr, prog) = match self.holistic {
        Some(stage) => stage
        None => {
          let cr = optimize_holistic(
            logical,
            catalog,
            stats,
            enable_pruning=true,
          )
          let stage = (cr, @plan.compile_holistic_program(cr.physical))
          self.holistic = Some(stage)
          stage
        }
      }
      let cost = cr.physical.cost()
      let phys = @plan.PhysicalPlan::PVectorTier(
        tier=if level == O7_HolisticFusion { 7 } else { 8 },
        input=cr.physical,
        cost={ ..cost, total_cost: cost.total_cost * 0.42, },
        prog~,
      )
      (phys, cr.memo_groups, cr.memo_exprs)
    }
  }
  {
    level,
    logical,
    physical,
    out_names: bound.out_names,
    has_order_by: bound.has_order_by,
    col_names: bound.col_names,
    memo_groups,
    memo_exprs,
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
  PlanningStages::new(bound, catalog, stats).optimize(level)
}

///|
/// Plan O0 through O8 in order for inspection, sharing the common rewrites,
/// O5 physical input and data-free O7 program within this call.
pub fn optimize_all(
  bound : @plan.BoundQuery,
  catalog : @types.Catalog,
  stats : @stats.StatsCatalog,
) -> Array[OptimizedQuery] raise @types.SqlOptError {
  let stages = PlanningStages::new(bound, catalog, stats)
  let levels : Array[@plan.OptLevel] = [
    O0_Baseline,
    O1_Rewrite,
    O2_Physical,
    O3_DPhypCBO,
    O4_Cascades,
    O5_Vectorized,
    O6_LateMat,
    O7_HolisticFusion,
    O8_CompiledPipeline,
  ]
  levels.map(level => stages.optimize(level))
}
