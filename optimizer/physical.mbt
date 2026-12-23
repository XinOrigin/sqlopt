///|
/// Round 2 (`O2_Physical`): Physical Hash-Join / Semi-Hash / Anti-Hash Lowering
/// - Extracts composite equi-join key pairs `(left_expr, right_expr)` with automatic
///   `(right = left)` orientation normalization and residual non-equi filter separation
/// - Selects smaller estimated side as hash build input (`build_left`) for `Inner` joins
/// - Lowers `SemiJoin` (`EXISTS` / `IN`) and `AntiJoin` (`NOT EXISTS` / non-null `NOT IN`)
///   into single-pass streaming `PHashJoin`s (`O(|L| + |R|)` instead of `O(|L| * |R|)`)

///|
fn is_nonempty_side_expr(
  expr : @plan.BExpr,
  avail : Map[@plan.ColId, Bool],
) -> Bool {
  if @plan.contains_subquery(expr) {
    return false
  }
  let cols : Map[@plan.ColId, Bool] = Map([])
  @plan.collect_col_ids(expr, cols)
  if cols.is_empty() {
    return false
  }
  for cid, _ in cols {
    if !avail.contains(cid) {
      return false
    }
  }
  true
}

///|
/// Decompose a join `ON` condition into aligned `(left_keys, right_keys, residual)`.
/// Automatically flips `right_expr = left_expr` into `(left_expr, right_expr)` and
/// rejects constant or cross-referenced expressions into `residual`.
pub fn extract_equi_join_keys(
  cond : @plan.BExpr?,
  lschema : Array[@plan.ColMeta],
  rschema : Array[@plan.ColMeta],
) -> (Array[@plan.BExpr], Array[@plan.BExpr], @plan.BExpr?) {
  let lkeys : Array[@plan.BExpr] = []
  let rkeys : Array[@plan.BExpr] = []
  let residuals : Array[@plan.BExpr] = []
  match cond {
    None => return (lkeys, rkeys, None)
    Some(c) => {
      let l_avail = schema_col_set(lschema)
      let r_avail = schema_col_set(rschema)
      let parts : Array[@plan.BExpr] = []
      @plan.split_conjuncts(c, parts)
      for p in parts {
        match p {
          Binary(op=Eq, a, b) =>
            if is_nonempty_side_expr(a, l_avail) &&
              is_nonempty_side_expr(b, r_avail) {
              lkeys.push(a)
              rkeys.push(b)
            } else if is_nonempty_side_expr(b, l_avail) &&
              is_nonempty_side_expr(a, r_avail) {
              lkeys.push(b)
              rkeys.push(a)
            } else {
              residuals.push(p)
            }
          _ => residuals.push(p)
        }
      }
    }
  }
  let res_opt : @plan.BExpr? = if residuals.is_empty() {
    None
  } else {
    Some(@plan.combine_conjuncts(residuals))
  }
  (lkeys, rkeys, res_opt)
}

///|
/// Build a `PHashJoin` when ≥ 1 equi-join key exists, otherwise fall back to `PNestedLoopJoin`.
pub fn build_hash_or_nl_join(
  lphys : @plan.PhysicalPlan,
  rphys : @plan.PhysicalPlan,
  lschema : Array[@plan.ColMeta],
  rschema : Array[@plan.ColMeta],
  kind : @sql.JoinKind,
  cond : @plan.BExpr?,
  est_rows_override : Double?,
  rec_sub : (@plan.LogicalPlan) -> @plan.PhysicalPlan raise @types.SqlOptError,
  allow_cbo~ : Bool = false,
) -> @plan.PhysicalPlan raise @types.SqlOptError {
  let combined_schema : Array[@plan.ColMeta] = []
  for c in lschema {
    combined_schema.push(c)
  }
  for c in rschema {
    combined_schema.push(c)
  }
  let lc = lphys.cost()
  let rc = rphys.cost()
  let (lkeys_b, rkeys_b, residual_b) = extract_equi_join_keys(
    cond, lschema, rschema,
  )
  if kind != Cross && lkeys_b.length() > 0 {
    let left_keys : Array[@plan.PExpr] = []
    for lk in lkeys_b {
      left_keys.push(@plan.compile_pexpr(lk, lschema, rec_sub))
    }
    let right_keys : Array[@plan.PExpr] = []
    for rk in rkeys_b {
      right_keys.push(@plan.compile_pexpr(rk, rschema, rec_sub))
    }
    let residual : @plan.PExpr? = match residual_b {
      Some(rb) => Some(@plan.compile_pexpr(rb, combined_schema, rec_sub))
      None => None
    }
    let est_rows = match est_rows_override {
      Some(er) => if er < 1.0 { 1.0 } else { er }
      None => {
        let max_side = if lc.est_rows > rc.est_rows {
          lc.est_rows
        } else {
          rc.est_rows
        }
        let denom = if max_side < 1.0 { 1.0 } else { max_side }
        let raw_eq = lc.est_rows * rc.est_rows / denom
        let res_factor = match residual {
          Some(_) => 0.33
          None => 1.0
        }
        let est = match kind {
          Semi => lc.est_rows * 0.5 * res_factor
          Anti => lc.est_rows * 0.5
          Left =>
            if raw_eq * res_factor < lc.est_rows {
              lc.est_rows
            } else {
              raw_eq * res_factor
            }
          _ => raw_eq * res_factor
        }
        if est < 1.0 {
          1.0
        } else {
          est
        }
      }
    }
    let build_left = if kind == Inner {
      lc.est_rows < rc.est_rows
    } else if allow_cbo && kind == Semi {
      lc.est_rows < rc.est_rows
    } else {
      false
    }
    let build_rows = if build_left { lc.est_rows } else { rc.est_rows }
    let probe_rows = if build_left { rc.est_rows } else { lc.est_rows }
    let probe_is_scan = if build_left {
      rphys is PSeqScan(..) && right_keys[0] is PSlot(_)
    } else {
      lphys is PSeqScan(..) && left_keys[0] is PSlot(_)
    }
    let runtime_filter = allow_cbo &&
      (kind == Inner || kind == Semi) &&
      probe_is_scan &&
      build_rows < probe_rows * 0.85
    let rf_discount = if runtime_filter {
      let ratio = build_rows / (if probe_rows < 1.0 { 1.0 } else { probe_rows })
      let keep = if ratio < 0.08 {
        0.08
      } else if ratio > 0.85 {
        0.85
      } else {
        ratio
      }
      probe_rows * (0.20 + 0.85 * keep)
    } else {
      probe_rows * 1.05
    }
    let res_cpu = match residual {
      Some(_) => est_rows * 0.25
      None => 0.0
    }
    let cost : @plan.PlanCost = {
      est_rows,
      total_cost: lc.total_cost +
      rc.total_cost +
      build_rows * 1.35 +
      rf_discount +
      est_rows * 0.15 +
      res_cpu,
    }
    PHashJoin(
      left=lphys,
      right=rphys,
      kind~,
      build_left~,
      runtime_filter~,
      left_keys~,
      right_keys~,
      left_arity=lschema.length(),
      right_arity=rschema.length(),
      residual~,
      cost~,
    )
  } else {
    let pcond : @plan.PExpr? = match cond {
      Some(c) => Some(@plan.compile_pexpr(c, combined_schema, rec_sub))
      None => None
    }
    let raw_pairs = lc.est_rows * rc.est_rows
    let est_rows = match est_rows_override {
      Some(er) => if er < 1.0 { 1.0 } else { er }
      None => {
        let sel = match (kind, cond) {
          (Cross, _) | (_, None) => 1.0
          (Semi | Anti, _) => 0.5
          _ => 0.25
        }
        let e = match kind {
          Semi | Anti => lc.est_rows * sel
          Left =>
            if raw_pairs * sel < lc.est_rows {
              lc.est_rows
            } else {
              raw_pairs * sel
            }
          _ => raw_pairs * sel
        }
        if e < 1.0 {
          1.0
        } else {
          e
        }
      }
    }
    let cost : @plan.PlanCost = {
      est_rows,
      total_cost: lc.total_cost + rc.total_cost + raw_pairs + 1.0,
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
}

///|
/// Lower a rewritten `LogicalPlan` using `O2_Physical` hash-based operators.
pub fn lower_physical_o2(
  plan : @plan.LogicalPlan,
  catalog : @types.Catalog,
  stats : @stats.StatsCatalog,
) -> @plan.PhysicalPlan raise @types.SqlOptError {
  let rec_sub = fn(
    sub : @plan.LogicalPlan,
  ) -> @plan.PhysicalPlan raise @types.SqlOptError {
    lower_physical_o2(rewrite_logical(sub), catalog, stats)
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
      let child = lower_physical_o2(input, catalog, stats)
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
      let child = lower_physical_o2(input, catalog, stats)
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
      let lphys = lower_physical_o2(left, catalog, stats)
      let rphys = lower_physical_o2(right, catalog, stats)
      build_hash_or_nl_join(
        lphys,
        rphys,
        left.schema(),
        right.schema(),
        kind,
        cond,
        None,
        rec_sub,
      )
    }
    LAggregate(input~, group_keys~, aggs~, ..) => {
      let child = lower_physical_o2(input, catalog, stats)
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
      let child = lower_physical_o2(input, catalog, stats)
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
    LDistinct(input~, out_cols~) => {
      let child = lower_physical_o2(input, catalog, stats)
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
      let child = lower_physical_o2(input, catalog, stats)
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
  }
}
